//! Asynchronous host traffic buffering and past-replay isolation (Slice 20.3).
//!
//! Routes incoming asynchronous host traffic (C6 network packets/answers, USB/IP
//! packets, camera frames). While the session cursor is in the recorded past,
//! traffic is queued into AsyncQueue without mutating the machine or creating forks.
//! When execution reaches the line's recorded end, the queue is drained in order.
//! When a past fork disconnects the network, the queue is cleared with a report.
const std = @import("std");

const api = @import("../api.zig");
const async_queue = @import("async_queue.zig");
const line = @import("../line.zig");
const position = @import("position.zig");
const ra8_chip = @import("ra8_chip");
const test_branch = @import("branch.zig");
const test_fork = @import("../fork.zig");
const test_fork_router = @import("fork_router.zig");

pub const Source = async_queue.Source;
pub const AsyncQueue = async_queue.AsyncQueue;
pub const OverflowState = async_queue.OverflowState;
pub const DiscardReport = async_queue.DiscardReport;
pub const Item = async_queue.Item;

pub const C6BytesHook = struct {
    context: *anyopaque,
    deliverFn: *const fn (context: *anyopaque, data: []const u8) anyerror!void,
};

pub const C6AnswerHook = struct {
    context: *anyopaque,
    deliverFn: *const fn (context: *anyopaque, data: []const u8) anyerror!void,
};

pub const UsbipTrafficHook = struct {
    context: *anyopaque,
    deliverFn: *const fn (context: *anyopaque, data: []const u8) anyerror!void,
    /// Stage the disconnected host in the new branch's transaction.
    recordForkFn: ?*const fn (context: *anyopaque, at: position.Position) anyerror!void = null,
    /// Drop the old host only once the fork and its intervention succeed.
    forkedFn: ?*const fn (context: *anyopaque) void = null,
};

pub const CameraFrameHook = struct {
    context: *anyopaque,
    deliverFn: *const fn (context: *anyopaque, data: []const u8) anyerror!void,
};

pub const AsyncTraffic = struct {
    queue: ?AsyncQueue = null,
    last_discard_report: ?DiscardReport = null,
    c6_bytes_hook: ?C6BytesHook = null,
    c6_answer_hook: ?C6AnswerHook = null,
    usbip_hook: ?UsbipTrafficHook = null,
    camera_frame_hook: ?CameraFrameHook = null,
    /// How many times a restored machine had its replay reloaded; a
    /// recorded port that kept state of its own rebuilds it when it moves.
    seeks: u32 = 0,
};

/// Returns whether the machine cursor is strictly before the active line's recorded end.
pub fn isCursorInPast(session: *const api.Session) bool {
    return line.inPast(session);
}

/// Ingests asynchronous host traffic. Queues if in past; delivers immediately if live.
pub fn inject(
    session: *api.Session,
    source: Source,
    now_ns: u64,
    data: []const u8,
) !void {
    if (isCursorInPast(session)) {
        if (session.async_traffic.queue) |*q| {
            _ = try q.push(source, now_ns, data);
            return;
        }
    }
    try deliver(session, source, data);
}

/// Delivers traffic directly to the appropriate registered subsystem hook.
pub fn deliver(session: *api.Session, source: Source, data: []const u8) !void {
    const st = &session.async_traffic;
    switch (source) {
        .c6_bytes => if (st.c6_bytes_hook) |h| try h.deliverFn(h.context, data),
        .c6_answer => if (st.c6_answer_hook) |h| try h.deliverFn(h.context, data),
        .usbip => if (st.usbip_hook) |h| try h.deliverFn(h.context, data),
        .camera => if (st.camera_frame_hook) |h| try h.deliverFn(h.context, data),
    }
}

const DrainVisitor = struct {
    session: *api.Session,
    pub fn visit(self: DrainVisitor, item: Item) !void {
        try deliver(self.session, item.source, item.data);
    }
};

/// Drains queued async traffic in arrival order if execution has reached recorded end.
pub fn drainIfNeeded(session: *api.Session) !usize {
    if (isCursorInPast(session)) return 0;
    const q = &(session.async_traffic.queue orelse return 0);
    if (q.isEmpty()) return 0;
    const visitor = DrainVisitor{ .session = session };
    return try q.drain(visitor);
}

/// Clears the queue when a past fork disconnects the network, recording the report.
pub fn clearOnFork(session: *api.Session) ?DiscardReport {
    const q = &(session.async_traffic.queue orelse return null);
    const report = q.clear();
    session.async_traffic.last_discard_report = report;
    return report;
}

const test_self = @This();

const session_api = api;
const session_fork = test_fork;
const fork_router_mod = test_fork_router;
const branch_mod = test_branch;
const position_mod = position;
const test_async_traffic = test_self;

const test_Session = session_api.Session;
const BranchGraph = branch_mod.BranchGraph;
const ForkRouter = fork_router_mod.ForkRouter;

