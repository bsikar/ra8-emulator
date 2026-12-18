//! Conformance vectors for VNEG and VABS, worked from FPNeg and FPAbs in the
//! Arm ARM (DDI0553). Inputs cover zeros of both signs, a normal, a denormal,
//! infinities, the default NaN and a signalling NaN, whose payload must come
//! through untouched because neither operation processes NaNs.
const std = @import("std");

const vector = @import("../../conformance/vector.zig");

const chip_root = @import("../../../../root.zig");

const V32 = vector.Vector(u32, u32);
const V64 = vector.Vector(u64, u64);

pub const neg32 = [_]V32{
    .{ .encoding = "VNEG (floating-point)", .name = "+0", .input = 0x0000_0000, .expect = 0x8000_0000 },
    .{ .encoding = "VNEG (floating-point)", .name = "-0", .input = 0x8000_0000, .expect = 0x0000_0000 },
    .{ .encoding = "VNEG (floating-point)", .name = "1.0", .input = 0x3F80_0000, .expect = 0xBF80_0000 },
    .{ .encoding = "VNEG (floating-point)", .name = "denormal", .input = 0x0000_0001, .expect = 0x8000_0001 },
    .{ .encoding = "VNEG (floating-point)", .name = "-inf", .input = 0xFF80_0000, .expect = 0x7F80_0000 },
    .{ .encoding = "VNEG (floating-point)", .name = "default NaN", .input = 0x7FC0_0000, .expect = 0xFFC0_0000 },
    .{ .encoding = "VNEG (floating-point)", .name = "sNaN payload kept", .input = 0x7F80_0001, .expect = 0xFF80_0001 },
};

pub const abs32 = [_]V32{
    .{ .encoding = "VABS (floating-point)", .name = "-0", .input = 0x8000_0000, .expect = 0x0000_0000 },
    .{ .encoding = "VABS (floating-point)", .name = "+0", .input = 0x0000_0000, .expect = 0x0000_0000 },
    .{ .encoding = "VABS (floating-point)", .name = "-1.0", .input = 0xBF80_0000, .expect = 0x3F80_0000 },
    .{ .encoding = "VABS (floating-point)", .name = "-inf", .input = 0xFF80_0000, .expect = 0x7F80_0000 },
    .{ .encoding = "VABS (floating-point)", .name = "negative sNaN", .input = 0xFF80_0001, .expect = 0x7F80_0001 },
};

pub const neg64 = [_]V64{
    .{ .encoding = "VNEG (floating-point)", .name = "+0", .input = 0, .expect = 0x8000_0000_0000_0000 },
    .{
        .encoding = "VNEG (floating-point)",
        .name = "1.0",
        .input = 0x3FF0_0000_0000_0000,
        .expect = 0xBFF0_0000_0000_0000,
    },
    .{ .encoding = "VNEG (floating-point)", .name = "denormal", .input = 0x1, .expect = 0x8000_0000_0000_0001 },
    .{
        .encoding = "VNEG (floating-point)",
        .name = "default NaN",
        .input = 0x7FF8_0000_0000_0000,
        .expect = 0xFFF8_0000_0000_0000,
    },
    .{
        .encoding = "VNEG (floating-point)",
        .name = "sNaN payload kept",
        .input = 0x7FF0_0000_0000_0001,
        .expect = 0xFFF0_0000_0000_0001,
    },
};

pub const abs64 = [_]V64{
    .{ .encoding = "VABS (floating-point)", .name = "-0", .input = 0x8000_0000_0000_0000, .expect = 0 },
    .{
        .encoding = "VABS (floating-point)",
        .name = "-1.0",
        .input = 0xBFF0_0000_0000_0000,
        .expect = 0x3FF0_0000_0000_0000,
    },
    .{
        .encoding = "VABS (floating-point)",
        .name = "-inf",
        .input = 0xFFF0_0000_0000_0000,
        .expect = 0x7FF0_0000_0000_0000,
    },
    .{
        .encoding = "VABS (floating-point)",
        .name = "negative sNaN",
        .input = 0xFFF0_0000_0000_0001,
        .expect = 0x7FF0_0000_0000_0001,
    },
};

pub const claimed = [_][]const u8{
    "VNEG (floating-point)",
    "VABS (floating-point)",
};

pub const covered = vector.encodingsOf(u32, u32, &neg32) ++
    vector.encodingsOf(u32, u32, &abs32) ++
    vector.encodingsOf(u64, u64, &neg64) ++
    vector.encodingsOf(u64, u64, &abs64);

const test_vector = chip_root.core.cpu.conformance.vector;

const sign = chip_root.core.cpu.fpu.sign;

const vectors = @This();

test "VNEG.F32 matches FPNeg" {
    try test_vector.expectAll(u32, u32, sign.neg32, &vectors.neg32);
}

test "VABS.F32 matches FPAbs" {
    try test_vector.expectAll(u32, u32, sign.abs32, &vectors.abs32);
}

test "VNEG.F64 matches FPNeg" {
    try test_vector.expectAll(u64, u64, sign.neg64, &vectors.neg64);
}

test "VABS.F64 matches FPAbs" {
    try test_vector.expectAll(u64, u64, sign.abs64, &vectors.abs64);
}

test "every vector is counted in covered" {
    const total = vectors.neg32.len + vectors.abs32.len + vectors.neg64.len + vectors.abs64.len;
    try std.testing.expectEqual(total, vectors.covered.len);
}
