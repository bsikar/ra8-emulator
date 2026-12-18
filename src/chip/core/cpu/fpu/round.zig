//! FPRound from the Arm ARM (DDI0553), M-profile: an exact nonzero real to
//! the nearest representable value under a rounding mode, raising the
//! cumulative flags the pseudocode raises.
//!
//! - Underflow is detected before rounding: a tiny result that is inexact sets
//!   UFC, even when rounding carries it up to the smallest normal.
//! - With FPSCR.FZ set, a result whose exponent is below the smallest normal
//!   flushes to a zero of the same sign and sets UFC only, never IXC.
//! - Overflow sets OFC and IXC, and gives infinity or the largest finite
//!   value depending on the mode and the sign.
const std = @import("std");

const format = @import("format.zig");

const chip_root = @import("../../../root.zig");

const Format = format.Format;
const Real = format.Real;
const fpscr_mod = @import("fpscr.zig");

const Fpscr = fpscr_mod.Fpscr;
const RMode = fpscr_mod.RMode;

/// Where the bits cut off below the rounding point sit, as a fraction of
/// one unit in the last place: the pseudocode's `error`.
pub const Err = enum { none, below_half, half, above_half };

pub const Cut = struct { int: u128, err: Err };

pub fn round(comptime fmt: Format, real: Real, fpscr: *Fpscr, mode: RMode) fmt.Bits() {
    const F = fmt.frac_bits;
    const min_exp = fmt.minExp();
    const exponent: i32 = @as(i32, 127 - @as(i32, @clz(real.mant))) + real.exp;
    if (fpscr.flushes(comptime fmt.width()) and exponent < min_exp) {
        fpscr.ufc = 1;
        return fmt.zero(real.sign);
    }
    var biased: i32 = if (exponent < min_exp) 0 else exponent - min_exp + 1;
    const cut = scale(real.mant, real.exp - (@max(exponent, min_exp) - F));
    var int_mant = cut.int;
    if (biased == 0 and cut.err != .none) fpscr.ufc = 1;
    if (roundsUp(mode, real.sign, cut.err, int_mant)) {
        int_mant += 1;
        if (int_mant == @as(u128, 1) << F) biased = 1;
        if (int_mant == @as(u128, 1) << (F + 1)) {
            biased += 1;
            int_mant >>= 1;
        }
    }
    if (biased >= fmt.expMask()) {
        fpscr.ofc = 1;
        fpscr.ixc = 1;
        return if (overflowsToInf(mode, real.sign)) fmt.infinity(real.sign) else fmt.maxNormal(real.sign);
    }
    if (cut.err != .none) fpscr.ixc = 1;
    return fmt.pack(real.sign, @intCast(biased), @intCast(int_mant & fmt.fracMask()));
}

fn roundsUp(mode: RMode, sign: u1, err: Err, int_mant: u128) bool {
    return switch (mode) {
        .nearest => err == .above_half or (err == .half and int_mant & 1 == 1),
        .plus_inf => err != .none and sign == 0,
        .minus_inf => err != .none and sign == 1,
        .zero => false,
    };
}

fn overflowsToInf(mode: RMode, sign: u1) bool {
    return switch (mode) {
        .nearest => true,
        .plus_inf => sign == 0,
        .minus_inf => sign == 1,
        .zero => false,
    };
}

/// mant * 2^shift split into its integer part and what was cut off below it.
pub fn scale(mant: u128, shift: i32) Cut {
    if (shift >= 0) return .{ .int = mant << @intCast(shift), .err = .none };
    const n: u32 = @intCast(-shift);
    if (n > 128) return .{ .int = 0, .err = .below_half };
    if (n == 128) return .{ .int = 0, .err = classify(mant, @as(u128, 1) << 127) };
    const rem = mant & ((@as(u128, 1) << @intCast(n)) - 1);
    return .{ .int = mant >> @intCast(n), .err = classify(rem, @as(u128, 1) << @intCast(n - 1)) };
}

fn classify(rem: u128, half: u128) Err {
    if (rem == 0) return .none;
    if (rem < half) return .below_half;
    if (rem == half) return .half;
    return .above_half;
}

const vector = chip_root.core.cpu.conformance.vector;

const test_format = chip_root.core.cpu.fpu.format;

const test_round = @This();

const test_fpscr_mod = chip_root.core.cpu.fpu.fpscr;

const test_Fpscr = test_fpscr_mod.Fpscr;

const test_RMode = test_fpscr_mod.RMode;

const test_Real = test_format.Real;

const In = struct { real: test_Real, mode: test_RMode = .nearest, fz: u1 = 0 };

const Out = struct { bits: u32, flags: u32 = 0 };

const V = vector.Vector(In, Out);

const test_ixc: u32 = 1 << 4;

const test_ufc: u32 = 1 << 3;

const test_ofc: u32 = 1 << 2;

fn round32(in: In) Out {
    var fpscr = test_Fpscr{ .fz = in.fz };
    const bits = test_round.round(test_format.single, in.real, &fpscr, in.mode);
    return .{ .bits = bits, .flags = fpscr.bits() & test_fpscr_mod.mask.cumulative };
}

fn r(sign: u1, mant: u128, exp: i32) test_Real {
    return .{ .sign = sign, .mant = mant, .exp = exp };
}

const one_and_half_ulp = r(0, (1 << 24) + 1, -24);

