//! Session API entry points for reverse-watch queries and background prefetching.
const std = @import("std");

const api = @import("api.zig");
const memory_observer = @import("ra8_chip").core.cpu.memory.observer;
const position_mod = @import("history/position.zig");
const prefetch_mod = @import("history/prefetch.zig");
const reverse_watch = @import("history/reverse_watch.zig");
const test_branch = @import("history/branch.zig");
const test_fork_router = @import("history/fork_router.zig");
const test_ra8_chip = @import("ra8_chip");
const test_stop_machine = @import("stop_machine.zig");
const trail = @import("history/trail.zig");

const Session = api.Session;

pub const ReplayObserver = struct {
    sink: *reverse_watch.Sink,
    session: *api.Session,
    /// The observer the store held before the replay: every write still
    /// reaches it, so dirty-page tracking, the trail and the frame tap see
    /// the replay's writes as they would a live run's.
    prev: ?*const memory_observer.Observer = null,

    fn onBytes(ctx: *anyopaque, write: memory_observer.Write) void {
        const self: *ReplayObserver = @ptrCast(@alignCast(ctx));
        self.take(write);
        if (self.prev) |prev| prev.bytes(write);
    }

    fn take(self: *ReplayObserver, write: memory_observer.Write) void {
        const start: u64 = @as(u64, write.base) + write.offset;
        const len: u32 = @intCast(write.pre.len);
        const addr: u32 = @truncate(start);
        if (!self.sink.range.overlaps(addr, len)) return;
        if (self.session.hasArmedWriteWatch() and self.session.matchingWatch(addr, len) == null) return;
        const grid = self.session.grid orelse return;
        const cpu0 = self.session.live.core.cpu;
        const cpu1 = if (self.session.live.other) |o| o.core.cpu else null;
        const phase: position_mod.Phase = grid.at.phase;
        const o: u32 = switch (phase) {
            .cpu0 => if (cpu0.slots >= grid.base[0]) @intCast(cpu0.slots - grid.base[0] + 1) else 1,
            .cpu1 => if (cpu1 != null and
                cpu1.?.slots >= grid.base[1]) @intCast(cpu1.?.slots - grid.base[1] + 1) else 1,
            .board => 0,
        };
        const src: trail.Source = switch (write.initiator) {
            .cpu0 => .{ .core = .{ .core = .cpu0, .slots = o } },
            .cpu1 => .{ .core = .{ .core = .cpu1, .slots = o } },
            .none => .untimed,
            else => .{ .board = write.initiator },
        };
        const changed = if (write.new.len == write.pre.len and write.new.len > 0)
            !std.mem.eql(u8, write.pre, write.new)
        else
            true;
        self.sink.report(.{
            .position = .{ .branch = grid.at.branch, .r = grid.at.r, .phase = phase, .o = o, .gap = .retired },
            .address = addr,
            .len = len,
            .initiator = write.initiator,
            .source = src,
            .changed = changed,
        });
    }

    fn onBarrier(ctx: *anyopaque, event: memory_observer.Barrier) void {
        const self: *ReplayObserver = @ptrCast(@alignCast(ctx));
        if (self.prev) |prev| prev.barrier(event);
    }

    pub fn observer(self: *ReplayObserver) memory_observer.Observer {
        return .{ .ctx = self, .vtable = &.{ .bytes = onBytes, .barrier = onBarrier } };
    }
};

pub fn attachPrefetch(self: *Session, pool: *prefetch_mod.Prefetch) void {
    self.prefetch_pool = pool;
}

pub fn prefetch(self: *Session, req: prefetch_mod.Request) prefetch_mod.Error!void {
    const pool = self.prefetch_pool orelse return prefetch_mod.Error.Disabled;
    try pool.request(req);
}

pub fn prefetchCancel(self: *Session) void {
    if (self.prefetch_pool) |pool| {
        _ = pool.bump();
    }
}

fn sessionComparePositions(
    context: *anyopaque,
    a: position_mod.Position,
    b: position_mod.Position,
) anyerror!std.math.Order {
    const self: *Session = @ptrCast(@alignCast(context));
    return self.comparePositions(a, b);
}

