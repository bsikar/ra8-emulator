//! Bounded per-subscriber queues for timestamped session events (RA8EMU-192).
//!
//! Subscribe and unsubscribe while the engine is stopped, then poll from a
//! consumer thread. Producers never wait for a consumer: an event is reported
//! as dropped if polling owns the queue, queued LCD frames coalesce per core,
//! and a full queue discards its oldest telemetry first (RA8EMU-1179): those
//! kinds are lossy. State-change kinds are dropped only when the queue holds
//! no telemetry, and events preserve publication order.
const builtin = @import("builtin");
const std = @import("std");

const drive = @import("../zig/drive.zig");
const ra8_chip = @import("ra8_chip");
const test_api = @import("../api.zig");

pub const Core = enum(u8) { cpu0, cpu1 };
pub const Event = struct {
    core: Core,
    virtual_ns: u64 = 0,
    kind: Kind,
    address: ?u32 = null,
    ended: ?drive.Ended = null,
    payload: Payload = .none,
    pub const Kind = enum {
        loaded,
        paused,
        stopped,
        rewound,
        register_written,
        memory_written,
        breakpoint_set,
        breakpoint_cleared,
        watchpoint_set,
        watchpoint_cleared,
        speed_changed,
        input_scheduled,
        fault_set,
        fault_cleared,
        plugged,
        unplugged,
        uart_byte,
        gpio_changed,
        led_changed,
        lcd_frame,
        fault,
        reset,
        watchdog,
        rtos_switch,
        rtos_idle,
        isr_enter,
        isr_leave,
        module_loaded,
        module_unloaded,
        module_faulted,
        bkpt_skipped,
        console_input,
        camera_changed,
    };

    pub const Rect = struct { x: u16, y: u16, width: u16, height: u16 };
    pub const Payload = union(enum) {
        none,
        uart: struct { channel: u8, byte: u8 },
        gpio: struct { port: u8, changed: u16, levels: u16 },
        led: struct { index: u8, level: bool },
        frame: struct { width: u32, height: u32, generation: u64, dirty: Rect },
        fault: struct { cause: u32, address: ?u32 = null },
        reset: enum { software, watchdog, iwdt, lvd, deep_standby },
        watchdog: enum { wdt, iwdt },
        rtos: struct { thread: u32 = 0, exception: u16 = 0 },
    };
};
/// A full queue evicts telemetry kinds first (RA8EMU-1179).
fn telemetry(kind: Event.Kind) bool {
    return switch (kind) {
        .uart_byte,
        .gpio_changed,
        .led_changed,
        .lcd_frame,
        .fault,
        .reset,
        .watchdog,
        .rtos_switch,
        .rtos_idle,
        .isr_enter,
        .isr_leave,
        .module_loaded,
        .module_unloaded,
        .module_faulted,
        => true,
        else => false,
    };
}

