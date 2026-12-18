//! FPMul from the Arm ARM (DDI0553), the arithmetic behind VMUL, and the
//! VNMUL form, which negates the rounded product with FPNeg (so a NaN result
//! has its sign flipped too).
//!
//! NaN operands are handled first. Then infinity times zero is invalid
//! (default NaN, IOC); otherwise an infinity or a zero operand gives an
//! infinity or zero whose sign is the XOR of the operand signs. Everything
//! else is the exact product, rounded once by FPRound.
const std = @import("std");

const format = @import("../format.zig");

const chip_root = @import("../../../../root.zig");

const Format = format.Format;
const Fpscr = @import("../fpscr.zig").Fpscr;
const nan = @import("../nan.zig");
const round = @import("../round.zig");
const unpack_mod = @import("../unpack.zig");
pub const vectors = @import("vectors.zig");

pub fn mul(comptime fmt: Format, op1: fmt.Bits(), op2: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const a = unpack_mod.unpack(fmt, op1, fpscr);
    const b = unpack_mod.unpack(fmt, op2, fpscr);
    if (nan.processNaNs(fmt, a.kind, b.kind, op1, op2, fpscr)) |result| return result;
    const inf1 = a.kind == .infinity;
    const inf2 = b.kind == .infinity;
    const zero1 = a.kind == .zero;
    const zero2 = b.kind == .zero;
    if ((inf1 and zero2) or (zero1 and inf2)) {
        fpscr.ioc = 1;
        return nan.defaultNaN(fmt);
    }
    const sign = a.sign ^ b.sign;
    if (inf1 or inf2) return fmt.infinity(sign);
    if (zero1 or zero2) return fmt.zero(sign);
    const product = format.Real{
        .sign = sign,
        .mant = a.real.mant * b.real.mant,
        .exp = a.real.exp + b.real.exp,
    };
    return round.round(fmt, product, fpscr, fpscr.rmode);
}

/// VNMUL: FPNeg(FPMul(op1, op2)).
pub fn nmul(comptime fmt: Format, op1: fmt.Bits(), op2: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    return mul(fmt, op1, op2, fpscr) ^ signBit(fmt);
}

pub fn signBit(comptime fmt: Format) fmt.Bits() {
    return @as(fmt.Bits(), 1) << @intCast(fmt.width() - 1);
}

const test_format = chip_root.core.cpu.fpu.format;

const test_mul = @This();

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

test "the sign bit is the top bit of each format" {
    try std.testing.expectEqual(@as(u32, 0x8000_0000), test_mul.signBit(test_format.single));
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), test_mul.signBit(test_format.double));
}

test "an exact product raises no flags" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(
        @as(u32, 0x4180_0000),
        test_mul.mul(test_format.single, 0x4080_0000, 0x4080_0000, &fpscr),
    );
    try std.testing.expectEqual(test_Fpscr{}, fpscr);
}

test "a full-width double product rounds once" {
    var fpscr = test_Fpscr{};
    const third: u64 = 0x3FD5_5555_5555_5555;
    try std.testing.expectEqual(
        @as(u64, 0x3FBC_71C7_1C71_C71C),
        test_mul.mul(test_format.double, third, third, &fpscr),
    );
    try std.testing.expectEqual(@as(u1, 1), fpscr.ixc);
}

test "nmul flips only the sign of the rounded product" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(
        @as(u32, 0xC180_0000),
        test_mul.nmul(test_format.single, 0x4080_0000, 0x4080_0000, &fpscr),
    );
}

test {
    _ = vectors;
}