pub fn reverseWatch(
    self: *Session,
    allocator: std.mem.Allocator,
    port: reverse_watch.Port,
    query: reverse_watch.Query,
    checkpoints: []const reverse_watch.Checkpoint,
) reverse_watch.Error!reverse_watch.Result {
    var p = port;
    if (p.compare == null) {
        p.compare = sessionComparePositions;
        p.compare_context = self;
    }
    return reverse_watch.search(allocator, p, query, checkpoints);
}

const test_self = @This();

const rw = reverse_watch;

const MockPort = struct {
    replays: usize = 0,
    should_cancel: bool = false,

    fn replay(
        ctx: *anyopaque,
        base: rw.Checkpoint,
        until: rw.Position,
        range: rw.Range,
        sink: *rw.Sink,
    ) rw.Error!void {
        _ = until;
        _ = range;
        const self: *MockPort = @ptrCast(@alignCast(ctx));
        self.replays += 1;
        sink.report(.{
            .position = .{
                .branch = base.position.branch,
                .r = base.position.r,
                .phase = .cpu0,
                .o = 1,
                .gap = .retired,
            },
            .address = 0x2000_0004,
            .len = 4,
            .initiator = .cpu0,
            .source = .{ .core = .{ .core = .cpu0, .slots = 1 } },
            .changed = true,
        });
    }

    fn cancelled(ctx: *anyopaque) bool {
        const self: *MockPort = @ptrCast(@alignCast(ctx));
        return self.should_cancel;
    }

    fn port(self: *MockPort) rw.Port {
        return .{ .context = self, .replay = replay, .cancelled = cancelled };
    }
};

const TestDummyBus = struct {
    var ctx: u8 = 0;

    fn read(_: *anyopaque, _: u32, _: []u8) test_ra8_chip.core.cpu.bus.Error!void {
        return error.Unmapped;
    }

    fn write(_: *anyopaque, _: u32, _: []const u8) test_ra8_chip.core.cpu.bus.Error!void {
        return error.Unmapped;
    }

    const vtable: test_ra8_chip.core.cpu.bus.Bus.VTable = .{ .read = read, .write = write };

    fn cpu(slots: u64) test_ra8_chip.core.cpu.cpu.Cpu {
        return .{ .bus = .{ .ctx = &ctx, .vtable = &vtable }, .slots = slots };
    }
};

test "session prefetch and prefetchCancel entry points" {
    const allocator = std.testing.allocator;
    const config = prefetch_mod.Config.forBudget(1024 * prefetch_mod.mib, prefetch_mod.default_share);
    var pool = prefetch_mod.Prefetch.init(allocator, config);
    defer pool.deinit();

    var cpu = TestDummyBus.cpu(0);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 0 } };

    // Disabled when no pool attached
    try std.testing.expectError(error.Disabled, sess.prefetch(.{ .id = 1, .object = .{ .bytes = @splat(0x11) } }));
    sess.prefetchCancel(); // safe no-op

    // Attached pool queues and cancels requests
    sess.attachPrefetch(&pool);
    try sess.prefetch(.{ .id = 1, .object = .{ .bytes = @splat(0x11) } });
    try std.testing.expectEqual(@as(usize, 1), pool.queued());

    sess.prefetchCancel();
    try std.testing.expectEqual(@as(usize, 0), pool.queued());
}

test "session reverseWatch entry point delegates to engine and propagates cancellation" {
    const allocator = std.testing.allocator;
    var cpu = TestDummyBus.cpu(0);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 0 } };

    var mock: MockPort = .{};
    const checkpoints = [_]rw.Checkpoint{
        .{ .position = .{ .r = 10 }, .id = 1 },
        .{ .position = .{ .r = 20 }, .id = 2 },
    };
    const query: rw.Query = .{
        .range = .{ .address = 0x2000_0000, .size = 16 },
        .from = .{ .r = 25 },
    };

    const res = try sess.reverseWatch(allocator, mock.port(), query, &checkpoints);
    try std.testing.expect(res.outcome == .hit);
    try std.testing.expectEqual(@as(u32, 20), res.outcome.hit.position.r);

    mock.should_cancel = true;
    try std.testing.expectError(error.Cancelled, sess.reverseWatch(allocator, mock.port(), query, &checkpoints));
}

