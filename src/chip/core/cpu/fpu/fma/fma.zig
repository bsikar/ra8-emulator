//! FPMulAdd from the Arm ARM (DDI0553): addend + op1*op2 with a single
//! rounding, the arithmetic behind VFMA, VFMS, VFNMA and VFNMS.
//!
//! NaNs are processed across all three operands, addend first. A quiet NaN
//! addend with infinity times zero still gives the default NaN and IOC.
//! Infinity times zero, or an infinite addend against an infinite product of
//! the other sign, is invalid; any other infinity wins; zeros of the same
//! sign keep it; an exact zero sum is +0, or -0 under RM. Everything else is
//! the exact sum of the addend and the full product, rounded once.
const std = @import("std");

const format = @import("../format.zig");

const chip_root = @import("../../../../root.zig");

const Format = format.Format;
const Real = format.Real;
const unpack_mod = @import("../unpack.zig");

const Unpacked = unpack_mod.Unpacked;
const Fpscr = @import("../fpscr.zig").Fpscr;
const nan = @import("../nan.zig");
const round = @import("../round.zig");
pub const vectors = @import("vectors.zig");

/// An exact value wide enough for a double-precision product (106 bits)
/// aligned against an addend.
pub const Wide = struct { sign: u1, mant: u256, exp: i32 };

/// How many bits of a wide sum go on to FPRound; anything below them folds
/// into a sticky bit. Far more than the 55 rounding ever looks at.
const narrow_bits: u16 = 120;

pub fn mulAdd(comptime fmt: Format, addend: fmt.Bits(), op1: fmt.Bits(), op2: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const a = unpack_mod.unpack(fmt, addend, fpscr);
    const x = unpack_mod.unpack(fmt, op1, fpscr);
    const y = unpack_mod.unpack(fmt, op2, fpscr);
    const inf_zero = (x.kind == .infinity and y.kind == .zero) or (x.kind == .zero and y.kind == .infinity);
    const kinds = [3]unpack_mod.Kind{ a.kind, x.kind, y.kind };
    if (nan.processNaNs3(fmt, kinds, .{ addend, op1, op2 }, fpscr)) |result| {
        if (a.kind == .qnan and inf_zero) return invalid(fmt, fpscr);
        return result;
    }
    const sign_p = x.sign ^ y.sign;
    const zero_p = x.kind == .zero or y.kind == .zero;
    if (specialInfZero(fmt, a, x, y, inf_zero, sign_p, zero_p, fpscr)) |result| return result;
    const product: Wide = if (zero_p)
        .{ .sign = sign_p, .mant = 0, .exp = 0 }
    else
        .{ .sign = sign_p, .mant = @as(u256, x.real.mant) * y.real.mant, .exp = x.real.exp + y.real.exp };
    const sum = exactSum(widen(a), product);
    if (sum.mant == 0) return fmt.zero(if (fpscr.rmode == .minus_inf) 1 else 0);
    return round.round(fmt, narrow(sum), fpscr, fpscr.rmode);
}

fn specialInfZero(
    comptime fmt: Format,
    a: anytype,
    x: anytype,
    y: anytype,
    inf_zero: bool,
    sign_p: u1,
    zero_p: bool,
    fpscr: *Fpscr,
) ?fmt.Bits() {
    const inf_p = x.kind == .infinity or y.kind == .infinity;
    if (inf_zero or (a.kind == .infinity and inf_p and a.sign != sign_p)) return invalid(fmt, fpscr);
    if (a.kind == .infinity) return fmt.infinity(a.sign);
    if (inf_p) return fmt.infinity(sign_p);
    if (a.kind == .zero and zero_p and a.sign == sign_p) return fmt.zero(a.sign);
    return null;
}

fn invalid(comptime fmt: Format, fpscr: *Fpscr) fmt.Bits() {
    fpscr.ioc = 1;
    return nan.defaultNaN(fmt);
}

fn widen(u: Unpacked) Wide {
    if (u.kind == .zero) return .{ .sign = u.sign, .mant = 0, .exp = 0 };
    return .{ .sign = u.real.sign, .mant = u.real.mant, .exp = u.real.exp };
}

/// One past the weight of the top set bit.
pub fn top(w: Wide) i32 {
    return w.exp + @as(i32, 256 - @as(i32, @clz(w.mant)));
}

