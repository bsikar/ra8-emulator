//! Branch lifecycle operations: listing, switching and removing branches (Slice 20.4).
//!
//! Provides pure query and planning over the branch graph, plus Session-level
//! switch and removal workflows. Changes persist branches.bin through the session's
//! graph sink. Parent removal preserves all child lines by truncating only the
//! segment strictly following the latest child fork.
const std = @import("std");

const api = @import("../api.zig");
const branch_mod = @import("branch.zig");
const branch_prune = @import("branch_prune.zig");
const branches_codec = @import("branches_codec.zig");
const branches_recover = @import("branches_recover.zig");
const cross_seek = @import("cross_seek.zig");
const ra8_chip = @import("ra8_chip");
const test_fork_router = @import("fork_router.zig");
const transport_mod = @import("../transport/transport.zig");

pub const Position = branch_mod.Position;
pub const ForkReason = branch_mod.ForkReason;
pub const BranchId = branch_mod.BranchId;
pub const BranchGraph = branch_mod.BranchGraph;
pub const TruncationKind = branch_prune.TruncationKind;
const TruncationPlan = branch_prune.TruncationPlan;
pub const Session = api.Session;
pub const Transport = transport_mod.Transport;

pub const Error = error{
    NoSuchBranch,
    BranchActive,
    BranchPinned,
    BranchKept,
    RootBranchProtected,
    ConfirmRequired,
    NotHalted,
    NoHistory,
    CannotPlan,
    OutOfMemory,
};

pub const BranchInfo = struct {
    id: BranchId,
    parent: BranchId,
    fork_at: Position,
    reason: ForkReason,
    recorded_end: Position,
    is_live: bool,
    is_kept: bool,
    is_pinned: bool,
    child_count: u32,
};

fn countChildren(graph: *const BranchGraph, id: BranchId) u32 {
    var count: u32 = 0;
    var it = graph.nodes.valueIterator();
    while (it.next()) |node| {
        if (node.parent == id and node.id != id) count += 1;
    }
    return count;
}

fn compareBranchInfo(_: void, a: BranchInfo, b: BranchInfo) bool {
    return a.id < b.id;
}

/// Returns a sorted list of all branches in the graph.
pub fn list(allocator: std.mem.Allocator, graph: *const BranchGraph, active_line: BranchId) ![]BranchInfo {
    var items: std.ArrayList(BranchInfo) = .empty;
    defer items.deinit(allocator);

    var it = graph.nodes.valueIterator();
    while (it.next()) |node| {
        try items.append(allocator, .{
            .id = node.id,
            .parent = node.parent,
            .fork_at = node.fork_at,
            .reason = node.reason,
            .recorded_end = node.recorded_end,
            .is_live = (node.id == active_line),
            .is_kept = node.kept,
            .is_pinned = (node.pins > 0),
            .child_count = countChildren(graph, node.id),
        });
    }

    const slice = try items.toOwnedSlice(allocator);
    std.mem.sort(BranchInfo, slice, {}, compareBranchInfo);
    return slice;
}

/// Persists the branch graph through the session's graph sink if attached.
pub fn persistGraph(session: *Session) !void {
    const sink = session.graph_sink orelse return;
    const router = session.fork_router orelse return;
    const graph = router.graph orelse return;
    const encoded = try branches_codec.encodeAlloc(graph, router.allocator);
    defer router.allocator.free(encoded);
    try sink.writeFn(sink.context, encoded);
}

