//! RTOS switch and ISR events onto the session event stream (RA8EMU-346).
//!
//! The tracer's bounded trace never calls a subscriber. A Publisher drains
//! what it recorded since the last drain at the debugger's chunk boundary,
//! keeping each event's own core and stamp, so subscribers see the tracer's
//! order and times rather than the drain's.
const std = @import("std");

const rtos_stream = @import("stream.zig");
const rtos_trace = @import("trace.zig");
const stream_mod = @import("../event/stream.zig");
const test_publish = @import("../rtos_modules/publish.zig");
const test_ra8_chip = @import("ra8_chip");
const test_step_hook = @import("../step_hook.zig");
const timebase = @import("ra8_chip").periph.timebase;
const zig_boundary = @import("../zig/boundary.zig");

/// The board's time base, named for tests.
pub const TimeBase = timebase.TimeBase;

/// Trace events copied per read; a drain loops until the cursor is caught up.
pub const batch = 32;

pub const Publisher = struct {
    trace: *const rtos_trace.Trace,
    stream: *stream_mod.Stream,
    /// The board's boundary, ticked before each drain; null ticks nothing.
    inner: ?zig_boundary.Boundary = null,
    cursor: rtos_stream.Cursor = .{},
    /// The board's time base. Trace stamps are retired cycles, turned into
    /// virtual nanoseconds at its rate; null publishes the raw stamp.
    time: ?*const TimeBase = null,

    /// Publish every event recorded since the last drain, in order.
    pub fn drain(self: *Publisher) void {
        var buffer: [batch]rtos_trace.Event = undefined;
        while (true) {
            const read = self.cursor.read(self.trace, &buffer);
            for (read) |one| {
                self.stream.publish(eventAt(one, self.nsOf(one.when)));
            }
            if (read.len < buffer.len) return;
        }
    }

    /// A trace stamp in virtual nanoseconds. A stamp from before the last
    /// rate change is charged to the moment the rate changed.
    pub fn nsOf(self: *const Publisher, cycles: u64) u64 {
        const time = self.time orelse return cycles;
        const start = time.retired - time.cycles;
        if (cycles < start) return time.base_ns;
        return time.base_ns + timebase.toNs(cycles - start, time.hz);
    }

    /// The inner boundary with a drain after every chunk.
    pub fn hook(self: *Publisher) zig_boundary.Boundary {
        const chunk = if (self.inner) |inner| inner.chunk else zig_boundary.default_chunk;
        return .{
            .context = self,
            .tickFn = tick,
            .chunk = chunk,
            .sleepFn = asleep,
            .awakeFn = awake,
            .observeFn = observe,
            .saved = if (self.inner) |inner| inner.saved else null,
            .pair = if (self.inner) |inner| inner.pair else null,
            .cut = if (self.inner) |inner| inner.cut else null,
            .store = if (self.inner) |inner| inner.store else null,
            .checkpointFn = if (self.inner) |inner| inner.checkpointFn else null,
            .checkpoint_context = if (self.inner) |inner| inner.checkpoint_context else null,
        };
    }

    /// The inner boundary's observation, then every record not yet published.
    fn observe(context: *anyopaque) void {
        const self: *Publisher = @ptrCast(@alignCast(context));
        if (self.inner) |inner| zig_boundary.observe(inner);
        self.drain();
    }

    fn awake(context: *anyopaque, normal: u32) u32 {
        const self: *Publisher = @ptrCast(@alignCast(context));
        const inner = self.inner orelse return normal;
        const reach = inner.awakeFn orelse return normal;
        return reach(inner.context, normal);
    }

    /// The inner boundary's sleep reach, so a traced run still skips sleep.
    fn asleep(context: *anyopaque, normal: u32) u32 {
        const self: *Publisher = @ptrCast(@alignCast(context));
        const inner = self.inner orelse return normal;
        const reach = inner.sleepFn orelse return normal;
        return reach(inner.context, normal);
    }

    fn tick(context: *anyopaque, instructions: u32) anyerror!void {
        const self: *Publisher = @ptrCast(@alignCast(context));
        if (self.inner) |inner| try inner.tickFn(inner.context, instructions);
        self.drain();
    }
};

/// One trace event as a stream event, stamped with the tracer's own time.
pub fn eventOf(one: rtos_trace.Event) stream_mod.Event {
    return eventAt(one, one.when);
}

