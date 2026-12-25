//! FPToFixed from the Arm ARM (DDI0553) for a 32-bit result, the
//! arithmetic behind VCVT and VCVTR to S32/U32 (fbits 0) and, later, the
//! fixed-point forms.
//!
//! The operand is unpacked (FZ flushes a denormal and sets IDC). A NaN
//! raises IOC and converts to 0; an infinity raises IOC and saturates.
//! Otherwise value * 2^fbits is rounded to an integer as asked
//! and saturated to the target range. Saturation raises IOC; an in-range
//! result that was rounded raises IXC instead.
const std = @import("std");

const format = @import("format.zig");

const Format = format.Format;
const fpscr_mod = @import("fpscr.zig");
const round = @import("round.zig");
const unpack_mod = @import("unpack.zig");

const Fpscr = fpscr_mod.Fpscr;
const RMode = fpscr_mod.RMode;
const rounding_mod = @import("rounding.zig");

const Rounding = rounding_mod.Rounding;

pub fn toFixed(comptime fmt: Format, op: fmt.Bits(), fbits: u6, unsigned: bool, mode: RMode, fpscr: *Fpscr) u32 {
    return toFixedBy(fmt, op, fbits, unsigned, Rounding.of(mode), fpscr);
}

/// FPToFixed with the rounding named directly, for the forms whose
/// encoding fixes it (VCVTA/N/P/M) rather than reading FPSCR.
pub fn toFixedBy(
    comptime fmt: Format,
    op: fmt.Bits(),
    fbits: u6,
    unsigned: bool,
    rounding: Rounding,
    fpscr: *Fpscr,
) u32 {
    const u = unpack_mod.unpack(fmt, op, fpscr);
    switch (u.kind) {
        .snan, .qnan => {
            fpscr.ioc = 1;
            return 0;
        },
        .zero => return 0,
        .infinity => {
            fpscr.ioc = 1;
            return saturate(u.sign, unsigned);
        },
        .nonzero => {},
    }
    const shift = u.real.exp + @as(i32, fbits);
    const len: i32 = 128 - @as(i32, @clz(u.real.mant));
    if (len + shift > 64) {
        fpscr.ioc = 1;
        return saturate(u.sign, unsigned);
    }
    const cut = round.scale(u.real.mant, shift);
    const magnitude = cut.int + @intFromBool(rounding_mod.roundsUp(cut, u.sign, rounding));
    const m: i128 = @intCast(magnitude);
    const value: i128 = if (u.sign == 1) -m else m;
    const lo: i128 = if (unsigned) 0 else -(1 << 31);
    const hi: i128 = if (unsigned) (1 << 32) - 1 else (1 << 31) - 1;
    if (value < lo or value > hi) {
        fpscr.ioc = 1;
        return saturate(@intFromBool(value < lo), unsigned);
    }
    if (cut.err != .none) fpscr.ixc = 1;
    return @truncate(@as(u128, @bitCast(value)));
}

/// The nearest end of the target range: the top for a positive overflow,
/// the bottom (0 when unsigned) for a negative one.
pub fn saturate(negative: u1, unsigned: bool) u32 {
    if (unsigned) return if (negative == 1) 0 else 0xFFFF_FFFF;
    return if (negative == 1) 0x8000_0000 else 0x7FFF_FFFF;
}

const to_int = @This();

test "saturation picks the nearest end of each range" {
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), to_int.saturate(0, false));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), to_int.saturate(1, false));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), to_int.saturate(0, true));
    try std.testing.expectEqual(@as(u32, 0), to_int.saturate(1, true));
}

test "to_int handles NaN, infinities, signed zeros, and FZ/FZ16 denormal flushing" {
    // qNaN and sNaN -> 0 + IOC.
    var f: Fpscr = .{};
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, 0x7FC0_0000, 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);
    try std.testing.expectEqual(@as(u1, 0), f.ixc);

    f = .{};
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, 0x7F80_0001, 0, true, .zero, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);

    // +Inf and -Inf saturate with IOC.
    f = .{};
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), to_int.toFixed(format.single, format.single.infinity(0), 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);

    f = .{};
    try std.testing.expectEqual(@as(u32, 0x8000_0000), to_int.toFixed(format.single, format.single.infinity(1), 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);

    f = .{};
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, format.single.infinity(1), 0, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);

    // +0 and -0 return 0 with no flags.
    f = .{};
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, format.single.zero(0), 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, format.single.zero(1), 0, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ioc);
    try std.testing.expectEqual(@as(u1, 0), f.ixc);

    // FZ flushes single denormal to 0 with IDC and without IXC.
    f = .{ .fz = 1 };
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, 0x0000_0001, 0, false, .plus_inf, &f));
    try std.testing.expectEqual(@as(u1, 1), f.idc);
    try std.testing.expectEqual(@as(u1, 0), f.ixc);
}

