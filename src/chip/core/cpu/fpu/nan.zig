//! NaN handling from the Arm ARM (DDI0553): FPDefaultNaN, FPProcessNaN and
//! FPProcessNaNs. A signalling NaN operand is quietened and sets IOC; with
//! FPSCR.DN set the result is always the default NaN instead of a propagated
//! operand. Between two NaN operands, any signalling NaN beats any quiet one,
//! and the first operand beats the second.
const std = @import("std");

const Format = @import("format.zig").Format;
const Fpscr = @import("fpscr.zig").Fpscr;
const Kind = @import("unpack.zig").Kind;

const chip_root = @import("../../../root.zig");

/// Positive, all-ones exponent, only the top fraction bit set:
/// 0x7FC00000 in single precision.
pub fn defaultNaN(comptime fmt: Format) fmt.Bits() {
    return fmt.pack(0, fmt.expMask(), quietBit(fmt));
}

pub fn quietBit(comptime fmt: Format) fmt.Bits() {
    return @as(fmt.Bits(), 1) << (fmt.frac_bits - 1);
}

pub fn processNaN(comptime fmt: Format, kind: Kind, op: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    var result = op;
    if (kind == .snan) {
        result |= quietBit(fmt);
        fpscr.ioc = 1;
    }
    if (fpscr.dn == 1) result = defaultNaN(fmt);
    return result;
}

/// The NaN result of a two-operand operation, or null when neither operand
/// is a NaN and the operation goes on to compute.
pub fn processNaNs(
    comptime fmt: Format,
    kind1: Kind,
    kind2: Kind,
    op1: fmt.Bits(),
    op2: fmt.Bits(),
    fpscr: *Fpscr,
) ?fmt.Bits() {
    if (kind1 == .snan) return processNaN(fmt, kind1, op1, fpscr);
    if (kind2 == .snan) return processNaN(fmt, kind2, op2, fpscr);
    if (kind1 == .qnan) return processNaN(fmt, kind1, op1, fpscr);
    if (kind2 == .qnan) return processNaN(fmt, kind2, op2, fpscr);
    return null;
}

/// The NaN result of a three-operand operation (FPProcessNaNs3), or null.
/// Any signalling NaN beats any quiet one; within each, the first operand
/// beats the second and the second beats the third.
pub fn processNaNs3(
    comptime fmt: Format,
    kinds: [3]Kind,
    ops: [3]fmt.Bits(),
    fpscr: *Fpscr,
) ?fmt.Bits() {
    for (kinds, ops) |kind, op| if (kind == .snan) return processNaN(fmt, kind, op, fpscr);
    for (kinds, ops) |kind, op| if (kind == .qnan) return processNaN(fmt, kind, op, fpscr);
    return null;
}

const format = chip_root.core.cpu.fpu.format;

const nan = @This();

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

test "the default NaN is 0x7FC00000 and 0x7FF8000000000000" {
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), nan.defaultNaN(format.single));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), nan.defaultNaN(format.double));
}

test "a quiet NaN passes through untouched and raises nothing" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(@as(u32, 0xFFC0_1234), nan.processNaN(format.single, .qnan, 0xFFC0_1234, &fpscr));
    try std.testing.expectEqual(test_Fpscr{}, fpscr);
}

test "a signalling NaN is quietened, keeps sign and payload, and sets IOC" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(@as(u32, 0xFFC0_0005), nan.processNaN(format.single, .snan, 0xFF80_0005, &fpscr));
    try std.testing.expectEqual(@as(u1, 1), fpscr.ioc);
}

test "DN replaces the result but a signalling NaN still sets IOC" {
    var fpscr = test_Fpscr{ .dn = 1 };
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), nan.processNaN(format.single, .snan, 0xFF80_0005, &fpscr));
    try std.testing.expectEqual(@as(u1, 1), fpscr.ioc);
}

test "two operands: signalling beats quiet, then the first beats the second" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(
        @as(?u32, 0x7FC0_0002),
        nan.processNaNs(format.single, .qnan, .snan, 0x7FC0_0001, 0x7F80_0002, &fpscr),
    );
    try std.testing.expectEqual(
        @as(?u32, 0x7FC0_0001),
        nan.processNaNs(format.single, .qnan, .qnan, 0x7FC0_0001, 0x7FC0_0002, &fpscr),
    );
    try std.testing.expectEqual(
        @as(?u32, null),
        nan.processNaNs(format.single, .nonzero, .zero, 0x3F80_0000, 0, &fpscr),
    );
}