/// One trace event as a stream event at `virtual_ns`.
fn eventAt(one: rtos_trace.Event, virtual_ns: u64) stream_mod.Event {
    return .{
        .core = if (one.core == 0) .cpu0 else .cpu1,
        .virtual_ns = virtual_ns,
        .kind = switch (one.kind) {
            .switch_to => .rtos_switch,
            .idle => .rtos_idle,
            .enter => .isr_enter,
            .leave => .isr_leave,
        },
        .payload = .{ .rtos = .{ .thread = one.thread, .exception = one.exception } },
    };
}

const test_rtos = test_step_hook;
const test_Publisher = test_rtos.rtos.publish.Publisher;

const Counter = struct {
    ticked: u64 = 0,
    fn tick(context: *anyopaque, instructions: u32) anyerror!void {
        const self: *Counter = @ptrCast(@alignCast(context));
        self.ticked += instructions;
    }

    fn awake(_: *anyopaque, normal: u32) u32 {
        return normal * 7;
    }
};

test "grid strict stacked RTOS and TXM preserve awake reach and saved boundary wiring" {
    var store = try test_ra8_chip.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    var trace: test_rtos.rtos.trace.Trace = .{};
    var stream: stream_mod.Stream = .{};
    var counter: Counter = .{};
    var saved: test_ra8_chip.core.scheduler.State = .{};
    var cut: test_ra8_chip.core.cpu.cpu.systick_cut.Cut = .{};
    var publisher: test_Publisher = .{
        .trace = &trace,
        .stream = &stream,
        .inner = .{
            .context = &counter,
            .tickFn = Counter.tick,
            .awakeFn = Counter.awake,
            .saved = &saved,
            .cut = &cut,
            .store = &store,
        },
    };
    var modules: test_publish.Watcher = .{
        .head_at = 0,
        .memory = .{ .guest = .{ .store = &store } },
        .stream = &stream,
        .inner = publisher.hook(),
    };
    const hook = modules.hook();
    try std.testing.expect(hook.awakeFn != null);
    try std.testing.expectEqual(@as(u32, 700), hook.awakeFn.?(hook.context, 100));
    try std.testing.expect(hook.saved == &saved);
    try std.testing.expect(hook.cut == &cut);
    try std.testing.expect(hook.store == &store);
}

fn expectRtos(
    event: stream_mod.Event,
    kind: stream_mod.Event.Kind,
    core: stream_mod.Core,
    when: u64,
    thread: u32,
    exception: u16,
) !void {
    try std.testing.expectEqual(kind, event.kind);
    try std.testing.expectEqual(core, event.core);
    try std.testing.expectEqual(when, event.virtual_ns);
    try std.testing.expectEqual(thread, event.payload.rtos.thread);
    try std.testing.expectEqual(exception, event.payload.rtos.exception);
}

test "a subscriber receives switch and ISR events in order with their stamps" {
    var trace = test_rtos.rtos.trace.Trace{};
    var stream = stream_mod.Stream{};
    const id = stream.subscribe().?;
    var counter = Counter{};
    var publisher = test_Publisher{
        .trace = &trace,
        .stream = &stream,
        .inner = .{ .context = &counter, .tickFn = Counter.tick, .chunk = 64 },
    };
    const edge = publisher.hook();
    try std.testing.expectEqual(@as(u32, 64), edge.chunk);

    trace.store(0, 100, 0x2000_1000);
    trace.exception(0, 140, .enter, 15);
    trace.exception(0, 180, .leave, 15);
    try edge.tickFn(edge.context, 64);
    trace.store(1, 220, 0);
    try edge.tickFn(edge.context, 32);
    try std.testing.expectEqual(@as(u64, 96), counter.ticked);

    var out: [8]stream_mod.Event = undefined;
    const read = stream.read(id, &out).?;
    try std.testing.expectEqual(@as(usize, 4), read.count);
    try std.testing.expectEqual(@as(u64, 0), read.dropped);
    try expectRtos(out[0], .rtos_switch, .cpu0, 100, 0x2000_1000, 0);
    try expectRtos(out[1], .isr_enter, .cpu0, 140, 0, 15);
    try expectRtos(out[2], .isr_leave, .cpu0, 180, 0, 15);
    try expectRtos(out[3], .rtos_idle, .cpu1, 220, 0, 0);
}

