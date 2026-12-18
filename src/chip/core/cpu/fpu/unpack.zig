//! FPUnpack from the Arm ARM (DDI0553): classify an encoded value and, when
//! it is a nonzero number, give its exact real value. With FPSCR.FZ set, a
//! denormal input reads as a zero of the same sign and sets IDC, the input
//! denormal flag. A half denormal flushed by FZ16 raises no IDC, as FPUnpack
//! has it for N == 16. NaNs are told apart by the top fraction bit: set is quiet.
const std = @import("std");

const format = @import("format.zig");

const chip_root = @import("../../../root.zig");

const Format = format.Format;
const Real = format.Real;
const Fpscr = @import("fpscr.zig").Fpscr;

/// FPType in the pseudocode.
pub const Kind = enum { zero, nonzero, infinity, qnan, snan };

pub const Unpacked = struct {
    kind: Kind,
    sign: u1,
    /// The exact value; meaningful only when `kind` is `.nonzero`.
    real: Real = .{ .sign = 0, .mant = 0, .exp = 0 },
};

pub fn unpack(comptime fmt: Format, bits: fmt.Bits(), fpscr: *Fpscr) Unpacked {
    const F = fmt.frac_bits;
    const sign: u1 = @intCast(bits >> @intCast(fmt.width() - 1));
    const exp_field = (bits >> F) & fmt.expMask();
    const frac = bits & fmt.fracMask();
    if (exp_field == 0) {
        if (frac == 0) return .{ .kind = .zero, .sign = sign };
        if (fpscr.flushes(comptime fmt.width())) {
            if (comptime fmt.width() != 16) fpscr.idc = 1;
            return .{ .kind = .zero, .sign = sign };
        }
        return nonzero(sign, frac, fmt.minExp() - F);
    }
    if (exp_field == fmt.expMask()) {
        if (frac == 0) return .{ .kind = .infinity, .sign = sign };
        const quiet = (frac >> (F - 1)) & 1 == 1;
        return .{ .kind = if (quiet) .qnan else .snan, .sign = sign };
    }
    const exp: i32 = @as(i32, @intCast(exp_field)) - fmt.bias() - F;
    return nonzero(sign, frac | (@as(fmt.Bits(), 1) << F), exp);
}

fn nonzero(sign: u1, mant: anytype, exp: i32) Unpacked {
    return .{ .kind = .nonzero, .sign = sign, .real = .{ .sign = sign, .mant = mant, .exp = exp } };
}

const test_format = chip_root.core.cpu.fpu.format;

const test_unpack = @This();

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

fn kindOf(bits: u32) test_unpack.Kind {
    var fpscr = test_Fpscr{};
    return test_unpack.unpack(test_format.single, bits, &fpscr).kind;
}

test "zeros, infinities and the two kinds of NaN are told apart" {
    try std.testing.expectEqual(test_unpack.Kind.zero, kindOf(0x0000_0000));
    try std.testing.expectEqual(test_unpack.Kind.zero, kindOf(0x8000_0000));
    try std.testing.expectEqual(test_unpack.Kind.infinity, kindOf(0xFF80_0000));
    try std.testing.expectEqual(test_unpack.Kind.qnan, kindOf(0x7FC0_0000));
    try std.testing.expectEqual(test_unpack.Kind.snan, kindOf(0x7F80_0001));
    try std.testing.expectEqual(test_unpack.Kind.nonzero, kindOf(0x3F80_0000));
}

test "1.0 is 2^23 * 2^-23 with the implicit bit restored" {
    var fpscr = test_Fpscr{};
    const u = test_unpack.unpack(test_format.single, 0x3F80_0000, &fpscr);
    try std.testing.expectEqual(@as(u128, 1 << 23), u.real.mant);
    try std.testing.expectEqual(@as(i32, -23), u.real.exp);
}

test "the smallest denormal is 1 * 2^-149, and FPSCR is left alone" {
    var fpscr = test_Fpscr{};
    const u = test_unpack.unpack(test_format.single, 0x8000_0001, &fpscr);
    try std.testing.expectEqual(test_unpack.Kind.nonzero, u.kind);
    try std.testing.expectEqual(@as(u1, 1), u.real.sign);
    try std.testing.expectEqual(@as(u128, 1), u.real.mant);
    try std.testing.expectEqual(@as(i32, -149), u.real.exp);
    try std.testing.expectEqual(test_Fpscr{}, fpscr);
}

test "with FZ set a denormal input is a signed zero and sets IDC" {
    var fpscr = test_Fpscr{ .fz = 1 };
    const u = test_unpack.unpack(test_format.single, 0x8000_0001, &fpscr);
    try std.testing.expectEqual(test_unpack.Kind.zero, u.kind);
    try std.testing.expectEqual(@as(u1, 1), u.sign);
    try std.testing.expectEqual(@as(u1, 1), fpscr.idc);
}

test "FZ does not touch a true zero, so IDC stays clear" {
    var fpscr = test_Fpscr{ .fz = 1 };
    _ = test_unpack.unpack(test_format.single, 0x0000_0000, &fpscr);
    try std.testing.expectEqual(@as(u1, 0), fpscr.idc);
}

test "double precision unpacks 1.0 as 2^52 * 2^-52" {
    var fpscr = test_Fpscr{};
    const u = test_unpack.unpack(test_format.double, 0x3FF0_0000_0000_0000, &fpscr);
    try std.testing.expectEqual(@as(u128, 1 << 52), u.real.mant);
    try std.testing.expectEqual(@as(i32, -52), u.real.exp);
}
