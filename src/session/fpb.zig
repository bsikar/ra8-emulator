//! Re-export of the chip FPB register and comparator model (`ra8_chip.periph.fpb`).
const std = @import("std");

const chip_fpb = @import("ra8_chip").periph.fpb;

pub const base = chip_fpb.base;
pub const offsets = chip_fpb.offsets;
pub const limits = chip_fpb.limits;
pub const ctrl_bits = chip_fpb.ctrl_bits;
pub const comp_enable = chip_fpb.comp_enable;
pub const ctrlReset = chip_fpb.ctrlReset;
pub const ctrlValue = chip_fpb.ctrlValue;
pub const Fpb = chip_fpb.Fpb;

const test_self = @This();

const test_fpb = test_self;

test "FP_CTRL reads version 2 with eight code comparators and no literals" {
    var unit = test_fpb.Fpb{};
    const ctrl = unit.read(test_fpb.offsets.ctrl).?;
    try std.testing.expectEqual(@as(u32, 1), ctrl >> 28);
    const code = ((ctrl >> 4) & 0x7) | (((ctrl >> 12) & 0x7) << 3);
    try std.testing.expectEqual(@as(u32, 8), code);
    try std.testing.expectEqual(@as(u32, 0), (ctrl >> 8) & 0xf);
    try std.testing.expectEqual(@as(u32, 0), ctrl & test_fpb.ctrl_bits.enable);
}

test "FP_CTRL only takes an enable written with KEY" {
    var unit = test_fpb.Fpb{};
    try std.testing.expect(unit.write(test_fpb.offsets.ctrl, test_fpb.ctrl_bits.enable));
    try std.testing.expect(!unit.enabled);
    _ = unit.write(test_fpb.offsets.ctrl, test_fpb.ctrl_bits.enable | test_fpb.ctrl_bits.key);
    try std.testing.expect(unit.enabled);
    try std.testing.expectEqual(
        test_fpb.ctrl_bits.enable,
        unit.read(test_fpb.offsets.ctrl).? & test_fpb.ctrl_bits.enable,
    );
    _ = unit.write(test_fpb.offsets.ctrl, test_fpb.ctrl_bits.key);
    try std.testing.expect(!unit.enabled);
}

test "comparators read back, FP_REMAP reads zero, other offsets are unclaimed" {
    var unit = test_fpb.Fpb{};
    try std.testing.expect(unit.write(test_fpb.offsets.comp0 + 7 * 4, 0x2200_0009));
    try std.testing.expectEqual(@as(u32, 0x2200_0009), unit.read(test_fpb.offsets.comp0 + 7 * 4).?);
    try std.testing.expect(unit.write(test_fpb.offsets.remap, 0xffff_ffff));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_fpb.offsets.remap).?);
    try std.testing.expectEqual(null, unit.read(test_fpb.limits.span));
    try std.testing.expectEqual(null, unit.read(test_fpb.offsets.comp0 + 2));
    try std.testing.expect(!unit.write(test_fpb.limits.span, 1));
}

test "an enabled comparator in an enabled unit matches its address" {
    var unit = test_fpb.Fpb{};
    _ = unit.write(test_fpb.offsets.comp0 + 4, 0x2200_0008 | test_fpb.comp_enable);
    _ = unit.write(test_fpb.offsets.comp0, 0x2200_0020);
    try std.testing.expectEqual(null, unit.matches(0x2200_0008));
    _ = unit.write(test_fpb.offsets.ctrl, test_fpb.ctrl_bits.enable | test_fpb.ctrl_bits.key);
    try std.testing.expectEqual(@as(?usize, 1), unit.matches(0x2200_0008));
    try std.testing.expectEqual(null, unit.matches(0x2200_0020));
    try std.testing.expectEqual(null, unit.matches(0x2200_000a));
}