test "ReplayObserver computes .changed truthfully based on pre and new bytes" {
    var cpu = TestDummyBus.cpu(10);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var grid_state: test_ra8_chip.core.scheduler.State = .{
        .at = .{ .branch = 0, .r = 5, .phase = .cpu0, .o = 1, .gap = .retired },
        .base = .{ 5, 0 },
    };
    sess.grid = &grid_state;

    var sink: rw.Sink = .{
        .range = .{ .address = 0x2000_0000, .size = 16 },
        .start = .{ .r = 0 },
        .until = .{ .r = 10 },
        .value_change_only = false,
    };
    var observer = test_self.ReplayObserver{
        .sink = &sink,
        .session = &sess,
    };
    const obs = observer.observer();

    // 1. Same bytes: pre == new -> changed should be false
    const pre_same = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    const new_same = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    obs.vtable.bytes(obs.ctx, .{
        .base = 0x2000_0000,
        .offset = 0,
        .initiator = .cpu0,
        .pre = &pre_same,
        .new = &new_same,
    });
    try std.testing.expect(sink.best != null);
    try std.testing.expectEqual(false, sink.best.?.changed);

    // 2. Differing bytes: pre != new -> changed should be true
    const new_diff = [_]u8{ 0x55, 0x66, 0x77, 0x88 };
    obs.vtable.bytes(obs.ctx, .{
        .base = 0x2000_0000,
        .offset = 4,
        .initiator = .cpu0,
        .pre = &pre_same,
        .new = &new_diff,
    });
    try std.testing.expect(sink.best != null);
    try std.testing.expectEqual(true, sink.best.?.changed);
}

test "ReplayObserver filters writes in gaps between disjoint watchpoints" {
    var cpu = TestDummyBus.cpu(10);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var grid_state: test_ra8_chip.core.scheduler.State = .{
        .at = .{ .branch = 0, .r = 5, .phase = .cpu0, .o = 1, .gap = .retired },
        .base = .{ 5, 0 },
    };
    sess.grid = &grid_state;

    _ = try machine.watches.add(.{ .first = 0x2000_0000, .last = 0x2000_0003, .kind = .write });
    _ = try machine.watches.add(.{ .first = 0x2000_0100, .last = 0x2000_0103, .kind = .write });

    var sink: rw.Sink = .{
        .range = .{ .address = 0x2000_0000, .size = 0x200 },
        .start = .{ .r = 0 },
        .until = .{ .r = 10 },
        .value_change_only = false,
    };
    var observer = test_self.ReplayObserver{
        .sink = &sink,
        .session = &sess,
    };
    const obs = observer.observer();

    // Write in gap at 0x2000_0050: should be skipped
    const pre = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    const new = [_]u8{ 0x55, 0x66, 0x77, 0x88 };
    obs.vtable.bytes(obs.ctx, .{
        .base = 0x2000_0000,
        .offset = 0x50,
        .initiator = .cpu0,
        .pre = &pre,
        .new = &new,
    });
    try std.testing.expect(sink.best == null);

    // Write in watched slot at 0x2000_0100: should be reported
    obs.vtable.bytes(obs.ctx, .{
        .base = 0x2000_0000,
        .offset = 0x100,
        .initiator = .cpu0,
        .pre = &pre,
        .new = &new,
    });
    try std.testing.expect(sink.best != null);
    try std.testing.expectEqual(@as(u32, 0x2000_0100), sink.best.?.address);
}

