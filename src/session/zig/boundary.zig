//! Board callbacks and a standalone single-core adapter for the saved grid.
//! Stops and budget returns preserve progress without closing the interval.
const std = @import("std");

const chip = @import("ra8_chip");
const stop_machine = @import("../stop_machine.zig");
const test_session = @import("session.zig");
const watch_bus = @import("../watch/bus.zig");
const zig_core = @import("core.zig");
const zig_cycles = @import("cycles.zig");
const zig_drive = @import("drive.zig");

const scheduler = chip.core.scheduler;

/// Instructions between boundaries when the board names none.
pub const default_chunk: u32 = 1024;

pub const Error = error{BoundaryFailed};

/// Board completion after the core phases finish, measured in elapsed slots.
pub const Boundary = struct {
    context: *anyopaque,
    tickFn: *const fn (context: *anyopaque, instructions: u32) anyerror!void,
    chunk: u32 = default_chunk,
    /// Compatibility reach hook forwarded by instrumentation wrappers.
    sleepFn: ?*const fn (context: *anyopaque, normal: u32) u32 = null,
    /// Root grid configuration and board edges choose the frozen width.
    awakeFn: ?*const fn (context: *anyopaque, normal: u32) u32 = null,
    saved: ?*scheduler.State = null,
    pair: ?*chip.core.second.core.zig.run.Driver = null,
    cut: ?*chip.core.cpu.cpu.systick_cut.Cut = null,
    store: ?*chip.core.cpu.memory.store.Store = null,

    /// Drains what instrumentation recorded, reached by every stop or budget
    /// return. It runs no guest code and ticks no board.
    observeFn: ?*const fn (context: *anyopaque) void = null,

    /// Fires after a round closes (post tick, post next()), before the next
    /// interval opens. The session owns the policy and the recorder; the
    /// loop only offers the closed round.
    checkpointFn: ?*const fn (context: *anyopaque, round: u64) anyerror!void = null,
    /// The hook's own context when it differs from the boundary's: the
    /// session binds its checkpoint controller here, and instrumentation
    /// wrappers forward the pair untouched.
    checkpoint_context: ?*anyopaque = null,

    /// Offers the closed round to the session's checkpoint policy. A run
    /// without the hook checkpoints nothing.
    pub fn checkpoint(self: Boundary, round: u64) Error!void {
        const hook = self.checkpointFn orelse return;
        hook(self.checkpoint_context orelse self.context, round) catch return Error.BoundaryFailed;
    }

    pub fn tick(self: Boundary, instructions: u64) Error!void {
        if (instructions == 0) return;
        self.tickFn(self.context, @intCast(instructions)) catch return Error.BoundaryFailed;
    }
};

/// The observation point of a run's return, also for a return that closed no
/// interval.
pub fn observe(edge: Boundary) void {
    if (edge.observeFn) |look| look(edge.context);
}

/// As zig_drive.runClocked, passing `edge` after every chunk.
pub fn run(
    core: zig_core.ZigCore,
    machine: *stop_machine.Machine,
    count: u64,
    watch: ?*watch_bus.WatchBus,
    clock: ?*zig_cycles.Clock,
    edge: Boundary,
) Error!zig_drive.Ended {
    var local: scheduler.State = .{};
    const saved = edge.saved orelse &local;
    if (edge.cut) |cut| cut.instruction = &core.cpu.slots;
    var left = count;
    while (left > 0) {
        if (saved.cut) {
            try finishRound(edge, saved);
            continue;
        }
        if (try stepStretch(core, machine, watch, clock, edge, saved, &left)) |ended| return ended;
    }
    return .count;
}

fn finishRound(edge: Boundary, saved: *scheduler.State) Error!void {
    try edge.tick(saved.stretch.carry);
    saved.next();
    try edge.checkpoint(saved.at.r);
}

fn stepStretch(
    core: zig_core.ZigCore,
    machine: *stop_machine.Machine,
    watch: ?*watch_bus.WatchBus,
    clock: ?*zig_cycles.Clock,
    edge: Boundary,
    saved: *scheduler.State,
    left: *u64,
) Error!?zig_drive.Ended {
    if (saved.stretch.full == 0) saved.open(widthOf(edge), core.cpu.slots);
    const want = @min(left.*, saved.stretch.left());
    var slots: u64 = 0;
    const ended = zig_drive.runCounted(core, machine, want, watch, clock, &slots);
    const elapsed = if (ended == .count and core.cpu.waiting != null) want else slots;
    core.cpu.idle_cycles +|= elapsed -| slots;
    saved.advance(@intCast(elapsed), @intCast(slots));
    const pending = if (edge.cut) |latch| latch.takePending() else null;
    saved.cut = pending != null;
    saved.cut_pending = pending orelse .{};
    if (ended != .count) {
        saved.at.gap = gapOf(ended);
        return ended;
    }
    left.* -= elapsed;
    if (saved.cut or saved.stretch.left() == 0) {
        try finishRound(edge, saved);
    } else if (elapsed < want) return .count;
    return null;
}

/// Called only when an interval opens, independent of debugger state.
pub fn widthOf(edge: Boundary) u32 {
    const normal = @max(edge.chunk, 1);
    const far = edge.awakeFn orelse return normal;
    return @max(1, far(edge.context, normal));
}

pub fn gapOf(ended: zig_drive.Ended) scheduler.position.Gap {
    if (ended == .stop) return switch (ended.stop) {
        .watchpoint, .unit_watch => .retired,
        else => .polled,
    };
    return .retired;
}

const test_self = @This();

