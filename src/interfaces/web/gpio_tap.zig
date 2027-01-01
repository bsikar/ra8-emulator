//! Non-destructive GPIO pin transition ring and LED1..3 telemetry helper for
//! `ra8.web` (`RA8EMU-1733`).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const gpio = @import("ra8_chip").periph.gpio;
const session_json = @import("session_json.zig");

pub const event_capacity: usize = 512;

pub const PinEvent = struct {
    seq: u64 = 0,
    time_ns: u64 = 0,
    port: u8 = 0,
    levels: u16 = 0,
    changed_mask: u16 = 0,
    origin: gpio.Gpio.EventOrigin = .firmware,
};

pub const GpioTraceRing = struct {
    events: [event_capacity]PinEvent = @splat(.{}),
    total_events: u64 = 0,
    prev_tap: ?gpio.Gpio.EventTap = null,
    board_ptr: ?*const Board = null,

    pub fn resetStream(self: *GpioTraceRing) void {
        self.prev_tap = null;
        self.board_ptr = null;
    }

    pub fn attachBoard(self: *GpioTraceRing, brd: *Board) void {
        self.resetStream();
        self.board_ptr = brd;
        self.prev_tap = brd.pins.event_tap;
        brd.pins.observeEvents(.{ .context = self, .changedFn = onPortChanged });
    }

    fn onPortChanged(
        ctx: *anyopaque,
        port: u8,
        levels: u16,
        changed_mask: u16,
        origin: gpio.Gpio.EventOrigin,
    ) void {
        const self: *GpioTraceRing = @ptrCast(@alignCast(ctx));
        if (self.prev_tap) |prev| prev.changedFn(prev.context, port, levels, changed_mask, origin);
        const now_ns = if (self.board_ptr) |b| b.time.base.now() else 0;
        self.record(now_ns, port, levels, changed_mask, origin);
    }

    pub fn record(
        self: *GpioTraceRing,
        time_ns: u64,
        port: u8,
        levels: u16,
        changed_mask: u16,
        origin: gpio.Gpio.EventOrigin,
    ) void {
        const seq = self.total_events;
        self.events[@intCast(seq % event_capacity)] = .{
            .seq = seq,
            .time_ns = time_ns,
            .port = port,
            .levels = levels,
            .changed_mask = changed_mask,
            .origin = origin,
        };
        self.total_events +%= 1;
    }

    pub fn writeSnapshotJson(
        self: *const GpioTraceRing,
        brd: *const Board,
        since_seq: u64,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("{{\"seq\":{d},\"leds\":", .{self.total_events});
        try writeLedsJson(brd, writer);
        try writer.writeAll(",\"ports\":[");
        for (0..gpio.port_count) |p| {
            if (p > 0) try writer.writeByte(',');
            const port_idx: u8 = @intCast(p);
            try writer.print("{{\"port\":{d},\"level\":{d},\"dir\":{d}}}", .{
                p, brd.pins.portLevel(port_idx), brd.pins.ports[p].pdr,
            });
        }
        try writer.writeAll("],\"events\":[");
        const head = self.total_events;
        const oldest = head -| event_capacity;
        const start = @max(since_seq, oldest);
        var idx = start;
        var emitted: usize = 0;
        while (idx < head) : (idx += 1) {
            const ev = self.events[@intCast(idx % event_capacity)];
            if (emitted > 0) try writer.writeByte(',');
            try writer.print(
                "{{\"seq\":{d},\"time_ns\":{d},\"port\":{d},\"levels\":{d},\"mask\":{d},\"origin\":\"{s}\"}}",
                .{ ev.seq, ev.time_ns, ev.port, ev.levels, ev.changed_mask, @tagName(ev.origin) },
            );
            emitted += 1;
        }
        try writer.writeAll("]}");
    }
};

/// Bitmask of board LED1..3 levels (bit 0 = LED1, bit 1 = LED2, bit 2 = LED3).
pub fn ledMask(brd: *const Board) u8 {
    var mask: u8 = 0;
    for (gpio.leds, 0..) |led, i| {
        if (brd.pins.pinLevel(led.port, led.pin)) {
            mask |= (@as(u8, 1) << @intCast(i));
        }
    }
    return mask;
}

pub fn writeLedsJson(brd: *const Board, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const css_colors = [_][]const u8{ "#5b8def", "#54b87a", "#d9776c" };
    const keys = [_][]const u8{ "led1", "led2", "led3" };
    try writer.writeByte('[');
    for (gpio.leds, 0..) |led, i| {
        if (i > 0) try writer.writeByte(',');
        const on = brd.pins.pinLevel(led.port, led.pin);
        const edges = if (i < brd.pins.led_edges.len) brd.pins.led_edges[i] else 0;
        const color = if (i < css_colors.len) css_colors[i] else "#dce0ec";
        const key = if (i < keys.len) keys[i] else "led";
        try writer.print("{{\"id\":\"{s}\",\"name\":", .{key});
        try session_json.writeJsonEscaped(writer, led.name);
        try writer.print(",\"port\":{d},\"pin\":{d},\"on\":{},\"edges\":{d},\"color\":\"{s}\"}}", .{
            led.port, led.pin, on, edges, color,
        });
    }
    try writer.writeByte(']');
}

test "GpioTraceRing records port transitions and serializes LEDs and waveforms" {
    var brd = Board.init(std.testing.allocator);
    defer brd.deinit();
    var ring: GpioTraceRing = .{};
    ring.attachBoard(&brd);
    brd.pins.setInput(6, 0, true);
    try std.testing.expectEqual(@as(u64, 1), ring.total_events);
    try std.testing.expectEqual(@as(u8, 1), ledMask(&brd));

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try ring.writeSnapshotJson(&brd, 0, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"led1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"port\":6") != null);
}