/// x + y exactly, or exactly enough that FPRound cannot tell. When the
/// smaller term sits below both the larger term's last bit and a quarter
/// of the result's last place, any value in that range rounds the same, so
/// it becomes a one-unit stand-in there and the aligned sum stays narrow.
pub fn exactSum(x: Wide, y: Wide) Wide {
    if (x.mant == 0) return y;
    if (y.mant == 0) return x;
    const big = if (top(x) >= top(y)) x else y;
    var small = if (top(x) >= top(y)) y else x;
    const cut = @min(big.exp, top(big) - 57);
    if (top(small) <= cut - 1) small = .{ .sign = small.sign, .mant = 1, .exp = cut - 2 };
    const lo = @min(big.exp, small.exp);
    const bm = big.mant << @intCast(big.exp - lo);
    const sm = small.mant << @intCast(small.exp - lo);
    if (big.sign == small.sign) return .{ .sign = big.sign, .mant = bm + sm, .exp = lo };
    if (bm >= sm) return .{ .sign = big.sign, .mant = bm - sm, .exp = lo };
    return .{ .sign = small.sign, .mant = sm - bm, .exp = lo };
}

/// Fold a wide value to at most `narrow_bits` significant bits, keeping
/// whether anything below them was nonzero in the lowest bit.
pub fn narrow(w: Wide) Real {
    const len: i32 = 256 - @as(i32, @clz(w.mant));
    if (len <= narrow_bits) return .{ .sign = w.sign, .mant = @intCast(w.mant), .exp = w.exp };
    const k: u8 = @intCast(len - narrow_bits);
    const lost = w.mant & ((@as(u256, 1) << k) - 1);
    const kept = (w.mant >> k) | @intFromBool(lost != 0);
    return .{ .sign = w.sign, .mant = @intCast(kept), .exp = w.exp + k };
}

/// The four encodings, each FPMulAdd with FPNeg on its inputs.
pub fn vfma(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    return mulAdd(fmt, d, n, m, fpscr);
}

pub fn vfms(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    return mulAdd(fmt, d, neg(fmt, n), m, fpscr);
}

pub fn vfnma(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    return mulAdd(fmt, neg(fmt, d), neg(fmt, n), m, fpscr);
}

pub fn vfnms(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    return mulAdd(fmt, neg(fmt, d), n, m, fpscr);
}

fn neg(comptime fmt: Format, op: fmt.Bits()) fmt.Bits() {
    return op ^ (@as(fmt.Bits(), 1) << @intCast(fmt.width() - 1));
}

const fma = @This();

const test_format = chip_root.core.cpu.fpu.format;

const test_nan = chip_root.core.cpu.fpu.nan;

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

fn test_w(sign: u1, mant: u256, exp: i32) fma.Wide {
    return .{ .sign = sign, .mant = mant, .exp = exp };
}

test "top is one past the weight of the highest set bit" {
    try std.testing.expectEqual(@as(i32, 3), fma.top(test_w(0, 0b101, 0)));
    try std.testing.expectEqual(@as(i32, -7), fma.top(test_w(0, 1, -8)));
}

test "close terms add exactly" {
    try std.testing.expectEqual(test_w(0, 13, 0), fma.exactSum(test_w(0, 3, 2), test_w(0, 1, 0)));
    try std.testing.expectEqual(test_w(1, 11, 0), fma.exactSum(test_w(0, 1, 0), test_w(1, 3, 2)));
}

test "a term far below the other's last bit becomes a stand-in two below the cut" {
    // big has 53 bits from 2^0, so the cut is min(0, 53 - 57) = -4.
    const big = test_w(0, 1 << 52, 0);
    const s = fma.exactSum(big, test_w(0, 12345, -900));
    try std.testing.expectEqual(@as(i32, -6), s.exp);
    try std.testing.expectEqual((@as(u256, 1) << 58) + 1, s.mant);
}

test "a wide product keeps its low bits against a nearby addend" {
    const product = test_w(0, (@as(u256, 1) << 105) + 1, -105);
    const s = fma.exactSum(product, test_w(1, 1, 0));
    try std.testing.expectEqual(test_w(0, 1, -105), s);
}

test "narrow keeps short values and folds long ones into a sticky bit" {
    try std.testing.expectEqual(test_format.Real{ .sign = 1, .mant = 5, .exp = 3 }, fma.narrow(test_w(1, 5, 3)));
    const r = fma.narrow(test_w(0, (@as(u256, 1) << 200) | 1, 0));
    try std.testing.expectEqual(@as(i32, 81), r.exp);
    try std.testing.expectEqual((@as(u128, 1) << 119) | 1, r.mant);
}

test "three-operand NaN priority: any sNaN, then the earliest qNaN" {
    var fpscr = test_Fpscr{};
    const got = test_nan.processNaNs3(
        test_format.single,
        .{ .qnan, .nonzero, .snan },
        .{ 0x7FC0_0001, 0x3F80_0000, 0x7F80_0003 },
        &fpscr,
    );
    try std.testing.expectEqual(@as(?u32, 0x7FC0_0003), got);
    try std.testing.expectEqual(@as(u1, 1), fpscr.ioc);
    try std.testing.expectEqual(
        @as(?u32, null),
        test_nan.processNaNs3(test_format.single, .{ .zero, .nonzero, .zero }, .{ 0, 1, 0 }, &fpscr),
    );
}

test {
    _ = vectors;
}