pub const capacity = 128;
pub const subscribers = 8;
pub const Read = struct { count: usize, dropped: u64 };
const DropCounter = struct {
    const use_plain = builtin.target.cpu.arch == .wasm32 and builtin.single_threaded;
    raw: if (use_plain) u64 else std.atomic.Value(u64) = if (use_plain) 0 else .init(0),
    fn inc(self: *DropCounter) void {
        if (use_plain) {
            self.raw += 1;
        } else {
            _ = self.raw.fetchAdd(1, .monotonic);
        }
    }
    fn take(self: *DropCounter) u64 {
        if (use_plain) {
            const out = self.raw;
            self.raw = 0;
            return out;
        }
        return self.raw.swap(0, .monotonic);
    }
};
const Queue = struct {
    items: [capacity]Event = undefined,
    mutex: std.atomic.Mutex = .unlocked,
    dropped: DropCounter = .{},
    head: usize = 0,
    len: usize = 0,
    fn lockForPush(self: *Queue, kind: Event.Kind, active: *const std.atomic.Value(bool)) bool {
        if (telemetry(kind)) {
            if (self.mutex.tryLock()) return true;
            self.dropped.inc();
            return false;
        }
        while (!self.mutex.tryLock()) {
            if (!active.load(.acquire)) return false;
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn push(self: *Queue, event: Event, active: *const std.atomic.Value(bool)) void {
        if (!self.lockForPush(event.kind, active)) return;
        defer self.mutex.unlock();
        if (!active.load(.acquire)) return;
        if (event.kind == .lcd_frame) {
            for (0..self.len) |i| {
                const at = (self.head + i) % capacity;
                if (self.items[at].kind != .lcd_frame or self.items[at].core != event.core) continue;
                self.removeAt(i);
                break;
            }
        }
        if (self.len == capacity) self.removeAt(self.oldestTelemetry() orelse 0);
        self.items[(self.head + self.len) % capacity] = event;
        self.len += 1;
    }

    /// Telemetry kinds are lossy: a full queue may evict them. The rest are
    /// state changes the client must see to stay in sync (RA8EMU-1179).
    fn oldestTelemetry(self: *Queue) ?usize {
        for (0..self.len) |i| {
            if (telemetry(self.items[(self.head + i) % capacity].kind)) return i;
        }
        return null;
    }

    /// Drop the entry at the offset from the head, close the gap, count it.
    fn removeAt(self: *Queue, at: usize) void {
        self.len -= 1;
        if (at == 0) {
            self.head = (self.head + 1) % capacity;
        } else {
            for (at..self.len) |move| {
                self.items[(self.head + move) % capacity] = self.items[(self.head + move + 1) % capacity];
            }
        }
        self.dropped.inc();
    }
    fn read(self: *Queue, out: []Event) Read {
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer self.mutex.unlock();
        const count = @min(self.len, out.len);
        for (0..count) |i| {
            out[i] = self.items[(self.head + i) % capacity];
        }
        self.head = (self.head + count) % capacity;
        self.len -= count;
        return .{ .count = count, .dropped = self.dropped.take() };
    }
};
pub const Stream = struct {
    queues: [subscribers]Queue = @splat(.{}),
    active: [subscribers]std.atomic.Value(bool) = @splat(.init(false)),
    pub fn subscribe(self: *Stream) ?usize {
        for (&self.active, &self.queues, 0..) |*flag, *queue, id| {
            if (flag.load(.acquire)) continue;
            while (!queue.mutex.tryLock()) {
                std.atomic.spinLoopHint();
            }
            defer queue.mutex.unlock();
            if (flag.load(.acquire)) continue;
            queue.head = 0;
            queue.len = 0;
            _ = queue.dropped.take();
            flag.store(true, .release);
            return id;
        }
        return null;
    }
    pub fn unsubscribe(self: *Stream, id: usize) void {
        if (id >= self.queues.len) return;
        const queue = &self.queues[id];
        while (!queue.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer queue.mutex.unlock();
        self.active[id].store(false, .release);
        queue.head = 0;
        queue.len = 0;
        _ = queue.dropped.take();
    }
    pub fn publish(self: *Stream, event: Event) void {
        for (&self.queues, &self.active) |*queue, *flag| {
            if (flag.load(.acquire)) queue.push(event, flag);
        }
    }
    pub fn read(self: *Stream, id: usize, out: []Event) ?Read {
        if (id >= self.queues.len) return null;
        if (!self.active[id].load(.acquire)) return null;
        return self.queues[id].read(out);
    }

    /// Whether any subscriber queue holds half its capacity or more: the
    /// owner should drain before telemetry starts losing to eviction
    /// (RA8EMU-1179).
    pub fn nearFull(self: *Stream) bool {
        for (&self.queues, &self.active) |*queue, *flag| {
            if (!flag.load(.acquire)) continue;
            while (!queue.mutex.tryLock()) {
                std.atomic.spinLoopHint();
            }
            defer queue.mutex.unlock();
            if (!flag.load(.acquire)) continue;
            if (queue.len * 2 >= capacity) return true;
        }
        return false;
    }
};

const test_self = @This();

const stream_api = test_self;
const api = test_api;
const sci = ra8_chip.periph.sci;
const test_gpio = ra8_chip.periph.gpio;

test "a stalled subscriber cannot backpressure the producer and keeps the newest window" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    for (0..stream_api.capacity + 10) |i| {
        stream.publish(.{
            .core = .cpu0,
            .virtual_ns = i,
            .kind = .uart_byte,
            .payload = .{ .uart = .{ .channel = 8, .byte = @truncate(i) } },
        });
    }
    var out: [stream_api.capacity]stream_api.Event = undefined;
    const overflowed = stream.read(id, &out).?;
    try std.testing.expectEqual(stream_api.capacity, overflowed.count);
    try std.testing.expectEqual(@as(u64, 10), overflowed.dropped);
    try std.testing.expectEqual(@as(u64, 10), out[0].virtual_ns);
    try std.testing.expectEqual(@as(u64, stream_api.capacity + 9), out[overflowed.count - 1].virtual_ns);
    const drained = stream.read(id, &out).?;
    try std.testing.expectEqual(@as(usize, 0), drained.count);
    try std.testing.expectEqual(@as(u64, 0), drained.dropped);
}

test "frame coalescing keeps the newest frame in core and time order" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    stream.publish(test_frame(.cpu0, 1));
    stream.publish(
        .{ .core = .cpu0, .virtual_ns = 2, .kind = .uart_byte, .payload = .{ .uart = .{ .channel = 8, .byte = 'A' } } },
    );
    stream.publish(test_frame(.cpu1, 3));
    stream.publish(test_frame(.cpu0, 4));
    var events: [4]stream_api.Event = undefined;
    const result = stream.read(id, &events).?;
    try std.testing.expectEqual(@as(usize, 3), result.count);
    try std.testing.expectEqual(@as(u64, 1), result.dropped);
    try std.testing.expectEqual(stream_api.Event.Kind.uart_byte, events[0].kind);
    try std.testing.expectEqual(@as(u64, 2), events[0].virtual_ns);
    try std.testing.expectEqual(stream_api.Core.cpu1, events[1].core);
    try std.testing.expectEqual(@as(u64, 3), events[1].payload.frame.generation);
    try std.testing.expectEqual(stream_api.Core.cpu0, events[2].core);
    try std.testing.expectEqual(@as(u64, 4), events[2].payload.frame.generation);
}

fn test_frame(core: stream_api.Core, generation: u64) stream_api.Event {
    return .{
        .core = core,
        .virtual_ns = generation,
        .kind = .lcd_frame,
        .payload = .{ .frame = .{
            .width = 2,
            .height = 2,
            .generation = generation,
            .dirty = .{ .x = 0, .y = 0, .width = 2, .height = 2 },
        } },
    };
}

const ConcurrentPublish = struct {
    stream: *stream_api.Stream,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *ConcurrentPublish) void {
        for (0..10_000) |i| {
            self.stream.publish(.{
                .core = .cpu0,
                .virtual_ns = i,
                .kind = .uart_byte,
                .payload = .{ .uart = .{ .channel = 0, .byte = @truncate(i) } },
            });
        }
        self.done.store(true, .release);
    }
};

