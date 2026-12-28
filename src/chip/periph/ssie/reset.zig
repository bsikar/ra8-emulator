//! SSIE software reset: SSIFCR.SSIRST (bit 16, offset +0x10, HUM Ch 46.2.3).
//!
//! Rising edge empties the TX FIFO and clears SSICR.TEN/REN while retaining
//! mode bits (HUM Table 46.9 contract). The bit is held in shadow (not
//! self-clearing), matching RFRST/TFRST edge-triggered behavior in `fifo.zig`.
//! Unmodelled Table 46.9 registers remain untouched in shadow; SSISR is
//! computed on read.

const std = @import("std");

const chip_root = @import("../../root.zig");

/// SSIFCR.SSIRST (ra8_hal/regs/ssie.zig `ra8_ssie_mask_ssirst`).
pub const mask = struct {
    pub const ssirst: u32 = 0x0001_0000;
};

/// SSICR bits the reset takes down. The mode bits above these ride through.
pub const clears = struct {
    /// SSICR.REN | SSICR.TEN, the pair ra8_hal/ssie.zig says the reset touches.
    pub const enables: u32 = 0x0000_0003;
};

/// Whether this store asks for the reset, given what SSIFCR held before.
/// Only a rising edge resets, so a driver leaving the bit set and then
/// writing another SSIFCR field does not reset the channel a second time.
pub fn asserted(before: u32, after: u32) bool {
    return after & ~before & mask.ssirst != 0;
}

/// What SSICR keeps across the reset: everything but the two enables.
pub fn control(ssicr: u32) u32 {
    return ssicr & ~clears.enables;
}

const reset = chip_root.periph.ssie.reset;

test "only a rising edge of SSIRST asks for the reset" {
    try std.testing.expect(reset.asserted(0, reset.mask.ssirst));
    try std.testing.expect(!reset.asserted(reset.mask.ssirst, reset.mask.ssirst));
    try std.testing.expect(!reset.asserted(reset.mask.ssirst, 0));
    try std.testing.expect(!reset.asserted(0, 0));
}

test "the FIFO reset bits are not the software reset" {
    // RFRST | TFRST, which fifo.zig owns.
    try std.testing.expect(!reset.asserted(0, 0x0000_0003));
}

test "the reset keeps every SSICR bit but the two enables" {
    try std.testing.expectEqual(@as(u32, 0), reset.control(reset.clears.enables));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFC), reset.control(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u32, 0x0000_0040), reset.control(0x0000_0043));
}