test "a drain publishes each event once, past one read batch" {
    var trace = test_rtos.rtos.trace.Trace{};
    var stream = stream_mod.Stream{};
    const id = stream.subscribe().?;
    var publisher = test_Publisher{ .trace = &trace, .stream = &stream };
    const total = test_rtos.rtos.publish.batch + 5;
    for (0..total) |i| {
        trace.exception(0, i, .enter, @intCast(16 + i));
    }
    publisher.drain();
    publisher.drain();
    var out: [stream_mod.capacity]stream_mod.Event = undefined;
    const read = stream.read(id, &out).?;
    try std.testing.expectEqual(@as(usize, total), read.count);
    for (out[0..read.count], 0..) |event, i| {
        try expectRtos(event, .isr_enter, .cpu0, i, 0, @intCast(16 + i));
    }
}

test "with no inner boundary the hook still drains" {
    var trace = test_rtos.rtos.trace.Trace{};
    var stream = stream_mod.Stream{};
    const id = stream.subscribe().?;
    var publisher = test_Publisher{ .trace = &trace, .stream = &stream };
    const edge = publisher.hook();
    trace.store(0, 7, 0x2000_2000);
    try edge.tickFn(edge.context, 1);
    var out: [2]stream_mod.Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), stream.read(id, &out).?.count);
    try expectRtos(out[0], .rtos_switch, .cpu0, 7, 0x2000_2000, 0);
}

test "stamps are retired cycles turned into virtual ns at the time base's rate" {
    var trace: test_rtos.rtos.trace.Trace = .{};
    var stream: stream_mod.Stream = .{};
    var time: test_rtos.rtos.publish.TimeBase = .{ .base_ns = 1000, .cycles = 500, .retired = 1500, .hz = 500_000_000 };
    const publisher: test_Publisher = .{ .trace = &trace, .stream = &stream, .time = &time };
    try std.testing.expectEqual(@as(u64, 1400), publisher.nsOf(1200));
    try std.testing.expectEqual(@as(u64, 1000), publisher.nsOf(900));
    const raw: test_Publisher = .{ .trace = &trace, .stream = &stream };
    try std.testing.expectEqual(@as(u64, 1200), raw.nsOf(1200));
}

const Seen = struct {
    ticked: u64 = 0,
    observed: u32 = 0,

    fn tick(context: *anyopaque, instructions: u32) anyerror!void {
        const self: *Seen = @ptrCast(@alignCast(context));
        self.ticked += instructions;
    }

    fn observe(context: *anyopaque) void {
        const self: *Seen = @ptrCast(@alignCast(context));
        self.observed += 1;
    }
};

test "an observation drains stacked publishers in order, ticks nothing and repeats nothing" {
    var trace0 = test_rtos.rtos.trace.Trace{};
    var trace1 = test_rtos.rtos.trace.Trace{};
    var stream = stream_mod.Stream{};
    const id = stream.subscribe().?;
    var seen: Seen = .{};
    var first = test_Publisher{
        .trace = &trace0,
        .stream = &stream,
        .inner = .{ .context = &seen, .tickFn = Seen.tick, .observeFn = Seen.observe },
    };
    var second = test_Publisher{ .trace = &trace1, .stream = &stream, .inner = first.hook() };
    const edge = second.hook();

    trace0.store(0, 10, 0x2000_1000);
    trace1.exception(1, 20, .enter, 15);
    trace0.exception(0, 30, .leave, 11);
    zig_boundary.observe(edge);
    try std.testing.expectEqual(@as(u32, 1), seen.observed);
    try std.testing.expectEqual(@as(u64, 0), seen.ticked);
    var out: [8]stream_mod.Event = undefined;
    const read = stream.read(id, &out).?;
    try std.testing.expectEqual(@as(usize, 3), read.count);
    try expectRtos(out[0], .rtos_switch, .cpu0, 10, 0x2000_1000, 0);
    try expectRtos(out[1], .isr_leave, .cpu0, 30, 0, 11);
    try expectRtos(out[2], .isr_enter, .cpu1, 20, 0, 15);

    zig_boundary.observe(edge);
    trace1.store(1, 40, 0x2000_2000);
    try edge.tickFn(edge.context, 8);
    try std.testing.expectEqual(@as(u64, 8), seen.ticked);
    const later = stream.read(id, &out).?;
    try std.testing.expectEqual(@as(usize, 1), later.count);
    try expectRtos(out[0], .rtos_switch, .cpu1, 40, 0x2000_2000, 0);
}
