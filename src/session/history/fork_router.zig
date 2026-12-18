//! Pure decision logic and data types for intervention fork routing (Slice 20.2).
//!
//! Interventions crossing into Session are checked against the active line's
//! recorded end. If the cursor is at or after recorded end (or no history is
//! attached), the intervention is live. If the cursor is in the past:
//! 1. The first past fork requires confirmation (error.ForkNeedsConfirmation),
//!    recording the pending fork details.
//! 2. Once confirmed (or on later forks in the same session), a fork creates
//!    a new branch in the graph, emits a Branch record into the log,
//!    disconnects the C6 network, switches the recorder to a new segment,
//!    and applies the intervention.

const std = @import("std");

const branch_mod = @import("branch.zig");
const history_position = @import("position.zig");
const history_record = @import("record.zig");
const session_root = @import("../root.zig");

const stream = session_root.event.stream;
const core_view = session_root.core_view;
const endpoint = @import("ra8_components").endpoint;
const fault_spec = @import("ra8_components").fault.spec;
const input_script = @import("ra8_components").input_script;

pub const Position = history_position.Position;
pub const ForkReason = history_record.ForkReason;
pub const BranchId = branch_mod.BranchId;
pub const BranchGraph = branch_mod.BranchGraph;
pub const Core = stream.Core;
pub const Register = core_view.Cortex;
pub const Endpoint = endpoint.Endpoint;
pub const FaultMode = fault_spec.Mode;

/// What mutation was requested by the host intervention.
pub const Action = union(enum) {
    restore: []const u8,
    register: struct { core: Core, which: Register, value: u32 },
    memory: struct { core: Core, address: u32, bytes: []const u8 },
    input: struct { core: Core, at_ns: u64, event: input_script.Event },
    console: struct { core: Core, bytes: []const u8 },
    plug: struct { core: Core, at: Endpoint, name: ?[]const u8 },
    fault: struct { core: Core, at: Endpoint, mode: ?FaultMode },
    camera: struct { core: Core, spec: []const u8 },
    skip_bkpt: struct { core: Core },
    load: struct { core: Core, image: []const u8 },
};

/// Details of a past intervention waiting for user confirmation before creating a branch.
pub const PendingFork = struct {
    reason: ForkReason,
    position: Position,
    action: Action,
};

/// The routing decision made by the choke point.
pub const RouteDecision = enum {
    live,
    needs_confirmation,
    fork,
};

/// Duplicates any borrowed slice in `action` using `allocator`.
fn dupeAction(allocator: std.mem.Allocator, action: Action) !Action {
    switch (action) {
        .restore => |bytes| return .{ .restore = try allocator.dupe(u8, bytes) },
        .memory => |m| return .{
            .memory = .{
                .core = m.core,
                .address = m.address,
                .bytes = try allocator.dupe(u8, m.bytes),
            },
        },
        .console => |c| return .{ .console = .{ .core = c.core, .bytes = try allocator.dupe(u8, c.bytes) } },
        .camera => |cam| return .{ .camera = .{ .core = cam.core, .spec = try allocator.dupe(u8, cam.spec) } },
        .plug => |p| return .{
            .plug = .{
                .core = p.core,
                .at = p.at,
                .name = if (p.name) |n| try allocator.dupe(u8, n) else null,
            },
        },
        .load => |l| return .{ .load = .{ .core = l.core, .image = try allocator.dupe(u8, l.image) } },
        else => return action,
    }
}

/// Frees any duplicated slice in `action` using `allocator`.
pub fn freeAction(allocator: std.mem.Allocator, action: *Action) void {
    switch (action.*) {
        .restore => |bytes| allocator.free(bytes),
        .memory => |m| allocator.free(m.bytes),
        .console => |c| allocator.free(c.bytes),
        .camera => |cam| allocator.free(cam.spec),
        .plug => |p| if (p.name) |n| allocator.free(n),
        .load => |l| allocator.free(l.image),
        else => {},
    }
}

/// Pure decision function: evaluates whether an intervention is live, needs confirmation, or forks.
pub fn decide(
    graph: ?*const BranchGraph,
    active_line: BranchId,
    cursor: Position,
    recorded_end: Position,
    confirmed: bool,
    reason: ForkReason,
) RouteDecision {
    _ = reason;
    const g = graph orelse return .live;
    const ord = g.compareOnLine(active_line, cursor, recorded_end) catch return .live;
    if (ord != .lt) {
        return .live;
    }
    if (!confirmed) {
        return .needs_confirmation;
    }
    return .fork;
}

/// Router state holding confirmation status, pending fork, and sequence counter.
/// Told when the active line changes, with the new line.
pub const SwitchObserver = struct {
    context: *anyopaque,
    switchedFn: *const fn (context: *anyopaque, line: BranchId) void,
};

