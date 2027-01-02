//! Non-destructive UART (SCI0..9), SWO/ITM, and SEGGER RTT ring buffer for
//! `ra8.web` (`RA8EMU-1732`).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const itm = @import("ra8_chip").periph.itm;
const rtt = @import("ra8_chip").periph.rtt;
const sci = @import("ra8_chip").periph.sci;
const session_json = @import("session_json.zig");

pub const ring_capacity: usize = 16 * 1024;

pub const Source = enum(u8) {
    uart = 0,
    swo = 1,
    rtt = 2,

    pub fn label(self: Source) []const u8 {
        return @tagName(self);
    }
};

pub const Entry = struct {
    byte: u8 = 0,
    source: Source = .uart,
    channel: u8 = 8,
};

pub const SerialRing = struct {
    ring: [ring_capacity]Entry = @splat(.{}),
    total_bytes: u64 = 0,
    prev_sci_tap: ?sci.Tap = null,
    rtt_lines_seen: [rtt.block.limits.max_up]u32 = @splat(0),
    rtt_wrapped_seen: [rtt.block.limits.max_up]u32 = @splat(0),
    rtt_pending_seen: [rtt.block.limits.max_up]usize = @splat(0),
    itm_seen_len: usize = 0,

    pub fn resetStream(self: *SerialRing) void {
        self.prev_sci_tap = null;
        self.rtt_lines_seen = @splat(0);
        self.rtt_wrapped_seen = @splat(0);
        self.rtt_pending_seen = @splat(0);
        self.itm_seen_len = 0;
    }

    pub fn attachBoard(self: *SerialRing, brd: *Board) void {
        self.resetStream();
        self.prev_sci_tap = brd.serial.tap;
        brd.serial.tap = .{ .ctx = self, .sent = onSciByte };
    }

    fn onSciByte(ctx: *anyopaque, channel: usize, byte: u8) void {
        const self: *SerialRing = @ptrCast(@alignCast(ctx));
        if (self.prev_sci_tap) |prev| prev.sent(prev.ctx, channel, byte);
        self.pushByte(.uart, @intCast(@min(channel, 255)), byte);
    }

    pub fn pushByte(self: *SerialRing, source: Source, channel: u8, byte: u8) void {
        const slot: usize = @intCast(self.total_bytes % ring_capacity);
        self.ring[slot] = .{ .byte = byte, .source = source, .channel = channel };
        self.total_bytes +%= 1;
    }

    pub fn pushSlice(self: *SerialRing, source: Source, channel: u8, data: []const u8) void {
        for (data) |b| {
            self.pushByte(source, channel, b);
        }
    }

    /// Pull newly latched SEGGER RTT and SWO/ITM text into the unified ring.
    pub fn syncBoard(self: *SerialRing, brd: *const Board, itm_port: ?*const itm.Itm) void {
        self.syncRtt(brd);
        if (itm_port) |port| self.syncItm(port);
    }

    fn syncRtt(self: *SerialRing, brd: *const Board) void {
        const count: usize = @max(@as(usize, 1), @min(@as(usize, brd.trace.activeUpChannels()), rtt.block.limits.max_up));
        for (0..count) |ch| {
            const rline = brd.trace.channelLine(@intCast(ch)) orelse continue;
            const ch_u8: u8 = @intCast(ch);
            if (rline.lines != self.rtt_lines_seen[ch] or rline.wrapped != self.rtt_wrapped_seen[ch]) {
                self.rtt_lines_seen[ch] = rline.lines;
                self.rtt_wrapped_seen[ch] = rline.wrapped;
                self.rtt_pending_seen[ch] = 0;
                const completed = rline.slice();
                if (completed.len > 0) {
                    self.pushSlice(.rtt, ch_u8, completed);
                    self.pushByte(.rtt, ch_u8, '\n');
                }
            }
            const pend = rline.pending();
            if (pend.len > self.rtt_pending_seen[ch]) {
                self.pushSlice(.rtt, ch_u8, pend[self.rtt_pending_seen[ch]..]);
                self.rtt_pending_seen[ch] = pend.len;
            } else if (pend.len < self.rtt_pending_seen[ch]) {
                self.rtt_pending_seen[ch] = pend.len;
            }
        }
    }

    fn syncItm(self: *SerialRing, port: *const itm.Itm) void {
        const out = port.output();
        if (out.len > self.itm_seen_len) {
            self.pushSlice(.swo, 0, out[self.itm_seen_len..]);
            self.itm_seen_len = out.len;
        } else if (out.len < self.itm_seen_len) {
            self.itm_seen_len = out.len;
        }
    }

    pub fn writeSinceJson(
        self: *const SerialRing,
        since_seq: u64,
        filter: ?Source,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const head = self.total_bytes;
        const oldest = head -| ring_capacity;
        const start = @max(since_seq, oldest);
        const dropped = if (since_seq < oldest) oldest - since_seq else 0;
        try writer.print("{{\"seq\":{d},\"dropped\":{d},\"chunks\":[", .{ head, dropped });
        if (start < head) try self.writeGroupedChunks(start, head, filter, writer);
        try writer.writeAll("]}");
    }

    fn writeGroupedChunks(
        self: *const SerialRing,
        start: u64,
        head: u64,
        filter: ?Source,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        var pos = start;
        var emitted: usize = 0;
        var buf: [256]u8 = undefined;
        while (pos < head) {
            const first = self.ring[@intCast(pos % ring_capacity)];
            if (filter) |f| {
                if (first.source != f) {
                    pos += 1;
                    continue;
                }
            }
            const chunk_seq = pos;
            var n: usize = 0;
            while (pos < head and n < buf.len) {
                const cur = self.ring[@intCast(pos % ring_capacity)];
                if (cur.source != first.source or cur.channel != first.channel) break;
                buf[n] = cur.byte;
                n += 1;
                pos += 1;
            }
            if (emitted > 0) try writer.writeByte(',');
            try writer.print("{{\"seq\":{d},\"ch\":\"{s}\",\"sci\":{d},\"text\":", .{
                chunk_seq, first.source.label(), first.channel,
            });
            try session_json.writeJsonEscaped(writer, buf[0..n]);
            try writer.writeByte('}');
            emitted += 1;
        }
    }
};

test "SerialRing captures SCI UART, RTT, and SWO bytes and formats filtered JSON" {
    var ring: SerialRing = .{};
    ring.pushSlice(.uart, 8, "hello\n");
    ring.pushSlice(.swo, 0, "itm0\n");
    ring.pushSlice(.rtt, 0, "rtt0\n");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try ring.writeSinceJson(0, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"ch\":\"uart\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"ch\":\"swo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"ch\":\"rtt\"") != null);

    var filtered: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer filtered.deinit();
    try ring.writeSinceJson(0, .swo, &filtered.writer);
    try std.testing.expect(std.mem.indexOf(u8, filtered.written(), "itm0") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered.written(), "hello") == null);
}