test "engine publication and subscriber polling share a bounded queue safely" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    var producer = ConcurrentPublish{ .stream = &stream };
    const thread = try std.Thread.spawn(.{}, ConcurrentPublish.run, .{&producer});
    var delivered: u64 = 0;
    var dropped: u64 = 0;
    var last: ?u64 = null;
    var events: [16]stream_api.Event = undefined;
    while (!producer.done.load(.acquire)) {
        const got = stream.read(id, &events).?;
        dropped += got.dropped;
        for (events[0..got.count]) |event| {
            if (last) |before| try std.testing.expect(event.virtual_ns > before);
            last = event.virtual_ns;
            delivered += 1;
        }
    }
    thread.join();
    while (true) {
        const got = stream.read(id, &events).?;
        dropped += got.dropped;
        for (events[0..got.count]) |event| {
            if (last) |before| try std.testing.expect(event.virtual_ns > before);
            last = event.virtual_ns;
            delivered += 1;
        }
        if (got.count == 0) break;
    }
    try std.testing.expectEqual(@as(u64, 10_000), delivered + dropped);
}

test "each hardware event kind carries a virtual timestamp and source data" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    const kinds = [_]stream_api.Event.Kind{
        .uart_byte,
        .gpio_changed,
        .led_changed,
        .lcd_frame,
        .fault,
        .reset,
        .watchdog,
    };
    for (kinds, 0..) |kind, i| {
        stream.publish(.{
            .core = .cpu1,
            .virtual_ns = 500 + i,
            .kind = kind,
            .payload = switch (kind) {
                .uart_byte => .{ .uart = .{ .channel = 8, .byte = 'A' } },
                .gpio_changed => .{ .gpio = .{ .port = 6, .changed = 1, .levels = 1 } },
                .led_changed => .{ .led = .{ .index = 0, .level = true } },
                .lcd_frame => .{ .frame = .{
                    .width = 2,
                    .height = 1,
                    .generation = 3,
                    .dirty = .{ .x = 0, .y = 0, .width = 2, .height = 1 },
                } },
                .fault => .{ .fault = .{ .cause = 0x8200, .address = 0x1234 } },
                .reset => .{ .reset = .watchdog },
                .watchdog => .{ .watchdog = .wdt },
                else => .none,
            },
        });
    }
    var events: [kinds.len]stream_api.Event = undefined;
    const result = stream.read(id, &events).?;
    try std.testing.expectEqual(kinds.len, result.count);
    for (events[0..result.count], kinds, 0..) |event, kind, i| {
        try std.testing.expectEqual(kind, event.kind);
        try std.testing.expectEqual(@as(u64, 500 + i), event.virtual_ns);
        try std.testing.expectEqual(stream_api.Core.cpu1, event.core);
    }
}