pub const ForkRouter = struct {
    /// The frame tap listens here, so a new line starts a new keyframe segment.
    switch_observer: ?SwitchObserver = null,
    allocator: std.mem.Allocator,
    graph: ?*BranchGraph = null,
    active_line: BranchId = branch_mod.root_branch_id,
    first_fork_confirmed: bool = false,
    pending_fork: ?PendingFork = null,
    seq: u32 = 0,

    /// Initializes a fork router optionally bound to a branch graph.
    pub fn init(allocator: std.mem.Allocator, graph: ?*BranchGraph) ForkRouter {
        return .{
            .allocator = allocator,
            .graph = graph,
            .active_line = if (graph) |g| g.active_branch else branch_mod.root_branch_id,
        };
    }

    pub fn deinit(self: *ForkRouter) void {
        self.cancel();
    }

    /// Switches the active line to a different branch; the graph's
    /// active branch and its nodes' live flags follow.
    pub fn switchActiveLine(self: *ForkRouter, new_line: BranchId) void {
        self.active_line = new_line;
        if (self.graph) |g| g.setActive(new_line);
        if (self.switch_observer) |watching| watching.switchedFn(watching.context, new_line);
    }

    /// Returns the recorded end position of the active execution line.
    pub fn recordedEnd(self: *const ForkRouter) Position {
        if (self.graph) |g| {
            if (g.get(self.active_line)) |node| {
                return node.recorded_end;
            }
        }
        return .{
            .branch = self.active_line,
            .r = 0,
            .phase = .cpu0,
            .o = 0,
            .gap = .retired,
        };
    }

    /// Advances and returns the next monotonic sequence number for history events.
    pub fn nextSeq(self: *ForkRouter) u32 {
        const s = self.seq;
        self.seq += 1;
        return s;
    }

    /// Stores details of an unconfirmed fork, owning any byte payloads.
    pub fn setPending(self: *ForkRouter, reason: ForkReason, pos: Position, action: Action) !void {
        self.cancel();
        const owned = try dupeAction(self.allocator, action);
        self.pending_fork = .{
            .reason = reason,
            .position = pos,
            .action = owned,
        };
    }

    /// Pops the pending fork, giving ownership of the allocated action to the caller.
    pub fn popPending(self: *ForkRouter) ?PendingFork {
        const pending = self.pending_fork orelse return null;
        self.pending_fork = null;
        return pending;
    }

    /// Discards any pending fork request without mutating state, freeing owned bytes.
    pub fn cancel(self: *ForkRouter) void {
        if (self.pending_fork) |*pending| {
            freeAction(self.allocator, &pending.action);
            self.pending_fork = null;
        }
    }
};

const test_self = @This();

const fork_router = test_self;
const position_mod = history_position;
const record_mod = history_record;

const test_Position = position_mod.Position;
const test_ForkReason = record_mod.ForkReason;
const test_BranchGraph = branch_mod.BranchGraph;
const test_ForkRouter = fork_router.ForkRouter;

test "decide returns live when graph is null" {
    const cursor = test_Position{ .branch = 0, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired };
    const end = test_Position{ .branch = 0, .r = 10, .phase = .cpu0, .o = 0, .gap = .retired };
    const decision = fork_router.decide(null, 0, cursor, end, false, .writes);
    try std.testing.expectEqual(fork_router.RouteDecision.live, decision);
}

test "decide returns live when cursor is at or after recorded end" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    var end = graph.get(0).?.recorded_end;
    end.r = 10;
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });

    // Equal to recorded end -> live
    const at_end = end;
    try std.testing.expectEqual(
        fork_router.RouteDecision.live,
        fork_router.decide(&graph, 0, at_end, end, false, .writes),
    );

    // After recorded end -> live
    var past_end = end;
    past_end.r = 15;
    try std.testing.expectEqual(
        fork_router.RouteDecision.live,
        fork_router.decide(&graph, 0, past_end, end, false, .writes),
    );
}

test "decide returns needs_confirmation on first past intervention" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    var end = graph.get(0).?.recorded_end;
    end.r = 10;
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });

    const past_cursor = test_Position{ .branch = 0, .r = 4, .phase = .cpu0, .o = 10, .gap = .polled };
    const decision = fork_router.decide(&graph, 0, past_cursor, end, false, .writes);
    try std.testing.expectEqual(fork_router.RouteDecision.needs_confirmation, decision);
}

test "decide returns fork on past intervention when already confirmed" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    var end = graph.get(0).?.recorded_end;
    end.r = 10;
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });

    const past_cursor = test_Position{ .branch = 0, .r = 4, .phase = .cpu0, .o = 10, .gap = .polled };
    const decision = fork_router.decide(&graph, 0, past_cursor, end, true, .writes);
    try std.testing.expectEqual(fork_router.RouteDecision.fork, decision);
}

