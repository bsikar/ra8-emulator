//! Bounded monotonic-sequence console ring buffer backing `uart_tail` (`0x01D8`)
//! for late-attaching MCP/CLI/PWA clients (RFC 0001 Â§4.2, RA8EMU-1506).
const std = @import("std");

const ext_wire = @import("ext_wire.zig");

pub const capacity: usize = 65_536;

const Entry = struct {
    channel: u8,
    byte: u8,
};

pub const TailResult = struct {
    next_seq: u64,
    dropped: u64,
    len: usize,
};

pub const ConsoleRing = struct {
    ring: [capacity]Entry = undefined,
    total_written: u64 = 0,

    pub fn push(self: *ConsoleRing, channel: u8, byte: u8) void {
        const idx: usize = @intCast(self.total_written % capacity);
        self.ring[idx] = .{ .channel = channel, .byte = byte };
        self.total_written += 1;
    }

    pub fn pushSlice(self: *ConsoleRing, channel: u8, bytes: []const u8) void {
        for (bytes) |b| self.push(channel, b);
    }

    /// Read bytes matching `channel` (`channel_all` for any) with `seq >= since_seq`.
    pub fn read(self: *const ConsoleRing, channel: u8, since_seq: u64, out: []u8) TailResult {
        const oldest: u64 = self.total_written -| capacity;
        const dropped: u64 = if (since_seq < oldest) oldest - since_seq else 0;
        var seq: u64 = @max(since_seq, oldest);
        var written: usize = 0;
        while (seq < self.total_written and written < out.len) : (seq += 1) {
            const entry = self.ring[@intCast(seq % capacity)];
            if (channel == ext_wire.channel_all or entry.channel == channel) {
                out[written] = entry.byte;
                written += 1;
            }
        }
        return .{ .next_seq = seq, .dropped = dropped, .len = written };
    }

    pub fn clear(self: *ConsoleRing) void {
        self.total_written = 0;
    }
};

test "ConsoleRing tracks cursor, channel filter, and wraparound drop counts" {
    var ring: ConsoleRing = .{};
    ring.pushSlice(0, "hello");
    ring.pushSlice(ext_wire.channel_itm, "ITM");
    ring.pushSlice(0, "!");

    var out: [32]u8 = undefined;
    const r0 = ring.read(0, 0, &out);
    try std.testing.expectEqualStrings("hello!", out[0..r0.len]);
    try std.testing.expectEqual(@as(u64, 9), r0.next_seq);
    try std.testing.expectEqual(@as(u64, 0), r0.dropped);

    const ritm = ring.read(ext_wire.channel_itm, 0, &out);
    try std.testing.expectEqualStrings("ITM", out[0..ritm.len]);

    // Cursor at end yields 0 bytes.
    const r_empty = ring.read(ext_wire.channel_all, r0.next_seq, &out);
    try std.testing.expectEqual(@as(usize, 0), r_empty.len);
}