/// Switches the active execution line to `target_id` (machine halted) and
/// puts the machine at the target's recorded end: the nearest checkpoint
/// the two lines share is restored, then the target's line is replayed.
/// The line moves only once the restore has landed, so a refused restore
/// leaves the session on its old line with its old state. A machine that
/// never ran stands at the root, which every line shares, so its line
/// switches with nothing to restore; one that ran needs the history bridge.
pub fn switchBranch(session: *Session, transport: ?*Transport, target_id: BranchId) !void {
    const router = session.fork_router orelse return Error.NoHistory;
    const graph = router.graph orelse return Error.NoHistory;
    const target_node = graph.get(target_id) orelse return Error.NoSuchBranch;
    if (transport) |t| if (t.busy() != null) return Error.NotHalted;
    if (router.active_line == target_id) return;
    const bridge_opt = if (transport) |t| t.history else null;
    const bridge = bridge_opt orelse {
        if (session.grid != null) return Error.NoHistory;
        try session.switchLine(target_id);
        return persistGraph(session);
    };
    var facts = bridge.facts(bridge.context) catch return Error.NoHistory;
    facts.graph = graph;
    facts.active_line = router.active_line;
    const plan = switch (cross_seek.planCrossLine(graph, facts, target_node.recorded_end)) {
        .plan => |plan| plan,
        .pending => return Error.CannotPlan,
    };
    var obj_buf: [32]u8 = undefined;
    for (plan.base.checkpoint.object, 0..) |b, i| {
        _ = std.fmt.bufPrint(obj_buf[i * 2 ..][0..2], "{x:0>2}", .{b}) catch unreachable;
    }
    try bridge.restore(bridge.context, &obj_buf);
    try session.switchLine(target_id);
    try persistGraph(session);
    if (bridge.logBytes) |read| try session.loadReplayInterventions(try read(bridge.context));
    try replayToBranchEnd(session, target_node.recorded_end);
}

fn replayToBranchEnd(session: *Session, recorded_end: Position) !void {
    session.setReplaying(true);
    defer session.setReplaying(false);
    while (session.grid != null) {
        const ord = try session.comparePositions(session.currentPosition(), recorded_end);
        if (ord != .lt) break;
        // A stop the replay meets (an armed point) rests the machine on
        // the target's line short of its end, which is still on the line.
        const ended = try session.run(.cpu0, .cont);
        if (ended != .count) break;
    }
}

/// Pure branch deletion planning and application over a BranchGraph.
pub fn removeBranchPure(
    graph: *BranchGraph,
    active_line: ?BranchId,
    target_id: BranchId,
    confirm: bool,
) !TruncationPlan {
    if (!confirm) return Error.ConfirmRequired;
    if (active_line) |act| {
        if (target_id == act) return Error.BranchActive;
    }
    const plan = branch_prune.computeTruncation(graph, target_id) catch |err| switch (err) {
        branch_mod.Error.NoSuchBranch => return Error.NoSuchBranch,
        branch_mod.Error.BranchActive => return Error.BranchActive,
        branch_mod.Error.BranchPinned => return Error.BranchPinned,
        branch_mod.Error.BranchKept => return Error.BranchKept,
        branch_mod.Error.RootBranchProtected => return Error.RootBranchProtected,
        else => return Error.CannotPlan,
    };
    try branch_prune.applyTruncation(graph, plan);
    return plan;
}

/// Removes a branch with explicit confirmation, preserving child trunk segments.
pub fn removeBranch(session: *Session, target_id: BranchId, confirm: bool) !TruncationPlan {
    const router = session.fork_router orelse return Error.NoHistory;
    const graph = router.graph orelse return Error.NoHistory;
    const plan = try removeBranchPure(graph, router.active_line, target_id, confirm);
    try persistGraph(session);
    return plan;
}

const test_self = @This();

const test_lifecycle = test_self;
const fork_router_mod = test_fork_router;
const recover_mod = branches_recover;
const codec_mod = branches_codec;
const test_Position = test_lifecycle.Position;