test "to_int toFixed and toFixedBy apply all five rounding modes and set IXC only when rounded" {
    const pos_2_5: u32 = @bitCast(@as(f32, 2.5));
    const neg_2_5: u32 = @bitCast(@as(f32, -2.5));
    const exact_42: u32 = @bitCast(@as(f32, 42.0));

    // Exact conversion leaves IXC clear.
    var f: Fpscr = .{};
    try std.testing.expectEqual(@as(u32, 42), to_int.toFixed(format.single, exact_42, 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ixc);

    // 2.5: nearest(RN)=2, ties_away(RNA)=3, plus_inf=3, minus_inf=2, zero=2; all raise IXC.
    f = .{};
    try std.testing.expectEqual(@as(u32, 2), to_int.toFixed(format.single, pos_2_5, 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ixc);

    f = .{};
    try std.testing.expectEqual(@as(u32, 3), to_int.toFixedBy(format.single, pos_2_5, 0, false, .ties_away, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ixc);

    f = .{};
    try std.testing.expectEqual(@as(u32, 3), to_int.toFixed(format.single, pos_2_5, 0, false, .plus_inf, &f));
    try std.testing.expectEqual(@as(u32, 2), to_int.toFixed(format.single, pos_2_5, 0, false, .minus_inf, &f));
    try std.testing.expectEqual(@as(u32, 2), to_int.toFixed(format.single, pos_2_5, 0, false, .zero, &f));

    // -2.5: nearest=-2, ties_away=-3, plus_inf=-2, minus_inf=-3, zero=-2.
    f = .{};
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -2))), to_int.toFixed(format.single, neg_2_5, 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), to_int.toFixedBy(format.single, neg_2_5, 0, false, .ties_away, &f));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -2))), to_int.toFixed(format.single, neg_2_5, 0, false, .plus_inf, &f));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), to_int.toFixed(format.single, neg_2_5, 0, false, .minus_inf, &f));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -2))), to_int.toFixed(format.single, neg_2_5, 0, false, .zero, &f));
}

test "to_int saturates signed and unsigned overflows with IOC and distinguishes negative zero-rounded from overflow" {
    // -0.5 toward zero to unsigned rounds to 0 (in range -> IXC, no IOC).
    var f: Fpscr = .{};
    const neg_half: u32 = @bitCast(@as(f32, -0.5));
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, neg_half, 0, true, .zero, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ioc);
    try std.testing.expectEqual(@as(u1, 1), f.ixc);

    // -0.6 nearest to unsigned rounds to -1 (out of range -> IOC, no IXC).
    f = .{};
    const neg_06: u32 = @bitCast(@as(f32, -0.6));
    try std.testing.expectEqual(@as(u32, 0), to_int.toFixed(format.single, neg_06, 0, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);
    try std.testing.expectEqual(@as(u1, 0), f.ixc);

    // Signed boundary: -2^31 is exact; +2^31 overflows to 0x7FFF_FFFF with IOC.
    f = .{};
    const neg_2p31: u32 = @bitCast(@as(f32, -2147483648.0));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), to_int.toFixed(format.single, neg_2p31, 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ioc);

    f = .{};
    const pos_2p31: u32 = @bitCast(@as(f32, 2147483648.0));
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), to_int.toFixed(format.single, pos_2p31, 0, false, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);

    // Huge exponent (len + shift > 64) triggers fast-path saturation with IOC.
    f = .{};
    const huge: u64 = @bitCast(@as(f64, 1.0e30));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), to_int.toFixed(format.double, huge, 0, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);
    try std.testing.expectEqual(@as(u1, 0), f.ixc);
}

test "to_int scales fixed-point fbits across half, single, and double precision formats" {
    // Half precision 1.5 (0x3E00) with fbits=4 -> 24 exact.
    var f: Fpscr = .{};
    try std.testing.expectEqual(@as(u32, 24), to_int.toFixed(format.half, 0x3E00, 4, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ixc);
    try std.testing.expectEqual(@as(u1, 0), f.ioc);

    // Single precision -0.25 with fbits=8 -> -64 exact.
    f = .{};
    const neg_quarter: u32 = @bitCast(@as(f32, -0.25));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -64))), to_int.toFixed(format.single, neg_quarter, 8, false, .zero, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ixc);

    // Double precision 4294967295.0 (max u32) exact unsigned; 4294967296.0 saturates.
    f = .{};
    const max_u32_d: u64 = @bitCast(@as(f64, 4294967295.0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), to_int.toFixed(format.double, max_u32_d, 0, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 0), f.ioc);
    try std.testing.expectEqual(@as(u1, 0), f.ixc);

    f = .{};
    const over_u32_d: u64 = @bitCast(@as(f64, 4294967296.0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), to_int.toFixed(format.double, over_u32_d, 0, true, .nearest, &f));
    try std.testing.expectEqual(@as(u1, 1), f.ioc);
}
