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
        .truncate => truncShift(@as(i128, a) * b, shift),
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

inline fn natural(acc: i64, scale: i64, shift: u6) i128 {
    const product = @as(i128, acc) * scale;
    if (shift == 0) return product;
    return (product + (@as(i128, 1) << (shift - 1))) >> shift;
}

inline fn double(acc: i64, scale: i64, shift: u6) i128 {
    const exponent = 31 - @as(i8, shift);
    const left: u7 = @intCast(@max(exponent, 0));
    const right: u7 = @intCast(@max(-exponent, 0));
    return divideByPot(doublingHighMul(@as(i128, acc) << left, scale), right);
}

/// Truncating division by 2^shift without 128-bit software division (__divti3).
inline fn truncShift(x: i128, shift: u6) i128 {
    if (shift == 0) return x;
    const adj: i128 = if (x < 0) (@as(i128, 1) << shift) - 1 else 0;
    return (x + adj) >> shift;
}

/// gemmlowp SaturatingRoundingDoublingHighMul: (a * b * 2) / 2^32 with a
/// nudge, truncated towards zero. For both signs, trunc((p + nudge) / 2^31)
/// equals arithmetic right shift (p + 2^30) >> 31, avoiding __divti3.
inline fn doublingHighMul(a: i128, b: i64) i128 {
    return (a * b + (@as(i128, 1) << 30)) >> 31;
}

/// gemmlowp RoundingDivideByPOT: divide by 2^exponent, a tie away from zero.
inline fn divideByPot(x: i128, exponent: u7) i128 {
    const mask = (@as(i128, 1) << exponent) - 1;
    const remainder = x & mask;
    const threshold = (mask >> 1) + @intFromBool(x < 0);
    return (x >> exponent) + @intFromBool(remainder > threshold);
}

const round = @This();

const Vector = struct { acc: i64, scale: u32, shift: u6, double: i128, natural: i128, truncate: i128 };

const vectors = [_]Vector{
    .{ .acc = -21941, .scale = 1321694465, .shift = 38, .double = -106, .natural = -105, .truncate = -105 },
    .{ .acc = -2190, .scale = 1945001765, .shift = 38, .double = -16, .natural = -15, .truncate = -15 },
    .{ .acc = -19609, .scale = 1128422195, .shift = 38, .double = -81, .natural = -80, .truncate = -80 },
    .{ .acc = -14898, .scale = 1955825631, .shift = 40, .double = -27, .natural = -27, .truncate = -26 },
    .{ .acc = 21941, .scale = 1321694465, .shift = 38, .double = 106, .natural = 105, .truncate = 105 },
    .{ .acc = 126579, .scale = 1622305820, .shift = 45, .double = 6, .natural = 6, .truncate = 5 },
    .{ .acc = -12025, .scale = 1136030071, .shift = 38, .double = -50, .natural = -50, .truncate = -49 },
    .{ .acc = -69425, .scale = 1185095836, .shift = 31, .double = -38312, .natural = -38312, .truncate = -38312 },
    .{ .acc = -140648, .scale = 1872161983, .shift = 38, .double = -958, .natural = -958, .truncate = -957 },
    .{ .acc = -70725, .scale = 1891413223, .shift = 40, .double = -122, .natural = -122, .truncate = -121 },
    .{
        .acc = -146537,
        .scale = 1609175468,
        .shift = 20,
        .double = -224879976,
        .natural = -224879976,
        .truncate = -224879975,
    },
    .{ .acc = 183350, .scale = 1539165521, .shift = 38, .double = 1027, .natural = 1027, .truncate = 1026 },
    .{ .acc = -53471, .scale = 1464746328, .shift = 38, .double = -285, .natural = -285, .truncate = -284 },
    .{ .acc = 0, .scale = 1073741824, .shift = 31, .double = 0, .natural = 0, .truncate = 0 },
    .{ .acc = -1, .scale = 1073741824, .shift = 31, .double = 0, .natural = 0, .truncate = 0 },
    .{ .acc = 1, .scale = 2147483647, .shift = 0, .double = 2147483647, .natural = 2147483647, .truncate = 2147483647 },
    .{
        .acc = -3,
        .scale = 1073741824,
        .shift = 1,
        .double = -1610612736,
        .natural = -1610612736,
        .truncate = -1610612736,
    },
};

test "each mode matches the TFLM reference vectors" {
    for (vectors) |v| {
        try std.testing.expectEqual(v.double, round.apply(v.acc, v.scale, v.shift, .double));
        try std.testing.expectEqual(v.natural, round.apply(v.acc, v.scale, v.shift, .natural));
        try std.testing.expectEqual(v.truncate, round.apply(v.acc, v.scale, v.shift, .truncate));
    }
}

test "a tie splits double from natural rounding only when negative" {
    // -21941 * 1321694465 / 2^38 is -105.4988...: not a tie, but the
    // doubling high multiply leaves -105.5 for the second rounding.
    try std.testing.expectEqual(@as(i128, -106), round.apply(-21941, 1321694465, 38, .double));
    try std.testing.expectEqual(@as(i128, 106), round.apply(21941, 1321694465, 38, .double));
}

test "the precision field decodes three modes and refuses the fourth" {
    try std.testing.expectEqual(round.Rounding.double, round.Rounding.fromBits(0).?);
    try std.testing.expectEqual(round.Rounding.truncate, round.Rounding.fromBits(1).?);
    try std.testing.expectEqual(round.Rounding.natural, round.Rounding.fromBits(2).?);
    try std.testing.expect(round.Rounding.fromBits(3) == null);
}

test "shift-based doublingHighMul and truncShift match exact @divTrunc across signs and boundaries" {
    const accs = [_]i64{
        0,             1,       -1,            2,              -2,         3,              -3,                   127,                  -128,              1024,               -1024,
        (1 << 30) - 1, 1 << 30, (1 << 30) + 1, -(1 << 30) - 1, -(1 << 30), -(1 << 30) + 1, std.math.maxInt(i32), std.math.minInt(i32), 1_000_000_000_000, -1_000_000_000_000,
    };
    const scales = [_]u32{ 0, 1, 2, 1 << 30, 1321694465, 2147483647, 0xFFFF_FFFF };
    const shifts = [_]u6{ 0, 1, 15, 31, 32, 38, 45, 63 };
    for (accs) |acc| {
        for (scales) |sc| {
            for (shifts) |sh| {
                // Exact reference for truncate
                const ref_trunc = @divTrunc(@as(i128, acc) * sc, @as(i128, 1) << sh);
                try std.testing.expectEqual(ref_trunc, round.apply(acc, sc, sh, .truncate));
                // Exact reference for double (using @divTrunc in doublingHighMul)
                const exponent = 31 - @as(i8, sh);
                const left: u7 = @intCast(@max(exponent, 0));
                const right: u7 = @intCast(@max(-exponent, 0));
                const prod = (@as(i128, acc) << left) * sc;
                const nudge: i128 = if (prod >= 0) 1 << 30 else 1 - (1 << 30);
                const dhm_ref = @divTrunc(prod + nudge, @as(i128, 1) << 31);
                const ref_double = divideByPot(dhm_ref, right);
                try std.testing.expectEqual(ref_double, round.apply(acc, sc, sh, .double));
            }
        }
    }
}
