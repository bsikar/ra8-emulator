//! MVE VMAXV, VMINV, VMAXAV and VMINAV from the Arm ARM (DDI0553)
//! pseudocode (RA8EMU-25): the max or min of Rda and every active element
//! of Qm. Rda's low esize bits are the starting value, signed for the S
//! forms and unsigned for U and the A forms. Elements are signed except for
//! U, and the A forms take each element's absolute value first. The result
//! is written back extended to 32 bits, matching QEMU's DO_VMAXMINV.
const std = @import("std");

const int = @import("../../int/int.zig");
const predicate = @import("../../predicate.zig");
const qreg = @import("../../qreg.zig");
pub const vectors = @import("vectors.zig");

const Size = qreg.Size;

pub const Kind = enum { max, min };

/// Which of the four instructions, and for VMAXV/VMINV, which signedness.
pub const Form = struct { kind: Kind, unsigned: bool = false, abs: bool = false };

/// The new Rda: `acc` folded with every element of `a` that `mask` keeps.
pub fn maxminv(acc: u32, a: u128, size: Size, mask: u16, form: Form) u32 {
    const w: u6 = @intCast(qreg.bits(size));
    const low: u32 = @truncate(@as(u64, acc) & ((@as(u64, 1) << w) - 1));
    var ra: i64 = int.extend(low, size, form.unsigned or form.abs);
    for (0..qreg.lanes(size)) |k| {
        const e: u8 = @intCast(k);
        if (!predicate.active(mask, size, e)) continue;
        var v = int.extend(qreg.elem(a, size, e), size, form.unsigned);
        if (form.abs and v < 0) v = -v;
        ra = switch (form.kind) {
            .max => @max(ra, v),
            .min => @min(ra, v),
        };
    }
    return @truncate(@as(u64, @bitCast(ra)));
}

const rm = @This();

const test_a: u128 = 0x80000000_7FFFFFFF_00FF7F80_FFFF0001;

test "a starting value below every element survives a max of nothing" {
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF0), rm.maxminv(0xF0, test_a, .byte, 0, .{ .kind = .max }));
}

test "unsigned max ignores Rda bits above the element width" {
    try std.testing.expectEqual(
        @as(u32, 0xFFFF),
        rm.maxminv(0x1234_0000, test_a, .half, 0xFFFF, .{ .kind = .max, .unsigned = true }),
    );
}

test "the absolute value of the most negative word is 2^31, unsigned" {
    try std.testing.expectEqual(
        @as(u32, 0x8000_0000),
        rm.maxminv(0, test_a, .word, 0xF000, .{ .kind = .max, .abs = true }),
    );
}

test "signed min of halves sign-extends the result" {
    try std.testing.expectEqual(@as(u32, 0xFFFF_8000), rm.maxminv(0, test_a, .half, 0xFFFF, .{ .kind = .min }));
}

test {
    _ = vectors;
}
