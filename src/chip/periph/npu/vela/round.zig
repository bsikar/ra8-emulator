//! OFM output scaling: an accumulator times a 32-bit scale, shifted right,
//! under one of the three rounding modes NPU_SET_OFM_PRECISION b[15:14]
//! selects (U55 TRM 102420_0200_02, p84: 0 double rounding, 1 truncate
//! towards zero, 2 natural rounding).
const std = @import("std");

pub const Rounding = enum(u2) {
    double = 0,
    truncate = 1,
    natural = 2,

    /// Decode NPU_SET_OFM_PRECISION b[15:14]; 3 is reserved.
    pub fn fromBits(bits: u2) ?Rounding {
        return std.enums.fromInt(Rounding, bits);
    }
};

/// Scale one accumulator by an unsigned 32-bit multiplier.
pub fn apply(acc: i64, scale: u32, shift: u6, mode: Rounding) i128 {
    return applySigned(acc, @as(i64, scale), shift, mode);
}

/// Scale `a` by a signed multiplier `b` and right-shift by `shift`.
pub fn applySigned(a: i64, b: i64, shift: u6, mode: Rounding) i128 {
    return switch (mode) {
        .double => double(a, b, shift),
        .natural => natural(a, b, shift),
        .truncate => @divTrunc(@as(i128, a) * b, @as(i128, 1) << shift),
    };
}

/// Arithmetic right shift for NPU_OP_ELEMENTWISE SHR under `mode`.
pub fn shiftRight(a: i32, shift: i32, mode: Rounding) i64 {
    if (shift <= 0) return a;
    if (shift >= 63) return if (a < 0) -1 else 0;
    const sh: u6 = @intCast(shift);
    return switch (mode) {
        .natural => (@as(i64, a) + (@as(i64, 1) << (sh - 1))) >> sh,
        .double => @intCast(divideByPot(a, sh)),
        .truncate => @as(i64, a) >> sh,
    };
}

fn natural(acc: i64, scale: i64, shift: u6) i128 {
    const product = @as(i128, acc) * scale;
    if (shift == 0) return product;
    return (product + (@as(i128, 1) << (shift - 1))) >> shift;
}

fn double(acc: i64, scale: i64, shift: u6) i128 {
    const exponent = 31 - @as(i8, shift);
    const left: u7 = @intCast(@max(exponent, 0));
    const right: u7 = @intCast(@max(-exponent, 0));
    return divideByPot(doublingHighMul(@as(i128, acc) << left, scale), right);
}

/// gemmlowp SaturatingRoundingDoublingHighMul: (a * b * 2) / 2^32 with a
/// nudge, truncated towards zero.
fn doublingHighMul(a: i128, b: i64) i128 {
    const product = a * b;
    const nudge: i128 = if (product >= 0) 1 << 30 else 1 - (1 << 30);
    return @divTrunc(product + nudge, @as(i128, 1) << 31);
}

/// gemmlowp RoundingDivideByPOT: divide by 2^exponent, a tie away from zero.
fn divideByPot(x: i128, exponent: u7) i128 {
    const mask = (@as(i128, 1) << exponent) - 1;
    const remainder = x & mask;
    const threshold = (mask >> 1) + @intFromBool(x < 0);
    return (x >> exponent) + @intFromBool(remainder > threshold);
}
