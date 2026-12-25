//! RIIC restart window: ICCR2.RS remains set until cleared by a subsequent
//! ICCR2 read/access (HUM Ch 39.11 Note, p 2434).
//!
//! ICDRT writes issued while RS = 1 are dropped and counted. One readback is
//! the minimal observable window; any later touch of ICCR2 retires a standing
//! restart condition.
const flag = @import("flags.zig");

/// One channel's restart window.
pub const Restart = struct {
    /// A restart has been requested and RS has not been read back clear yet.
    pending: bool = false,
    /// Stores to ICDRT made while RS still read 1. Silicon drops them; dev
    /// clocked them out.
    dropped: u32 = 0,

    /// A repeated START was accepted on a busy bus: the condition is in
    /// flight and RS reads 1 until the driver looks.
    pub fn request(self: *Restart) void {
        self.pending = true;
    }

    /// The look the driver spins on. The condition is issued as it happens,
    /// so RS reads 0 from here on. Answers whether it had been standing.
    pub fn observe(self: *Restart) bool {
        const was_pending = self.pending;
        self.pending = false;
        return was_pending;
    }

    /// Whether an ICDRT store right now carries nothing.
    pub fn blocks(self: *const Restart) bool {
        return self.pending;
    }

    /// Count a store the window swallowed.
    pub fn note(self: *Restart) void {
        self.dropped +%= 1;
    }

    /// The bits RS occupies, cleared out of a shadow byte.
    pub fn without(value: u8) u8 {
        return value & ~flag.iccr2.rs;
    }

    /// A reset closes the window; the run's record of it stays.
    pub fn clear(self: *Restart) void {
        self.pending = false;
    }

    pub fn quiet(self: *const Restart) bool {
        return self.dropped == 0;
    }
};

test "riic restart request, observe, blocks, and without manage RS window" {
    var r: Restart = .{};
    try std.testing.expect(!r.blocks());
    try std.testing.expect(!r.observe());
    try std.testing.expect(r.quiet());
    r.request();
    try std.testing.expect(r.blocks());
    try std.testing.expect(r.observe());
    try std.testing.expect(!r.blocks());
    try std.testing.expect(!r.observe());
    try std.testing.expectEqual(@as(u8, 0xFF & ~flag.iccr2.rs), Restart.without(0xFF));
    try std.testing.expectEqual(@as(u8, 0x00), Restart.without(flag.iccr2.rs));
}

test "riic restart note wraps dropped counter and clear preserves history" {
    var r: Restart = .{ .dropped = std.math.maxInt(u32) };
    r.request();
    r.note();
    try std.testing.expectEqual(@as(u32, 0), r.dropped);
    r.note();
    try std.testing.expect(!r.quiet());
    r.clear();
    try std.testing.expect(!r.blocks());
    try std.testing.expectEqual(@as(u32, 1), r.dropped);
}

const std = @import("std");
