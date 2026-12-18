//! Conformance vectors for VADD and VSUB, worked from FPAdd and FPSub in the
//! Arm ARM (DDI0553): exact sums, ties under every rounding mode, signed
//! zeros, infinities, NaN propagation and priority, default NaN, overflow,
//! exact denormal results, FZ on input, and operands far enough apart that
//! the smaller one only decides the rounding.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../root.zig");

const f = defs.f;

const case = defs.case;
const vector = defs.vector;
pub const V32 = defs.V32;
pub const V64 = defs.V64;

const add32_01 = @import("add32_01.zig");

pub const add32 = add32_01.values;

const sub32_01 = @import("sub32_01.zig");

pub const sub32 = sub32_01.values;

pub const add64 = [_]V64{
    .{
        .encoding = "VADD (floating-point)",
        .name = "1+1",
        .input = .{ .a = 0x3FF0_0000_0000_0000, .b = 0x3FF0_0000_0000_0000 },
        .expect = .{ .bits = 0x4000_0000_0000_0000 },
    },
    .{
        .encoding = "VADD (floating-point)",
        .name = "half ulp ties to even",
        .input = .{ .a = 0x3FF0_0000_0000_0000, .b = 0x3CA0_0000_0000_0000 },
        .expect = .{ .bits = 0x3FF0_0000_0000_0000, .flags = f.ixc },
    },
    .{
        .encoding = "VADD (floating-point)",
        .name = "sNaN is quietened",
        .input = .{ .a = 0x7FF0_0000_0000_0001, .b = 0 },
        .expect = .{ .bits = 0x7FF8_0000_0000_0001, .flags = f.ioc },
    },
};

pub const sub64 = [_]V64{
    .{
        .encoding = "VSUB (floating-point)",
        .name = "1-1, RM",
        .input = .{ .a = 0x3FF0_0000_0000_0000, .b = 0x3FF0_0000_0000_0000, .mode = .minus_inf },
        .expect = .{ .bits = 0x8000_0000_0000_0000 },
    },
    .{
        .encoding = "VSUB (floating-point)",
        .name = "inf - inf",
        .input = .{ .a = 0x7FF0_0000_0000_0000, .b = 0x7FF0_0000_0000_0000 },
        .expect = .{ .bits = 0x7FF8_0000_0000_0000, .flags = f.ioc },
    },
    .{
        .encoding = "VSUB (floating-point)",
        .name = "2 - 0.5",
        .input = .{ .a = 0x4000_0000_0000_0000, .b = 0x3FE0_0000_0000_0000 },
        .expect = .{ .bits = 0x3FF8_0000_0000_0000 },
    },
};

pub const claimed = [_][]const u8{
    "VADD (floating-point)",
    "VSUB (floating-point)",
};

pub const covered = vector.encodingsOf(case.Binary(u32), case.Result(u32), &add32) ++
    vector.encodingsOf(case.Binary(u32), case.Result(u32), &sub32) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &add64) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &sub64);

const test_vector = chip_root.core.cpu.conformance.vector;

const format = chip_root.core.cpu.fpu.format;

const add = chip_root.core.cpu.fpu.add;

const test_case = chip_root.core.cpu.fpu.case;

const vectors = @This();

const In32 = test_case.Binary(u32);

const Out32 = test_case.Result(u32);

const In64 = test_case.Binary(u64);

const Out64 = test_case.Result(u64);

fn test_add32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = add.add(format.single, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_sub32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = add.sub(format.single, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_add64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = add.add(format.double, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_sub64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = add.sub(format.double, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

test "VADD.F32 matches FPAdd" {
    try test_vector.expectAll(In32, Out32, test_add32, &vectors.add32);
}

test "VSUB.F32 matches FPSub" {
    try test_vector.expectAll(In32, Out32, test_sub32, &vectors.sub32);
}

test "VADD.F64 matches FPAdd" {
    try test_vector.expectAll(In64, Out64, test_add64, &vectors.add64);
}

test "VSUB.F64 matches FPSub" {
    try test_vector.expectAll(In64, Out64, test_sub64, &vectors.sub64);
}

test "every vector is counted in covered" {
    const total = vectors.add32.len + vectors.sub32.len + vectors.add64.len + vectors.sub64.len;
    try std.testing.expectEqual(total, vectors.covered.len);
}