test "SCI, GPIO and LED taps publish timestamped source events" {
    var base: ra8_chip.periph.clocks.timebase.TimeBase = .{};
    var session: api.Session = .{ .live = undefined };
    session.attachTimeBase(&base);
    const subscription = try session.subscribe();
    var serial = sci.Sci.init();
    serial.tap = session.event_sources.uartTap(.cpu1);
    serial.write(sci.win_base + 8 * sci.stride + sci.off_ccr0, 4, sci.ccr0.te);
    serial.write(sci.win_base + 8 * sci.stride + sci.off_tdr, 1, 'Z');
    base.advance(17);
    var pins = test_gpio.Gpio.init();
    pins.observeEvents(session.event_sources.gpioTap(&pins, .cpu1));
    pins.applyWrite(test_gpio.regAddress(6, test_gpio.pcntr1), 4, (@as(u32, 1) << 16) | 1);
    var events: [4]stream_api.Event = undefined;
    const got = session.pollEvents(subscription, &events).?;
    try std.testing.expectEqual(@as(usize, 3), got.count);
    try std.testing.expectEqual(stream_api.Event.Kind.uart_byte, events[0].kind);
    try std.testing.expectEqual(@as(u64, 0), events[0].virtual_ns);
    try std.testing.expectEqual(@as(u8, 'Z'), events[0].payload.uart.byte);
    try std.testing.expectEqual(@as(u64, 17), events[1].virtual_ns);
    try std.testing.expectEqual(stream_api.Event.Kind.gpio_changed, events[1].kind);
    try std.testing.expectEqual(stream_api.Event.Kind.led_changed, events[2].kind);
}

test "a full queue evicts telemetry first and keeps the state changes in order" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    for (0..stream_api.capacity) |i| {
        stream.publish(.{
            .core = .cpu0,
            .virtual_ns = i,
            .kind = .uart_byte,
            .payload = .{ .uart = .{ .channel = 8, .byte = @truncate(i) } },
        });
    }
    stream.publish(.{ .core = .cpu0, .kind = .fault_set, .payload = .{ .fault = .{ .cause = 3 } } });
    stream.publish(.{ .core = .cpu0, .kind = .fault_cleared });
    var out: [stream_api.capacity]stream_api.Event = undefined;
    const got = stream.read(id, &out).?;
    try std.testing.expectEqual(stream_api.capacity, got.count);
    try std.testing.expectEqual(@as(u64, 2), got.dropped);
    try std.testing.expectEqual(stream_api.Event.Kind.uart_byte, out[0].kind);
    try std.testing.expectEqual(@as(u64, 2), out[0].virtual_ns);
    try std.testing.expectEqual(stream_api.Event.Kind.fault_set, out[got.count - 2].kind);
    try std.testing.expectEqual(@as(u32, 3), out[got.count - 2].payload.fault.cause);
    try std.testing.expectEqual(stream_api.Event.Kind.fault_cleared, out[got.count - 1].kind);
}

test "a full queue that holds no telemetry drops its oldest event instead" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    for (0..stream_api.capacity) |i| {
        stream.publish(.{ .core = .cpu0, .virtual_ns = i, .kind = .loaded });
    }
    stream.publish(.{ .core = .cpu0, .virtual_ns = stream_api.capacity, .kind = .stopped });
    var out: [stream_api.capacity]stream_api.Event = undefined;
    const got = stream.read(id, &out).?;
    try std.testing.expectEqual(stream_api.capacity, got.count);
    try std.testing.expectEqual(@as(u64, 1), got.dropped);
    try std.testing.expectEqual(@as(u64, 1), out[0].virtual_ns);
    try std.testing.expectEqual(@as(u64, stream_api.capacity), out[got.count - 1].virtual_ns);
}

fn drainChurn(stream: *stream_api.Stream, id: usize, out: []stream_api.Event, seen: *usize, last: *?u64) !void {
    while (true) {
        const got = stream.read(id, out).?;
        if (got.count == 0 and got.dropped == 0) break;
        for (out[0..got.count]) |event| {
            if (last.*) |before| try std.testing.expect(event.virtual_ns > before);
            last.* = event.virtual_ns;
            if (event.kind == .breakpoint_set) seen.* += 1;
        }
    }
}

test "state changes between telemetry stay in publication order under churn" {
    var stream: stream_api.Stream = .{};
    const id = stream.subscribe().?;
    var seen: usize = 0;
    var last: ?u64 = null;
    var out: [64]stream_api.Event = undefined;
    for (0..stream_api.capacity * 3) |i| {
        if (i % 64 == 32) {
            stream.publish(.{ .core = .cpu0, .virtual_ns = i, .kind = .breakpoint_set, .address = @intCast(i) });
        } else {
            stream.publish(.{
                .core = .cpu0,
                .virtual_ns = i,
                .kind = .uart_byte,
                .payload = .{ .uart = .{ .channel = 0, .byte = @truncate(i) } },
            });
        }
        if (i % 16 == 15) try drainChurn(&stream, id, &out, &seen, &last);
    }
    try drainChurn(&stream, id, &out, &seen, &last);
    try std.testing.expectEqual(@as(usize, 6), seen);
}