const DeliveryRecorder = struct {
    c6_bytes_seen: std.ArrayList([]const u8),
    c6_answers_seen: std.ArrayList([]const u8),
    usbip_seen: std.ArrayList([]const u8),
    camera_seen: std.ArrayList([]const u8),

    fn init(_: std.mem.Allocator) DeliveryRecorder {
        return .{
            .c6_bytes_seen = std.ArrayList([]const u8).empty,
            .c6_answers_seen = std.ArrayList([]const u8).empty,
            .usbip_seen = std.ArrayList([]const u8).empty,
            .camera_seen = std.ArrayList([]const u8).empty,
        };
    }

    fn deinit(self: *DeliveryRecorder, allocator: std.mem.Allocator) void {
        for (self.c6_bytes_seen.items) |b| {
            allocator.free(b);
        }
        self.c6_bytes_seen.deinit(allocator);
        for (self.c6_answers_seen.items) |b| {
            allocator.free(b);
        }
        self.c6_answers_seen.deinit(allocator);
        for (self.usbip_seen.items) |b| {
            allocator.free(b);
        }
        self.usbip_seen.deinit(allocator);
        for (self.camera_seen.items) |b| {
            allocator.free(b);
        }
        self.camera_seen.deinit(allocator);
    }

    fn onC6Bytes(ctx: *anyopaque, data: []const u8) anyerror!void {
        const self: *DeliveryRecorder = @ptrCast(@alignCast(ctx));
        try self.c6_bytes_seen.append(std.testing.allocator, try std.testing.allocator.dupe(u8, data));
    }

    fn onC6Answer(ctx: *anyopaque, data: []const u8) anyerror!void {
        const self: *DeliveryRecorder = @ptrCast(@alignCast(ctx));
        try self.c6_answers_seen.append(std.testing.allocator, try std.testing.allocator.dupe(u8, data));
    }

    fn onUsbip(ctx: *anyopaque, data: []const u8) anyerror!void {
        const self: *DeliveryRecorder = @ptrCast(@alignCast(ctx));
        try self.usbip_seen.append(std.testing.allocator, try std.testing.allocator.dupe(u8, data));
    }

    fn onCamera(ctx: *anyopaque, data: []const u8) anyerror!void {
        const self: *DeliveryRecorder = @ptrCast(@alignCast(ctx));
        try self.camera_seen.append(std.testing.allocator, try std.testing.allocator.dupe(u8, data));
    }
};

const Harness = struct {
    gpa: std.mem.Allocator,
    session: test_Session,
    graph: BranchGraph,
    router: ForkRouter,
    grid_state: ra8_chip.core.scheduler.State,
    rec: DeliveryRecorder,

    fn init(allocator: std.mem.Allocator, queue_capacity: usize) !*Harness {
        const h = try allocator.create(Harness);
        h.gpa = allocator;
        h.graph = try BranchGraph.init(allocator);
        h.router = ForkRouter.init(allocator, &h.graph);
        h.grid_state = .{
            .at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
            .stretch = .{ .full = 64, .carry = 0, .dirty = false },
            .base = .{ 0, 0 },
            .cut = false,
            .cut_pending = .{},
        };
        h.rec = DeliveryRecorder.init(allocator);

        h.session = .{
            .live = undefined,
            .grid = &h.grid_state,
            .fork_router = &h.router,
        };
        h.session.attachAsyncQueue(async_queue.AsyncQueue.init(allocator, queue_capacity));
        h.session.async_traffic.c6_bytes_hook = .{ .context = &h.rec, .deliverFn = DeliveryRecorder.onC6Bytes };
        h.session.async_traffic.c6_answer_hook = .{ .context = &h.rec, .deliverFn = DeliveryRecorder.onC6Answer };
        h.session.async_traffic.usbip_hook = .{ .context = &h.rec, .deliverFn = DeliveryRecorder.onUsbip };
        h.session.async_traffic.camera_frame_hook = .{ .context = &h.rec, .deliverFn = DeliveryRecorder.onCamera };
        return h;
    }

    fn deinit(self: *Harness) void {
        self.rec.deinit(self.gpa);
        if (self.session.async_traffic.queue) |*q| q.deinit();
        self.router.deinit();
        self.graph.deinit();
        self.gpa.destroy(self);
    }
};

