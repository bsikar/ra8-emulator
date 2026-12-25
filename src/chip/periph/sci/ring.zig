//! A serial channel's receive ring: the bytes a host or a device on the line
//! has driven back and the firmware has not read out of RDR yet.
//!
//! Split out of src/chip/periph/sci/sci.zig, which owns the channel, the status words
//! and the transmit gate, the same way src/chip/periph/sci/line.zig owns the
//! console line buffer.
//!
//! FIXED CAPACITY ON PURPOSE. There is no allocator below the bus in this
//! model, and a real UART drops what it cannot hold too. What makes the drop
//! worth reporting rather than swallowing is that it is an OVERRUN: a
//! character arrived with the previous one still unread, which is exactly
//! what CSR.ORER reports. So `push` says whether it lost anything and the
//! channel latches that into the flag; see src/chip/periph/sci/status.zig for the
//! bit and for what clears it.

const std = @import("std");

/// How many unread bytes a channel can hold.
pub const limits = struct {
    pub const rx_queue: usize = 512;
};

/// A host-to-firmware byte ring.
pub const Ring = struct {
    bytes: [limits.rx_queue]u8 = undefined,
    head: usize = 0,
    tail: usize = 0,
    /// Bytes lost because the ring was full, kept for the run report.
    dropped: u32 = 0,

    pub fn empty(self: *const Ring) bool {
        return self.head == self.tail;
    }

    /// Queue what fits and count what does not. Returns true when anything
    /// was lost, which is the overrun the channel raises CSR.ORER for.
    pub fn push(self: *Ring, data: []const u8) bool {
        for (data, 0..) |byte, i| {
            const next = (self.tail + 1) % limits.rx_queue;
            if (next == self.head) {
                self.dropped +|= @intCast(@min(data.len - i, std.math.maxInt(u32)));
                return true;
            }
            self.bytes[self.tail] = byte;
            self.tail = next;
        }
        return false;
    }

    /// The oldest unread byte, left where it is (RA8EMU-949).
    pub fn first(self: *const Ring) ?u8 {
        if (self.empty()) return null;
        return self.bytes[self.head];
    }

    pub fn pop(self: *Ring) ?u8 {
        if (self.empty()) return null;
        const byte = self.bytes[self.head];
        self.head = (self.head + 1) % limits.rx_queue;
        return byte;
    }
};

const sci_ring = @This();

test "bytes come back out in the order they went in" {
    var ring = sci_ring.Ring{};
    try std.testing.expect(ring.empty());
    try std.testing.expect(!ring.push("OK"));
    try std.testing.expect(!ring.empty());
    try std.testing.expectEqual(@as(?u8, 'O'), ring.pop());
    try std.testing.expectEqual(@as(?u8, 'K'), ring.pop());
    try std.testing.expectEqual(@as(?u8, null), ring.pop());
    try std.testing.expect(ring.empty());
}

test "a push that fits reports no overrun" {
    var ring = sci_ring.Ring{};
    var block: [sci_ring.limits.rx_queue - 1]u8 = undefined;
    @memset(&block, 'x');
    try std.testing.expect(!ring.push(&block));
    try std.testing.expectEqual(@as(u32, 0), ring.dropped);
}

test "a push past the end reports the overrun and counts what it lost" {
    var ring = sci_ring.Ring{};
    var block: [sci_ring.limits.rx_queue + 3]u8 = undefined;
    @memset(&block, 'y');
    try std.testing.expect(ring.push(&block));
    // One slot stays open to tell full from empty, so four bytes are lost.
    try std.testing.expectEqual(@as(u32, 4), ring.dropped);
}

test "a full ring keeps what it already had" {
    var ring = sci_ring.Ring{};
    var block: [sci_ring.limits.rx_queue - 1]u8 = undefined;
    @memset(&block, 'a');
    _ = ring.push(&block);
    try std.testing.expect(ring.push("z"));
    try std.testing.expectEqual(@as(?u8, 'a'), ring.pop());
    try std.testing.expectEqual(@as(u32, 1), ring.dropped);
}

test "draining makes room again" {
    var ring = sci_ring.Ring{};
    var block: [sci_ring.limits.rx_queue - 1]u8 = undefined;
    @memset(&block, 'b');
    _ = ring.push(&block);
    _ = ring.pop();
    try std.testing.expect(!ring.push("c"));
}

test "a full ring drops the rest instead of wrapping over unread bytes" {
    var ring = sci_ring.Ring{};
    var payload: [sci_ring.limits.rx_queue]u8 = undefined;
    @memset(&payload, 'x');
    try std.testing.expect(ring.push(&payload));
    try std.testing.expectEqual(@as(u32, 1), ring.dropped);
    try std.testing.expectEqual(@as(u8, 'x'), ring.pop().?);
}

test "overrun counter saturates instead of panicking at u32 max" {
    var ring = sci_ring.Ring{ .dropped = std.math.maxInt(u32) - 1 };
    var block: [sci_ring.limits.rx_queue + 4]u8 = undefined;
    @memset(&block, 'z');
    try std.testing.expect(ring.push(&block));
    try std.testing.expectEqual(std.math.maxInt(u32), ring.dropped);
}
