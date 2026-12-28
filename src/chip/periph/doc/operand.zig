//! Width check for DOC data input register DODIR (+0x0C).
//!
//! DOCR.DOBW selects 16-bit (0) or 32-bit (1) operands. Accesses starting at
//! lane 0 that are at least as wide as DOBW are accepted; narrower or
//! lane-shifted stores are refused and counted without running an operation.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// The operand widths DOCR.DOBW selects, in bytes.
pub const bytes = struct {
    /// DOBW clear: the 16-bit unit, and what every in-tree helper programs.
    pub const narrow: u32 = 2;
    /// DOBW set: the 32-bit unit.
    pub const wide: u32 = 4;
};

/// How many bytes of operand the unit is waiting for.
fn operandBytes(wide: bool) u32 {
    return if (wide) bytes.wide else bytes.narrow;
}

/// Does an access starting `lane` bytes into DODIR and `width` bytes wide
/// carry a whole operand? It has to start at the bottom of the register and
/// be at least as wide as the operand; anything else names part of it.
pub fn carriedBy(lane: u32, width: u3, wide: bool) bool {
    return lane == 0 and @as(u32, width) >= operandBytes(wide);
}

const mod = chip_root.periph.doc.operand;

test "the operand is two bytes with DOBW clear and four with it set" {
    try std.testing.expectEqual(@as(u32, 2), mod.operandBytes(false));
    try std.testing.expectEqual(@as(u32, 4), mod.operandBytes(true));
}

test "a store has to start at the bottom of the register" {
    for ([_]u32{ 1, 2, 3 }) |lane| {
        try std.testing.expect(!mod.carriedBy(lane, 4, false));
        try std.testing.expect(!mod.carriedBy(lane, 4, true));
    }
}

test "a 16-bit operand rides a halfword store and anything wider" {
    try std.testing.expect(mod.carriedBy(0, 2, false));
    try std.testing.expect(mod.carriedBy(0, 4, false));
    try std.testing.expect(!mod.carriedBy(0, 1, false));
}

test "a 32-bit operand needs the whole word" {
    try std.testing.expect(mod.carriedBy(0, 4, true));
    try std.testing.expect(!mod.carriedBy(0, 2, true));
    try std.testing.expect(!mod.carriedBy(0, 1, true));
}

test "the halfword ra8_hal/doc.zig writes through a uint16_t pointer carries" {
    // volatile uint16_t* dodir = (volatile uint16_t*)&reg->DODIR, with
    // DOCR.DOBW clear: lane 0, two bytes wide, 16-bit operand.
    try std.testing.expect(mod.carriedBy(0, 2, false));
}