fn pos(b: u32, r: u64) test_Position {
    return .{ .branch = b, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

test "branch list reports accurate counts, protection flags and sorted order" {
    const gpa = std.testing.allocator;
    var graph = try branch_mod.BranchGraph.init(gpa);
    defer graph.deinit();

    // Setup:
    // Root 0: fork_at=0, recorded_end=200
    // Child 1: parent=0, fork_at=50, recorded_end=150, kept=true
    // Child 2: parent=0, fork_at=100, recorded_end=180, pins=1
    // Grandchild 3: parent=1, fork_at=75, recorded_end=120
    var node0 = graph.get(0).?;
    node0.recorded_end = pos(0, 200);
    try graph.insertNode(node0);

    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = pos(0, 50),
        .reason = .writes,
        .recorded_end = pos(1, 150),
        .kept = true,
    });
    try graph.insertNode(.{
        .id = 2,
        .parent = 0,
        .fork_at = pos(0, 100),
        .reason = .buttons,
        .recorded_end = pos(2, 180),
        .pins = 1,
    });
    try graph.insertNode(.{
        .id = 3,
        .parent = 1,
        .fork_at = pos(1, 75),
        .reason = .keystrokes,
        .recorded_end = pos(3, 120),
    });

    const info = try test_lifecycle.list(gpa, &graph, 2);
    defer gpa.free(info);

    try std.testing.expectEqual(@as(usize, 4), info.len);

    // Sorted by ID:
    try std.testing.expectEqual(@as(u32, 0), info[0].id);
    try std.testing.expectEqual(@as(u32, 2), info[0].child_count); // 1 and 2
    try std.testing.expectEqual(false, info[0].is_live);
    try std.testing.expectEqual(false, info[0].is_pinned);

    try std.testing.expectEqual(@as(u32, 1), info[1].id);
    try std.testing.expectEqual(@as(u32, 1), info[1].child_count); // 3
    try std.testing.expectEqual(true, info[1].is_kept);
    try std.testing.expectEqual(false, info[1].is_live);

    try std.testing.expectEqual(@as(u32, 2), info[2].id);
    try std.testing.expectEqual(@as(u32, 0), info[2].child_count);
    try std.testing.expectEqual(true, info[2].is_live); // active_line was 2
    try std.testing.expectEqual(true, info[2].is_pinned);

    try std.testing.expectEqual(@as(u32, 3), info[3].id);
    try std.testing.expectEqual(@as(u32, 0), info[3].child_count);
    try std.testing.expectEqual(false, info[3].is_live);
}

test "branch remove enforces confirm and protections, truncates parent tail, removes leaf" {
    const gpa = std.testing.allocator;
    var graph = try branch_mod.BranchGraph.init(gpa);
    defer graph.deinit();

    var node0 = graph.get(0).?;
    node0.recorded_end = pos(0, 200);
    try graph.insertNode(node0);

    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = pos(0, 80),
        .reason = .writes,
        .recorded_end = pos(1, 150),
    });
    try graph.insertNode(.{
        .id = 2,
        .parent = 1,
        .fork_at = pos(1, 100),
        .reason = .buttons,
        .recorded_end = pos(2, 120),
    });

    var router = fork_router_mod.ForkRouter.init(gpa, &graph);
    defer router.deinit();
    router.active_line = 2;

    var session: test_lifecycle.Session = .{
        .live = undefined,
        .fork_router = &router,
    };

    // 1. Refuse without confirm
    try std.testing.expectError(test_lifecycle.Error.ConfirmRequired, test_lifecycle.removeBranch(&session, 1, false));

    // 2. Refuse live line
    try std.testing.expectError(test_lifecycle.Error.BranchActive, test_lifecycle.removeBranch(&session, 2, true));

    // 3. Parent removal: branch 1 has child 2 forking at r=100.
    // Branch 1's segment after r=100 is truncated; trunk up to 100 is kept.
    const plan1 = try test_lifecycle.removeBranch(&session, 1, true);
    try std.testing.expectEqual(test_lifecycle.TruncationKind.truncate_tail, plan1.kind);
    try std.testing.expectEqual(@as(u64, 100), plan1.new_recorded_end.r);
    try std.testing.expectEqual(@as(u32, 1), plan1.new_recorded_end.branch);

    const b1_after = graph.get(1).?;
    try std.testing.expect(b1_after.pruned_tail);
    try std.testing.expectEqual(@as(u64, 100), b1_after.recorded_end.r);

    // 4. Switch active line to 0, then remove leaf branch 2 whole
    router.active_line = 0;
    const plan2 = try test_lifecycle.removeBranch(&session, 2, true);
    try std.testing.expectEqual(test_lifecycle.TruncationKind.full_delete, plan2.kind);
    try std.testing.expect(graph.get(2) == null);

    // Now branch 1 has no children left, so removing it does a full delete
    const plan1_full = try test_lifecycle.removeBranch(&session, 1, true);
    try std.testing.expectEqual(test_lifecycle.TruncationKind.full_delete, plan1_full.kind);
    try std.testing.expect(graph.get(1) == null);

    // Root branch 0 without children cannot be deleted
    router.active_line = 99;
    var n0_final = graph.get(0).?;
    n0_final.is_live = false;
    try graph.insertNode(n0_final);
    try std.testing.expectError(
        test_lifecycle.Error.RootBranchProtected,
        test_lifecycle.removeBranch(&session, 0, true),
    );
}