test "async traffic is queued while in past, delivers nothing immediately, and never forks" {
    const gpa = std.testing.allocator;
    const h = try Harness.init(gpa, 1024 * 1024);
    defer h.deinit();

    // Set recorded_end of line 0 to round 100, while grid sits at round 20 (in past)
    var end = h.graph.get(0).?.recorded_end;
    end.r = 100;
    try h.graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });
    h.grid_state.at.r = 20;

    try std.testing.expect(test_async_traffic.isCursorInPast(&h.session));

    // Ingest all 4 sources: none should deliver to hooks; all should be accepted
    try h.session.injectAsync(.c6_bytes, 1000, "c6-pkt-1");
    try h.session.injectAsync(.c6_answer, 2000, "c6-ans-1");
    try h.session.injectAsync(.usbip, 3000, "usb-urb-1");
    try h.session.injectAsync(.camera, 4000, "cam-frame-1");

    // Zero deliveries while in the past
    try std.testing.expectEqual(@as(usize, 0), h.rec.c6_bytes_seen.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.rec.c6_answers_seen.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.rec.usbip_seen.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.rec.camera_seen.items.len);

    // Queue holds 4 items
    try std.testing.expectEqual(@as(usize, 4), h.session.async_traffic.queue.?.count());
    // No forks created, router pending is null
    try std.testing.expect(h.session.forkPending() == null);
    try std.testing.expectEqual(@as(usize, 1), h.graph.nodes.count());
}

test "async traffic drains in order when cursor reaches recorded end" {
    const gpa = std.testing.allocator;
    const h = try Harness.init(gpa, 1024 * 1024);
    defer h.deinit();

    var end = h.graph.get(0).?.recorded_end;
    end.r = 50;
    try h.graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });
    h.grid_state.at.r = 10;

    // Queue 2 items in past
    try h.session.injectAsync(.c6_bytes, 10, "first-c6");
    try h.session.injectAsync(.camera, 20, "first-cam");

    // Still in past: drain returns 0
    try std.testing.expectEqual(@as(usize, 0), try test_async_traffic.drainIfNeeded(&h.session));

    // Advance cursor to recorded_end (round 50)
    h.grid_state.at.r = 50;
    try std.testing.expect(!test_async_traffic.isCursorInPast(&h.session));

    // Drain delivers all queued items in arrival order
    const drained = try test_async_traffic.drainIfNeeded(&h.session);
    try std.testing.expectEqual(@as(usize, 2), drained);
    try std.testing.expect(h.session.async_traffic.queue.?.isEmpty());

    try std.testing.expectEqual(@as(usize, 1), h.rec.c6_bytes_seen.items.len);
    try std.testing.expectEqualStrings("first-c6", h.rec.c6_bytes_seen.items[0]);
    try std.testing.expectEqual(@as(usize, 1), h.rec.camera_seen.items.len);
    try std.testing.expectEqualStrings("first-cam", h.rec.camera_seen.items[0]);
}

test "queue overflow is surfaced through the session" {
    const gpa = std.testing.allocator;
    // Small queue cap: 1 item (32 overhead + 10 data = 42 bytes)
    const h = try Harness.init(gpa, 64);
    defer h.deinit();

    var end = h.graph.get(0).?.recorded_end;
    end.r = 100;
    try h.graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });
    h.grid_state.at.r = 5;

    // First item fits (32 + 10 = 42 <= 64)
    try h.session.injectAsync(.c6_bytes, 100, "0123456789");
    try std.testing.expect(!h.session.asyncOverflow().?.hasDropped());

    // Second item exceeds capacity -> dropped, telemetry latched
    try h.session.injectAsync(.c6_bytes, 200, "0123456789");
    const of = h.session.asyncOverflow().?;
    try std.testing.expect(of.hasDropped());
    try std.testing.expectEqual(@as(u64, 1), of.totalDroppedItems());
    try std.testing.expectEqual(@as(u64, 10), of.totalDroppedBytes());
    try std.testing.expectEqual(@as(u64, 200), of.first_drop_ns.?);
}

test "queue is cleared with DiscardReport on past fork" {
    const gpa = std.testing.allocator;
    const h = try Harness.init(gpa, 1024 * 1024);
    defer h.deinit();

    var end = h.graph.get(0).?.recorded_end;
    end.r = 100;
    try h.graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });
    h.grid_state.at.r = 10;

    // Queue 3 items in past
    try h.session.injectAsync(.c6_bytes, 10, "data-1");
    try h.session.injectAsync(.c6_answer, 20, "data-2");
    try h.session.injectAsync(.usbip, 30, "data-3");
    try std.testing.expectEqual(@as(usize, 3), h.session.async_traffic.queue.?.count());

    // Disconnect on fork
    const report = test_async_traffic.clearOnFork(&h.session).?;
    try std.testing.expectEqual(@as(usize, 3), report.items);
    try std.testing.expectEqual(@as(usize, 18), report.bytes);
    try std.testing.expectEqual(@as(usize, 1), report.itemsFor(.c6_bytes));
    try std.testing.expectEqual(@as(usize, 1), report.itemsFor(.c6_answer));
    try std.testing.expectEqual(@as(usize, 1), report.itemsFor(.usbip));
    try std.testing.expect(h.session.async_traffic.queue.?.isEmpty());
    try std.testing.expectEqual(report, h.session.lastDiscardReport().?);
}