test "decide evaluates canonical positions along child branch line" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Branch 0 runs to r=10
    var end0 = graph.get(0).?.recorded_end;
    end0.r = 10;
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end0,
    });

    // Branch 1 forks at r=5
    const fork_pos = test_Position{ .branch = 0, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired };
    const b1 = try graph.addBranch(0, fork_pos, .writes, 100);
    var b1_node = graph.get(b1).?;
    b1_node.recorded_end = test_Position{ .branch = b1, .r = 15, .phase = .cpu0, .o = 0, .gap = .retired };
    try graph.insertNode(b1_node);

    // Cursor on branch 0 prefix before fork (r=3) along line 1
    const p_ancestor = test_Position{ .branch = 0, .r = 3, .phase = .cpu0, .o = 0, .gap = .retired };
    try std.testing.expectEqual(
        fork_router.RouteDecision.needs_confirmation,
        fork_router.decide(&graph, b1, p_ancestor, b1_node.recorded_end, false, .taps),
    );

    // Cursor at exact fork boundary (belongs to child b1)
    const cursor_at_fork = test_Position{ .branch = b1, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired };
    try std.testing.expectEqual(
        fork_router.RouteDecision.needs_confirmation,
        fork_router.decide(&graph, b1, cursor_at_fork, b1_node.recorded_end, false, .taps),
    );

    // Cursor at tip of branch 1 (r=15) -> live
    try std.testing.expectEqual(
        fork_router.RouteDecision.live,
        fork_router.decide(&graph, b1, b1_node.recorded_end, b1_node.recorded_end, false, .taps),
    );
}

test "ForkRouter state: setPending, dupeAction, nextSeq, and cancel" {
    const gpa = std.testing.allocator;
    var router = test_ForkRouter.init(gpa, null);
    defer router.deinit();

    try std.testing.expectEqual(@as(u32, 0), router.nextSeq());
    try std.testing.expectEqual(@as(u32, 1), router.nextSeq());
    try std.testing.expect(router.pending_fork == null);

    const mem_bytes = "write-data-to-buffer";
    const pos = test_Position{ .branch = 0, .r = 2, .phase = .cpu0, .o = 1, .gap = .retired };
    try router.setPending(.writes, pos, .{ .memory = .{ .core = .cpu0, .address = 0x2000_0000, .bytes = mem_bytes } });

    const pending = router.pending_fork orelse return error.TestFailed;
    try std.testing.expectEqual(test_ForkReason.writes, pending.reason);
    try std.testing.expectEqual(pos.r, pending.position.r);
    try std.testing.expectEqualStrings(mem_bytes, pending.action.memory.bytes);

    router.cancel();
    try std.testing.expect(router.pending_fork == null);
}

test "ForkRouter ownership: 64 KiB memory write, caller buffer overwrite, and leak-free cancel" {
    const gpa = std.testing.allocator;
    var router = test_ForkRouter.init(gpa, null);
    defer router.deinit();

    // 1. Pending 64 KiB write is duped with no truncation
    var large_write: [65536]u8 = undefined;
    for (&large_write, 0..) |*b, i| {
        b.* = @truncate(i * 3 + 7);
    }
    const pos = test_Position{ .branch = 0, .r = 1, .phase = .cpu0, .o = 0, .gap = .retired };
    try router.setPending(.writes, pos, .{ .memory = .{ .core = .cpu0, .address = 0x1000, .bytes = &large_write } });

    // Mutate the caller's stack buffer to prove ownership
    @memset(&large_write, 0);

    const popped = router.popPending() orelse return error.TestFailed;
    defer fork_router.freeAction(gpa, @constCast(&popped.action));
    try std.testing.expectEqual(@as(usize, 65536), popped.action.memory.bytes.len);
    for (popped.action.memory.bytes, 0..) |b, i| {
        try std.testing.expectEqual(@as(u8, @truncate(i * 3 + 7)), b);
    }

    // 2. Pending load with buffer overwrite
    var image_buf: [128]u8 = undefined;
    @memcpy(image_buf[0..14], "ORIGINAL-IMAGE");
    try router.setPending(.load, pos, .{ .load = .{ .core = .cpu0, .image = image_buf[0..14] } });
    @memcpy(image_buf[0..14], "MUTATED-IMAGE-");

    const popped_load = router.popPending() orelse return error.TestFailed;
    defer fork_router.freeAction(gpa, @constCast(&popped_load.action));
    try std.testing.expectEqualStrings("ORIGINAL-IMAGE", popped_load.action.load.image);

    // 3. Cancel frees without leaking (std.testing.allocator validates at test exit)
    try router.setPending(.keystrokes, pos, .{ .console = .{ .core = .cpu0, .bytes = "will-be-cancelled" } });
    router.cancel();
    try std.testing.expect(router.pending_fork == null);
}