test "branch switch changes active line and persists updated graph" {
    const gpa = std.testing.allocator;
    var graph = try branch_mod.BranchGraph.init(gpa);
    defer graph.deinit();

    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = pos(0, 50),
        .reason = .writes,
        .recorded_end = pos(1, 150),
    });

    var router = fork_router_mod.ForkRouter.init(gpa, &graph);
    defer router.deinit();
    router.active_line = 0;

    var persisted_bytes: ?[]u8 = null;
    defer if (persisted_bytes) |b| gpa.free(b);

    const SinkHelper = struct {
        fn sinkFn(ctx: *anyopaque, encoded: []const u8) anyerror!void {
            const out_ptr: *?[]u8 = @ptrCast(@alignCast(ctx));
            if (out_ptr.*) |b| std.testing.allocator.free(b);
            out_ptr.* = try std.testing.allocator.dupe(u8, encoded);
        }
    };

    var session: test_lifecycle.Session = .{
        .live = undefined,
        .fork_router = &router,
        .graph_sink = .{
            .context = &persisted_bytes,
            .writeFn = SinkHelper.sinkFn,
        },
    };

    // Refuse unknown branch
    try std.testing.expectError(test_lifecycle.Error.NoSuchBranch, test_lifecycle.switchBranch(&session, null, 99));

    // Switch to branch 1
    try test_lifecycle.switchBranch(&session, null, 1);
    try std.testing.expectEqual(@as(u32, 1), router.active_line);
    try std.testing.expect(persisted_bytes != null);

    // Decode persisted bytes and confirm branch graph consistency
    var decoded = try codec_mod.decode(gpa, persisted_bytes.?);
    defer decoded.deinit();
    try std.testing.expect(decoded.get(1) != null);
}

test "crash simulation between log operations and branches.bin commit recovers coherent graph" {
    const gpa = std.testing.allocator;
    var graph = try branch_mod.BranchGraph.init(gpa);
    defer graph.deinit();

    var n0 = graph.get(0).?;
    n0.recorded_end = pos(0, 100);
    try graph.insertNode(n0);

    // State 1: commit valid baseline branches.bin
    const current_bytes = try codec_mod.encodeAlloc(&graph, gpa);
    defer gpa.free(current_bytes);

    // State 2: A fork happens and temp file is written.
    // Case A: Temp file was fully written and synced before crash interrupted atomic rename.
    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = pos(0, 50),
        .reason = .writes,
        .recorded_end = pos(1, 120),
    });
    const valid_temp_bytes = try codec_mod.encodeAlloc(&graph, gpa);
    defer gpa.free(valid_temp_bytes);

    // Recovery adopts valid temp file
    const res_a = try recover_mod.recover(gpa, current_bytes, valid_temp_bytes, null);
    var graph_a = res_a.graph;
    defer graph_a.deinit();
    try std.testing.expectEqual(recover_mod.Action.use_temp, res_a.action);
    try std.testing.expect(graph_a.get(1) != null);

    // Case B: Crash happened mid-write of temp file (corrupted/truncated temp file).
    const corrupted_temp = valid_temp_bytes[0 .. valid_temp_bytes.len / 2];
    const res_b = try recover_mod.recover(gpa, current_bytes, corrupted_temp, null);
    var graph_b = res_b.graph;
    defer graph_b.deinit();
    try std.testing.expectEqual(recover_mod.Action.use_current, res_b.action);
    // Baseline current file was preserved intact
    try std.testing.expect(graph_b.get(0) != null);
    try std.testing.expect(graph_b.get(1) == null);
}