test "reverseWatch on child branch resolves checkpoint on parent branch" {
    const allocator = std.testing.allocator;
    var cpu = TestDummyBus.cpu(0);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 0 } };

    var graph = try test_branch.BranchGraph.init(allocator);
    defer graph.deinit();
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = .{ .branch = 0, .r = 10, .phase = .cpu0, .o = 0, .gap = .retired },
    });
    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .writes,
        .recorded_end = .{ .branch = 1, .r = 10, .phase = .cpu0, .o = 0, .gap = .retired },
    });
    var router = test_fork_router.ForkRouter.init(allocator, &graph);
    defer router.deinit();
    router.switchActiveLine(1);
    sess.fork_router = &router;

    var mock: MockPort = .{};
    const checkpoints = [_]rw.Checkpoint{
        .{ .position = .{ .branch = 0, .r = 2, .phase = .cpu0, .o = 0, .gap = .retired }, .id = 1 },
    };
    const query: rw.Query = .{
        .range = .{ .address = 0x2000_0000, .size = 16 },
        .from = .{ .branch = 1, .r = 7, .phase = .cpu0, .o = 0, .gap = .retired },
    };

    const res = try sess.reverseWatch(allocator, mock.port(), query, &checkpoints);
    try std.testing.expect(res.outcome == .hit);
    try std.testing.expectEqual(@as(usize, 1), mock.replays);
}

test "overflow-safe range arithmetic handles watchpoints near address space ceiling" {
    var cpu = TestDummyBus.cpu(0);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    _ = try machine.watches.add(.{ .first = 0xFFFF_FFF0, .last = 0xFFFF_FFFF, .kind = .write });

    try std.testing.expect(sess.hasArmedWriteWatch());
    try std.testing.expect(sess.matchingWatch(0xFFFF_FFF4, 4) != null);
    try std.testing.expect(sess.matchingWatch(0xFFFF_FFFC, 4) != null);
    try std.testing.expect(sess.matchingWatch(0xFFFF_FFE0, 4) == null);
}

/// The observer the store held before a replay: it counts what reaches it.
const Held = struct {
    writes: usize = 0,
    barriers: usize = 0,

    fn bytes(ctx: *anyopaque, _: test_ra8_chip.core.cpu.memory.observer.Write) void {
        const self: *Held = @ptrCast(@alignCast(ctx));
        self.writes += 1;
    }
    fn barrier(ctx: *anyopaque, _: test_ra8_chip.core.cpu.memory.observer.Barrier) void {
        const self: *Held = @ptrCast(@alignCast(ctx));
        self.barriers += 1;
    }
    const vtable: test_ra8_chip.core.cpu.memory.observer.Observer.VTable = .{ .bytes = bytes, .barrier = barrier };
};

test "ReplayObserver passes every write on to the observer it stood in front of" {
    var cpu = TestDummyBus.cpu(10);
    var machine: test_stop_machine.Machine = .{};
    var sess: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var grid_state: test_ra8_chip.core.scheduler.State = .{
        .at = .{ .branch = 0, .r = 5, .phase = .cpu0, .o = 1, .gap = .retired },
        .base = .{ 5, 0 },
    };
    sess.grid = &grid_state;
    var sink: rw.Sink = .{
        .range = .{ .address = 0x2000_0000, .size = 16 },
        .start = .{ .r = 0 },
        .until = .{ .r = 10 },
        .value_change_only = false,
    };
    var held: Held = .{};
    const held_observer: test_ra8_chip.core.cpu.memory.observer.Observer = .{ .ctx = &held, .vtable = &Held.vtable };
    var observer = test_self.ReplayObserver{ .sink = &sink, .session = &sess, .prev = &held_observer };
    const obs = observer.observer();

    const pre = [_]u8{ 0, 0, 0, 0 };
    const new = [_]u8{ 1, 2, 3, 4 };
    // One write inside the watched range and one outside it: both reach the
    // observer behind, and only the first is a hit.
    obs.bytes(.{ .base = 0x2000_0000, .offset = 0, .initiator = .cpu0, .pre = &pre, .new = &new });
    obs.bytes(.{ .base = 0x2000_1000, .offset = 0, .initiator = .cpu0, .pre = &pre, .new = &new });
    try std.testing.expectEqual(@as(usize, 2), held.writes);
    try std.testing.expect(sink.best != null);
    try std.testing.expectEqual(@as(u32, 0x2000_0000), sink.best.?.address);
}
