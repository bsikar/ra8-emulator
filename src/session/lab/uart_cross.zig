//! Virtual full-duplex UART crossover link (RA8EMU-1457, ADR 0004 D20).
//!
//! Connects two virtual boards' UART endpoints `(A <-> B)` with baud-derived
//! serialization delay, optional RTS/CTS flow control, link impairment, and
//! deterministic `logic.LogicRecorder` TX/RX pin waveform tapping.
const std = @import("std");

const impairment = @import("impairment.zig");
const logic = @import("logic.zig");

pub const Side = enum(u16) { a = 0, b = 1 };

pub const ByteCallback = struct {
    context: *anyopaque,
    onByteFn: *const fn (*anyopaque, Side, u64, u8) anyerror!void,
};

const LogicTap = struct {
    recorder: *logic.LogicRecorder,
    allocator: std.mem.Allocator,
    a_tx_ch: u16,
    b_tx_ch: u16,
};

pub const UartCrossover = struct {
    baud_rate: u32 = 115_200,
    rts_a_ready: bool = true,
    rts_b_ready: bool = true,
    tx_busy_until_a: u64 = 0,
    tx_busy_until_b: u64 = 0,
    bytes_a_to_b: u64 = 0,
    bytes_b_to_a: u64 = 0,
    rx_a: ?ByteCallback = null,
    rx_b: ?ByteCallback = null,
    logic_tap: ?LogicTap = null,
    queue: impairment.Queue,

    pub fn init(baud_rate: u32, profile: impairment.Profile) UartCrossover {
        return .{
            .baud_rate = if (baud_rate == 0) 115_200 else baud_rate,
            .queue = impairment.Queue.init(profile),
        };
    }

    pub fn deinit(self: *UartCrossover, allocator: std.mem.Allocator) void {
        self.queue.deinit(allocator);
    }

    fn bitPeriodNs(self: *const UartCrossover) u64 {
        return @max(std.time.ns_per_s / @max(@as(u64, self.baud_rate), 1), 1);
    }

    /// 10 bit periods per 8N1 character (1 start + 8 data + 1 stop).
    fn byteDurationNs(self: *const UartCrossover) u64 {
        return self.bitPeriodNs() * 10;
    }

    /// Transmit one byte from `from` to the opposite side at `now_ns`.
    pub fn sendByte(self: *UartCrossover, allocator: std.mem.Allocator, from: Side, now_ns: u64, byte: u8) !bool {
        const peer_ready = if (from == .a) self.rts_b_ready else self.rts_a_ready;
        if (!peer_ready) return false;

        const busy = if (from == .a) &self.tx_busy_until_a else &self.tx_busy_until_b;
        const start_ns = @max(now_ns, busy.*);
        const end_ns = start_ns +| self.byteDurationNs();
        busy.* = end_ns;

        if (self.logic_tap) |tap| {
            const ch = if (from == .a) tap.a_tx_ch else tap.b_tx_ch;
            try tap.recorder.recordUartByte(tap.allocator, start_ns, self.bitPeriodNs(), ch, byte);
        }

        const dst: Side = if (from == .a) .b else .a;
        const payload = [_]u8{byte};
        _ = try self.queue.submit(allocator, end_ns, @backingInt(from), @backingInt(dst), 0, &payload);
        if (from == .a) {
            self.bytes_a_to_b += 1;
        } else {
            self.bytes_b_to_a += 1;
        }
        return true;
    }

    pub fn sendSlice(
        self: *UartCrossover,
        allocator: std.mem.Allocator,
        from: Side,
        now_ns: u64,
        bytes: []const u8,
    ) !usize {
        var sent: usize = 0;
        for (bytes) |b| {
            if (!try self.sendByte(allocator, from, now_ns, b)) break;
            sent += 1;
        }
        return sent;
    }

    /// Deliver all UART bytes that have finished shifting and traversing the link by `now_ns`.
    pub fn pump(self: *UartCrossover, now_ns: u64) !usize {
        return try self.queue.drainDue(now_ns, self, deliverOne);
    }

    fn deliverOne(self: *UartCrossover, pkt: *const impairment.QueuedPacket) !void {
        if (pkt.len == 0) return;
        const dst: Side = if (pkt.dst_id == 0) .a else .b;
        const maybe_cb = if (dst == .a) self.rx_a else self.rx_b;
        if (maybe_cb) |cb| {
            try cb.onByteFn(cb.context, dst, pkt.deliver_at_ns, pkt.data[0]);
        }
    }
};

test "uart crossover delivers full-duplex bytes with baud timing and RTS gating" {
    const alloc = std.testing.allocator;
    var link = UartCrossover.init(1_000_000, .{});
    defer link.deinit(alloc);

    var sink_a: ByteSink = .{};
    var sink_b: ByteSink = .{};
    link.rx_a = sink_a.cb();
    link.rx_b = sink_b.cb();

    try std.testing.expectEqual(@as(usize, 2), try link.sendSlice(alloc, .a, 0, "HI"));
    try std.testing.expectEqual(@as(usize, 2), try link.sendSlice(alloc, .b, 0, "OK"));
    _ = try link.pump(9_999);
    try std.testing.expectEqual(@as(usize, 0), sink_b.len);

    _ = try link.pump(20_000);
    try std.testing.expectEqualStrings("HI", sink_b.buf[0..sink_b.len]);
    try std.testing.expectEqualStrings("OK", sink_a.buf[0..sink_a.len]);

    link.rts_b_ready = false;
    try std.testing.expect(!try link.sendByte(alloc, .a, 25_000, 'X'));
}

const ByteSink = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn cb(self: *ByteSink) ByteCallback {
        return .{ .context = self, .onByteFn = onByte };
    }

    fn onByte(ctx: *anyopaque, _: Side, _: u64, byte: u8) !void {
        const self: *ByteSink = @ptrCast(@alignCast(ctx));
        if (self.len < self.buf.len) {
            self.buf[self.len] = byte;
            self.len += 1;
        }
    }
};

test "uart crossover guards zero baud and saturates near maxInt(u64)" {
    var link: UartCrossover = .{ .baud_rate = 0, .queue = impairment.Queue.init(.{}) };
    defer link.deinit(std.testing.allocator);
    try std.testing.expect(try link.sendByte(std.testing.allocator, .a, std.math.maxInt(u64) - 5, 'X'));
    try std.testing.expectEqual(std.math.maxInt(u64), link.tx_busy_until_a);
}