const single_vectors = [_]V{
    .{
        .encoding = "FPRound",
        .name = "1.0 exact",
        .input = .{ .real = r(0, 1, 0) },
        .expect = .{ .bits = 0x3F80_0000 },
    },
    .{
        .encoding = "FPRound",
        .name = "-1.0 exact",
        .input = .{ .real = r(1, 1, 0) },
        .expect = .{ .bits = 0xBF80_0000 },
    },
    .{
        .encoding = "FPRound",
        .name = "tie to even, RN",
        .input = .{ .real = one_and_half_ulp },
        .expect = .{ .bits = 0x3F80_0000, .flags = test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "tie, RP",
        .input = .{ .real = one_and_half_ulp, .mode = .plus_inf },
        .expect = .{ .bits = 0x3F80_0001, .flags = test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "tie, RM",
        .input = .{ .real = one_and_half_ulp, .mode = .minus_inf },
        .expect = .{ .bits = 0x3F80_0000, .flags = test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "tie, RZ",
        .input = .{ .real = one_and_half_ulp, .mode = .zero },
        .expect = .{ .bits = 0x3F80_0000, .flags = test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "0.75 ulp rounds up, RN",
        .input = .{ .real = r(0, (1 << 25) + 3, -25) },
        .expect = .{ .bits = 0x3F80_0001, .flags = test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "carry into the exponent",
        .input = .{ .real = r(0, (1 << 25) - 1, -24) },
        .expect = .{ .bits = 0x4000_0000, .flags = test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "largest normal exact",
        .input = .{ .real = r(0, 0xFF_FFFF, 104) },
        .expect = .{ .bits = 0x7F7F_FFFF },
    },
    .{
        .encoding = "FPRound",
        .name = "2^128 overflows to inf, RN",
        .input = .{ .real = r(0, 1, 128) },
        .expect = .{ .bits = 0x7F80_0000, .flags = test_ofc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "2^128 overflows to max, RZ",
        .input = .{ .real = r(0, 1, 128), .mode = .zero },
        .expect = .{ .bits = 0x7F7F_FFFF, .flags = test_ofc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "-2^128 to -max, RP",
        .input = .{ .real = r(1, 1, 128), .mode = .plus_inf },
        .expect = .{ .bits = 0xFF7F_FFFF, .flags = test_ofc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "-2^128 to -inf, RM",
        .input = .{ .real = r(1, 1, 128), .mode = .minus_inf },
        .expect = .{ .bits = 0xFF80_0000, .flags = test_ofc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "smallest denormal exact",
        .input = .{ .real = r(0, 1, -149) },
        .expect = .{ .bits = 0x0000_0001 },
    },
    .{
        .encoding = "FPRound",
        .name = "half the smallest denormal, RN",
        .input = .{ .real = r(0, 1, -150) },
        .expect = .{ .bits = 0x0000_0000, .flags = test_ufc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "half the smallest denormal, RP",
        .input = .{ .real = r(0, 1, -150), .mode = .plus_inf },
        .expect = .{ .bits = 0x0000_0001, .flags = test_ufc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "0.75 of the smallest denormal",
        .input = .{ .real = r(0, 3, -151) },
        .expect = .{ .bits = 0x0000_0001, .flags = test_ufc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "tiny before rounding, carries to normal",
        .input = .{ .real = r(0, (1 << 24) - 1, -150) },
        .expect = .{ .bits = 0x0080_0000, .flags = test_ufc | test_ixc },
    },
    .{
        .encoding = "FPRound",
        .name = "FZ flushes a denormal result, UFC only",
        .input = .{ .real = r(1, 1, -149), .fz = 1 },
        .expect = .{ .bits = 0x8000_0000, .flags = test_ufc },
    },
    .{
        .encoding = "FPRound",
        .name = "FZ leaves the smallest normal alone",
        .input = .{ .real = r(0, 1, -126), .fz = 1 },
        .expect = .{ .bits = 0x0080_0000 },
    },
    .{
        .encoding = "FPRound",
        .name = "far below the format, RN",
        .input = .{ .real = r(0, 1, -400) },
        .expect = .{ .bits = 0x0000_0000, .flags = test_ufc | test_ixc },
    },
};

test "single-precision FPRound matches the pseudocode" {
    try vector.expectAll(In, Out, round32, &single_vectors);
}

test "double precision rounds 1 + 2^-53 to 1.0 under RN and flags inexact" {
    var fpscr = test_Fpscr{};
    const bits = test_round.round(test_format.double, r(0, (1 << 53) + 1, -53), &fpscr, .nearest);
    try std.testing.expectEqual(@as(u64, 0x3FF0_0000_0000_0000), bits);
    try std.testing.expectEqual(@as(u1, 1), fpscr.ixc);
}

test "double precision keeps the smallest denormal exact" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(@as(u64, 1), test_round.round(test_format.double, r(0, 1, -1074), &fpscr, .nearest));
    try std.testing.expectEqual(test_Fpscr{}, fpscr);
}

test "scale splits the cut-off bits into the four error classes" {
    try std.testing.expectEqual(test_round.Err.none, test_round.scale(0b100, -2).err);
    try std.testing.expectEqual(test_round.Err.below_half, test_round.scale(0b101, -2).err);
    try std.testing.expectEqual(test_round.Err.half, test_round.scale(0b110, -2).err);
    try std.testing.expectEqual(test_round.Err.above_half, test_round.scale(0b111, -2).err);
    try std.testing.expectEqual(@as(u128, 1), test_round.scale(0b111, -2).int);
    try std.testing.expectEqual(test_round.Err.half, test_round.scale(@as(u128, 1) << 127, -128).err);
}
