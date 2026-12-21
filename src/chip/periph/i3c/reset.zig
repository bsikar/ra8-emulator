//! I3C RSTCTL (+0x020, HUM Ch 40.2.4 p 2451): self-clearing reset commands.
//!
//! RI3CRST (b0), per-queue resets (b1..b6), and INTLRST (b16) auto-clear on
//! write and read back 0. Resetting idles the transfer state machine (clears
//! staged data, active address, and condition flags) while leaving
//! configuration shadow and responder MSDVAD intact.

const std = @import("std");

/// RSTCTL's offset in the channel window (ra8_i3c_regs.h).
pub const off: u32 = 0x020;

/// RSTCTL's bits (ra8_i3c_regs.h `ra8_i3c_rstctl_bits_t`).
pub const mask = struct {
    /// RI3CRST: the block's own software reset.
    pub const ri3crst: u32 = 0x0000_0001;
    pub const cmdqrst: u32 = 0x0000_0002;
    pub const rspqrst: u32 = 0x0000_0004;
    pub const tdbrst: u32 = 0x0000_0008;
    pub const rdbrst: u32 = 0x0000_0010;
    pub const ibiqrst: u32 = 0x0000_0020;
    pub const rsqrst: u32 = 0x0000_0040;
    /// INTLRST: flushes the internal state machines.
    pub const intlrst: u32 = 0x0001_0000;
    /// The six per-queue resets as one.
    pub const queues: u32 = cmdqrst | rspqrst | tdbrst | rdbrst | ibiqrst | rsqrst;
    /// Every bit this register defines.
    pub const any: u32 = ri3crst | queues | intlrst;
};

/// Whether this store asks for the channel to go back to idle. The two
/// whole-block resets do; a per-queue bit on its own does not, because what
/// each of those resets is not in this tree to read.
pub fn resetsChannel(value: u32) bool {
    return value & (mask.ri3crst | mask.intlrst) != 0;
}

/// Whether this store asks for anything at all.
pub fn requested(value: u32) bool {
    return value & mask.any != 0;
}

/// What the store leaves behind. Every defined bit is a command and is
/// spent, so RSTCTL reads back with none of them standing; an undefined bit
/// is not this file's to swallow and lands in the shadow as before.
pub fn stored(value: u32) u32 {
    return value & ~mask.any;
}

const rstctl = @This();

test "the two whole-block resets take the channel back to idle" {
    try std.testing.expect(rstctl.resetsChannel(rstctl.mask.ri3crst));
    try std.testing.expect(rstctl.resetsChannel(rstctl.mask.intlrst));
    // A per-queue bit on its own does not: what each one resets is not in
    // the tree to read, so it is spent and counted and no more.
    try std.testing.expect(!rstctl.resetsChannel(rstctl.mask.tdbrst));
    try std.testing.expect(!rstctl.resetsChannel(rstctl.mask.queues));
    try std.testing.expect(!rstctl.resetsChannel(0));
}

test "every defined bit is a request" {
    try std.testing.expect(rstctl.requested(rstctl.mask.ri3crst));
    try std.testing.expect(rstctl.requested(rstctl.mask.rsqrst));
    try std.testing.expect(rstctl.requested(rstctl.mask.intlrst));
    try std.testing.expect(!rstctl.requested(0));
    // Bit 7 is not one of RSTCTL's, so it asks for nothing.
    try std.testing.expect(!rstctl.requested(0x80));
}

test "the commands are spent and an undefined bit is not swallowed" {
    try std.testing.expectEqual(@as(u32, 0), rstctl.stored(rstctl.mask.ri3crst));
    try std.testing.expectEqual(@as(u32, 0), rstctl.stored(rstctl.mask.any));
    // Bit 7 and bit 17 are not defined here, so they land as before.
    try std.testing.expectEqual(@as(u32, 0x0002_0080), rstctl.stored(0x0003_00FF));
}
