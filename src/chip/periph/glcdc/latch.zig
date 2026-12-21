//! GLCDC register-update latches: BG_EN (+0x1000 b8), GR1_EN (+0x1100 b0),
//! GR2_EN (+0x1200 b0).
//!
//! VEN auto-clears on write because frames composite synchronously in `scanOut`
//! with no inter-frame vsync interval. Layer registers apply immediately;
//! output-stage shadow promotion is handled by OUT_VLATCH.VEN in `out.zig`.

const std = @import("std");

/// The registers that carry a VEN, and which bit it is in each.
pub const latch = struct {
    pub const bg_en: u32 = 0x1000;
    pub const bg_ven: u32 = 0x0000_0100;
    pub const gr1_en: u32 = 0x1100;
    pub const gr2_en: u32 = 0x1200;
    pub const gr_ven: u32 = 0x0000_0001;
};

/// The VEN bit of the register at this offset, or zero when the register
/// does not have one.
fn bitAt(offset: u32) u32 {
    return switch (offset) {
        latch.bg_en => latch.bg_ven,
        latch.gr1_en, latch.gr2_en => latch.gr_ven,
        else => 0,
    };
}

/// Whether this store asks for a register update.
pub fn requested(offset: u32, value: u32) bool {
    return value & bitAt(offset) != 0;
}

/// What the store leaves behind. The command is spent, so it is never part
/// of the value firmware reads back; every other bit of the register, BG_EN.EN
/// among them, lands as it always did.
pub fn stored(offset: u32, value: u32) u32 {
    return value & ~bitAt(offset);
}

const test_latch = @This();

test "the three registers that carry a VEN, and no others" {
    try std.testing.expectEqual(@as(u32, 0x100), test_latch.bitAt(test_latch.latch.bg_en));
    try std.testing.expectEqual(@as(u32, 0x1), test_latch.bitAt(test_latch.latch.gr1_en));
    try std.testing.expectEqual(@as(u32, 0x1), test_latch.bitAt(test_latch.latch.gr2_en));
    // A layer's own registers do not, nor does the output stage's, which
    // commits on its own OUT_VLATCH inside out.zig.
    try std.testing.expectEqual(@as(u32, 0), test_latch.bitAt(0x1140));
    try std.testing.expectEqual(@as(u32, 0), test_latch.bitAt(0x140C));
}

test "a store asks for an update only when it carries that register's bit" {
    try std.testing.expect(test_latch.requested(test_latch.latch.bg_en, 0x101));
    try std.testing.expect(!test_latch.requested(test_latch.latch.bg_en, 0x1));
    try std.testing.expect(test_latch.requested(test_latch.latch.gr1_en, 0x1));
    try std.testing.expect(!test_latch.requested(test_latch.latch.gr1_en, 0x100));
    // Bit 8 in a GR_EN is not a VEN, and bit 0 in BG_EN is BG_EN.EN.
    try std.testing.expect(!test_latch.requested(0x1140, 0x101));
}

test "the command is spent and every other bit is kept" {
    // BG_EN.EN survives its own store: the driver sets EN and VEN together.
    try std.testing.expectEqual(@as(u32, 0x1), test_latch.stored(test_latch.latch.bg_en, 0x101));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FEFF), test_latch.stored(test_latch.latch.bg_en, 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u32, 0), test_latch.stored(test_latch.latch.gr2_en, 0x1));
    // A register with no VEN keeps the whole value.
    try std.testing.expectEqual(@as(u32, 0x101), test_latch.stored(0x1140, 0x101));
}