test "recorded end of active line advances canonically per line and is reported by list" {
    const gpa = std.testing.allocator;
    var graph = try branch_mod.BranchGraph.init(gpa);
    defer graph.deinit();

    var router = fork_router_mod.ForkRouter.init(gpa, &graph);
    defer router.deinit();

    var session: test_lifecycle.Session = .{
        .live = undefined,
        .fork_router = &router,
    };

    // 1. Advance branch 0 from r=0 to r=2
    session.notePosition(pos(0, 2));
    try std.testing.expectEqual(@as(u64, 2), graph.get(0).?.recorded_end.r);

    const list0 = try test_lifecycle.list(gpa, &graph, router.active_line);
    defer gpa.free(list0);
    try std.testing.expectEqual(@as(usize, 1), list0.len);
    try std.testing.expectEqual(@as(u64, 2), list0[0].recorded_end.r);

    // 2. Fork branch 1 from branch 0 at r=1
    const b1 = try graph.addBranch(0, pos(0, 1), .writes, 1000);
    try std.testing.expectEqual(@as(u32, 1), b1);
    router.active_line = b1;
    graph.active_branch = b1;

    try std.testing.expectEqual(@as(u64, 1), graph.get(1).?.fork_at.r);
    try std.testing.expectEqual(@as(u64, 1), graph.get(1).?.recorded_end.r);

    // 3. Advance execution on branch 1 to r=5
    session.notePosition(pos(1, 5));

    try std.testing.expectEqual(@as(u64, 5), graph.get(1).?.recorded_end.r);
    try std.testing.expectEqual(@as(u64, 2), graph.get(0).?.recorded_end.r);

    // 4. Verify list reports the advanced recorded end for both branches
    const list1 = try test_lifecycle.list(gpa, &graph, router.active_line);
    defer gpa.free(list1);
    try std.testing.expectEqual(@as(usize, 2), list1.len);
    try std.testing.expectEqual(@as(u64, 2), list1[0].recorded_end.r);
    try std.testing.expectEqual(@as(u64, 5), list1[1].recorded_end.r);
    try std.testing.expect(list1[1].is_live);
    try std.testing.expect(!list1[0].is_live);

    // 5. Switch back to branch 0 and advance it to r=8
    router.active_line = 0;
    graph.active_branch = 0;
    session.notePosition(pos(0, 8));

    try std.testing.expectEqual(@as(u64, 8), graph.get(0).?.recorded_end.r);
    try std.testing.expectEqual(@as(u64, 5), graph.get(1).?.recorded_end.r);

    const list2 = try test_lifecycle.list(gpa, &graph, router.active_line);
    defer gpa.free(list2);
    try std.testing.expectEqual(@as(u64, 8), list2[0].recorded_end.r);
    try std.testing.expectEqual(@as(u64, 5), list2[1].recorded_end.r);
}

test "a switch on a machine that has run, with no bridge to restore through, leaves the line alone" {
    const gpa = std.testing.allocator;
    var graph = try branch_mod.BranchGraph.init(gpa);
    defer graph.deinit();
    try graph.insertNode(
        .{ .id = 1, .parent = 0, .fork_at = pos(0, 50), .reason = .writes, .recorded_end = pos(1, 150) },
    );
    var router = fork_router_mod.ForkRouter.init(gpa, &graph);
    defer router.deinit();
    const grid: ra8_chip.core.scheduler.State = .{ .at = pos(0, 60) };
    var session: test_lifecycle.Session = .{ .live = undefined, .fork_router = &router, .grid = &grid };

    try std.testing.expectError(test_lifecycle.Error.NoHistory, test_lifecycle.switchBranch(&session, null, 1));
    try std.testing.expectEqual(@as(u32, 0), router.active_line);
    try std.testing.expectEqual(@as(u32, 0), graph.active_branch);
}
