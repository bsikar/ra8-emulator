//! FPNeg and FPAbs from the Arm ARM (DDI0553): the sign bit flipped or
//! cleared, everything else untouched. Neither processes NaNs nor raises a
//! floating-point exception, so a signalling NaN keeps its payload and FPSCR
//! is not read or written. VNEG and VABS in every precision are these.

const std = @import("std");

pub const vectors = @import("vectors.zig");

pub fn neg32(op: u32) u32 {
    return op ^ sign.single;
}

pub fn abs32(op: u32) u32 {
    return op & ~sign.single;
}

pub fn neg64(op: u64) u64 {
    return op ^ sign.double;
}

pub fn abs64(op: u64) u64 {
    return op & ~sign.double;
}

pub const sign = struct {
    pub const single: u32 = 0x8000_0000;
    pub const double: u64 = 0x8000_0000_0000_0000;
};

const test_sign = @This();

test "negating twice gives the operand back, bit for bit" {
    const ops = [_]u32{ 0, 0x8000_0000, 0x7FC0_0001, 0x7F80_0001, 0x1234_5678 };
    for (ops) |op| {
        try std.testing.expectEqual(op, test_sign.neg32(test_sign.neg32(op)));
    }
}

test "abs only ever clears the sign bit" {
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), test_sign.abs32(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u64, 0x7FFF_FFFF_FFFF_FFFF), test_sign.abs64(0xFFFF_FFFF_FFFF_FFFF));
}

test "the double-precision sign is bit 63" {
    try std.testing.expectEqual(@as(u64, 1 << 63), test_sign.neg64(0));
}

test {
    _ = vectors;
}
