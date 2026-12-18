//! FPDiv from the Arm ARM (DDI0553), the arithmetic behind VDIV.
//!
//! NaN operands are handled first. Then 0/0 and inf/inf are invalid
//! (default NaN, IOC); a finite value over zero is an infinity with DZC,
//! while infinity over anything finite is an infinity with no flag; zero
//! over anything, or anything over infinity, is a zero. The sign of every
//! infinity and zero is the XOR of the operand signs. Everything else is the
//! quotient, rounded once by FPRound.
const std = @import("std");

const format = @import("../format.zig");

const chip_root = @import("../../../../root.zig");

const Format = format.Format;
const Real = format.Real;
const Fpscr = @import("../fpscr.zig").Fpscr;
const nan = @import("../nan.zig");
const round = @import("../round.zig");
const unpack_mod = @import("../unpack.zig");
pub const vectors = @import("vectors.zig");

/// The dividend is shifted until its top bit is this bit, so the quotient
/// of two mantissas of at most 53 bits keeps at least 73 bits.
pub const dividend_top: u7 = 126;

pub fn div(comptime fmt: Format, op1: fmt.Bits(), op2: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const a = unpack_mod.unpack(fmt, op1, fpscr);
    const b = unpack_mod.unpack(fmt, op2, fpscr);
    if (nan.processNaNs(fmt, a.kind, b.kind, op1, op2, fpscr)) |result| return result;
    const inf1 = a.kind == .infinity;
    const inf2 = b.kind == .infinity;
    const zero1 = a.kind == .zero;
    const zero2 = b.kind == .zero;
    if ((inf1 and inf2) or (zero1 and zero2)) {
        fpscr.ioc = 1;
        return nan.defaultNaN(fmt);
    }
    const sign = a.sign ^ b.sign;
    if (inf1 or zero2) {
        if (!inf1) fpscr.dzc = 1;
        return fmt.infinity(sign);
    }
    if (zero1 or inf2) return fmt.zero(sign);
    return round.round(fmt, quotient(a.real, b.real), fpscr, fpscr.rmode);
}

/// x / y for nonzero mantissas: a long-enough integer quotient whose lowest
/// bit is set when the division left a remainder, so rounding sees it.
pub fn quotient(x: Real, y: Real) Real {
    const len: u8 = 128 - @as(u8, @clz(x.mant));
    const shift: u7 = @intCast(@as(u8, dividend_top) + 1 - len);
    const num = x.mant << shift;
    const q = num / y.mant;
    const r = num % y.mant;
    return .{
        .sign = x.sign ^ y.sign,
        .mant = q | @intFromBool(r != 0),
        .exp = x.exp - y.exp - @as(i32, shift),
    };
}

const test_div = @This();

const test_format = chip_root.core.cpu.fpu.format;

const test_Real = test_format.Real;

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

test "an exact quotient has no sticky bit" {
    const q = test_div.quotient(.{ .sign = 0, .mant = 6, .exp = 0 }, .{ .sign = 1, .mant = 3, .exp = 0 });
    try std.testing.expectEqual(@as(u1, 1), q.sign);
    // 6 has 3 bits, so it shifts by 127 - 3 = 124 and 6 / 3 leaves 2 << 124.
    try std.testing.expectEqual(@as(u128, 1) << 125, q.mant);
    try std.testing.expectEqual(@as(i32, -124), q.exp);
}

test "a remainder sets the lowest quotient bit" {
    const q = test_div.quotient(.{ .sign = 0, .mant = 1, .exp = 0 }, .{ .sign = 0, .mant = 3, .exp = 0 });
    try std.testing.expectEqual(@as(u128, 1), q.mant & 1);
    try std.testing.expect(q.mant >> 120 != 0);
}

test "a full-width dividend over a one-bit divisor still fits" {
    const q = test_div.quotient(.{ .sign = 0, .mant = (1 << 53) - 1, .exp = 0 }, .{ .sign = 0, .mant = 1, .exp = 0 });
    try std.testing.expectEqual(@as(u8, 127), 128 - @as(u8, @clz(q.mant)));
}

test "infinity over zero is infinity without DZC" {
    var fpscr = test_Fpscr{};
    try std.testing.expectEqual(
        @as(u32, 0xFF80_0000),
        test_div.div(test_format.single, 0x7F80_0000, 0x8000_0000, &fpscr),
    );
    try std.testing.expectEqual(test_Fpscr{}, fpscr);
}

test {
    _ = vectors;
}