const test_bus = chip.core.cpu.bus;
const Cpu = chip.core.cpu.cpu.Cpu;
const zig_boundary = test_self;
const zig_session = test_session;
const test_Machine = stop_machine.Machine;

/// 64 bytes of RAM at address 0, the vector table first.
const Ram = struct {
    bytes: [64]u8,

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + from.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(self.bytes[address..][0..from.len], from);
    }
};

// sp 0x40, reset 0x09 ; 0x08 nop ; 0x0A nop ; 0x0C nop ; 0x0E b 0x08
fn ram() Ram {
    var r: Ram = .{ .bytes = @as([64]u8, @splat(0)) };
    const image = [_]u8{
        0x40, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00,
        0x00, 0xBF, 0x00, 0xBF, 0x00, 0xBF, 0xFB, 0xE7,
    };
    @memcpy(r.bytes[0..image.len], &image);
    return r;
}

/// Records every boundary it is passed.
const Ticks = struct {
    seen: [8]u32 = @splat(0),
    len: usize = 0,
    ckpt: [8]u64 = @splat(0),
    ckpt_len: usize = 0,
    fail: bool = false,
    saved: chip.core.scheduler.State = .{},

    fn hook(self: *Ticks, chunk: u32) zig_boundary.Boundary {
        return .{ .context = self, .tickFn = tick, .chunk = chunk, .saved = &self.saved, .checkpointFn = checkpoint };
    }

    fn tick(context: *anyopaque, instructions: u32) anyerror!void {
        const self: *Ticks = @ptrCast(@alignCast(context));
        if (self.fail) return error.Refused;
        self.seen[self.len] = instructions;
        self.len += 1;
    }

    fn checkpoint(context: *anyopaque, round: u64) anyerror!void {
        const self: *Ticks = @ptrCast(@alignCast(context));
        if (self.fail) return error.Refused;
        self.ckpt[self.ckpt_len] = round;
        self.ckpt_len += 1;
    }

    fn total(self: Ticks) u64 {
        var sum: u64 = 0;
        for (self.seen[0..self.len]) |one| {
            sum += one;
        }
        return sum;
    }
};

test "a run closes whole stretches and saves the budget remainder" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    const core: zig_core.ZigCore = .{ .cpu = &cpu };
    var machine = test_Machine{};
    machine.begin();
    var ticks: Ticks = .{};
    const ended = try zig_boundary.run(core, &machine, 2500, null, null, ticks.hook(1024));
    try std.testing.expect(ended == .count);
    try std.testing.expectEqualSlices(u32, &.{ 1024, 1024 }, ticks.seen[0..ticks.len]);
    try std.testing.expectEqual(@as(u32, 452), ticks.saved.stretch.carry);
    try std.testing.expectEqual(cpu.slots, ticks.total() + ticks.saved.stretch.carry);
}

test "every closed round offers the checkpoint hook with its round number" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    const core: zig_core.ZigCore = .{ .cpu = &cpu };
    var machine = test_Machine{};
    machine.begin();
    var ticks: Ticks = .{};
    const ended = try zig_boundary.run(core, &machine, 2500, null, null, ticks.hook(1024));
    try std.testing.expect(ended == .count);
    // Two stretches spent, two rounds closed, hooks see rounds 1 and 2.
    try std.testing.expectEqual(@as(usize, 2), ticks.ckpt_len);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, ticks.ckpt[0..ticks.ckpt_len]);
}

test "a stop mid stretch saves progress without ticking" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    const core: zig_core.ZigCore = .{ .cpu = &cpu };
    var machine = test_Machine{};
    _ = try machine.breaks.add(.{ .address = 0x0E });
    machine.begin();
    var ticks: Ticks = .{};
    const ended = try zig_boundary.run(core, &machine, 100, null, null, ticks.hook(16));
    try std.testing.expect(ended == .stop);
    try std.testing.expectEqual(@as(usize, 0), ticks.len);
    try std.testing.expectEqual(@as(usize, 0), ticks.ckpt_len);
    try std.testing.expectEqual(cpu.slots, ticks.saved.stretch.carry);
}

test "a refused boundary ends the run as BoundaryFailed" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    const core: zig_core.ZigCore = .{ .cpu = &cpu };
    var machine = test_Machine{};
    machine.begin();
    var ticks: Ticks = .{ .fail = true };
    try std.testing.expectError(
        zig_boundary.Error.BoundaryFailed,
        zig_boundary.run(core, &machine, 10, null, null, ticks.hook(4)),
    );
}

test "the session's step preserves its open stretch" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var ticks: Ticks = .{};
    var session: zig_session.ZigSession = .{
        .core = .{ .cpu = &cpu },
        .machine = &machine,
        .budget = 100,
        .boundary = ticks.hook(64),
    };
    try std.testing.expect((try session.go(.step)).stop == .stepped);
    try std.testing.expectEqual(@as(usize, 0), ticks.len);
    try std.testing.expectEqual(@as(u32, 1), ticks.saved.stretch.carry);
}

test "observe without a hook is a no-op and with one reaches its context once" {
    var calls: u32 = 0;
    const Hook = struct {
        fn tick(_: *anyopaque, _: u32) anyerror!void {}
        fn observe(context: *anyopaque) void {
            const count: *u32 = @ptrCast(@alignCast(context));
            count.* += 1;
        }
    };
    zig_boundary.observe(.{ .context = &calls, .tickFn = Hook.tick });
    try std.testing.expectEqual(@as(u32, 0), calls);
    zig_boundary.observe(.{ .context = &calls, .tickFn = Hook.tick, .observeFn = Hook.observe });
    try std.testing.expectEqual(@as(u32, 1), calls);
}
