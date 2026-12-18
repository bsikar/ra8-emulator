//! Conformance vectors for VMUL and VNMUL, worked from FPMul and FPNeg in the
//! Arm ARM (DDI0553): exact products, signed zeros, infinity times zero,
//! NaN propagation, overflow under RN and RZ, exact and inexact denormal
//! results, FZ on input and output, and VNMUL rounding before it negates.
const std = @import("std");

const case = @import("../case.zig");
const vector = @import("../../conformance/vector.zig");

const chip_root = @import("../../../../root.zig");

const f = case.flag;

pub const V32 = vector.Vector(case.Binary(u32), case.Result(u32));
pub const V64 = vector.Vector(case.Binary(u64), case.Result(u64));

pub const mul32 = [_]V32{
    .{
        .encoding = "VMUL (floating-point)",
        .name = "2*3",
        .input = .{ .a = 0x4000_0000, .b = 0x4040_0000 },
        .expect = .{ .bits = 0x40C0_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "-1.5*2",
        .input = .{ .a = 0xBFC0_0000, .b = 0x4000_0000 },
        .expect = .{ .bits = 0xC040_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "inf*0",
        .input = .{ .a = 0x7F80_0000, .b = 0x0000_0000 },
        .expect = .{ .bits = 0x7FC0_0000, .flags = f.ioc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "0*-inf",
        .input = .{ .a = 0x0000_0000, .b = 0xFF80_0000 },
        .expect = .{ .bits = 0x7FC0_0000, .flags = f.ioc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "-inf*2",
        .input = .{ .a = 0xFF80_0000, .b = 0x4000_0000 },
        .expect = .{ .bits = 0xFF80_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "-0*5",
        .input = .{ .a = 0x8000_0000, .b = 0x40A0_0000 },
        .expect = .{ .bits = 0x8000_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "+0*-0",
        .input = .{ .a = 0x0000_0000, .b = 0x8000_0000 },
        .expect = .{ .bits = 0x8000_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "max*2 overflows",
        .input = .{ .a = 0x7F7F_FFFF, .b = 0x4000_0000 },
        .expect = .{ .bits = 0x7F80_0000, .flags = f.ofc | f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "max*2, RZ",
        .input = .{ .a = 0x7F7F_FFFF, .b = 0x4000_0000, .mode = .zero },
        .expect = .{ .bits = 0x7F7F_FFFF, .flags = f.ofc | f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "exact denormal result",
        .input = .{ .a = 0x0080_0000, .b = 0x3F00_0000 },
        .expect = .{ .bits = 0x0040_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "inexact denormal ties to even",
        .input = .{ .a = 0x0000_0003, .b = 0x3F00_0000 },
        .expect = .{ .bits = 0x0000_0002, .flags = f.ufc | f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "denormal squared, RN",
        .input = .{ .a = 0x0000_0001, .b = 0x0000_0001 },
        .expect = .{ .bits = 0x0000_0000, .flags = f.ufc | f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "denormal squared, RP",
        .input = .{ .a = 0x0000_0001, .b = 0x0000_0001, .mode = .plus_inf },
        .expect = .{ .bits = 0x0000_0001, .flags = f.ufc | f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "FZ flushes a denormal input",
        .input = .{ .a = 0x0000_0001, .b = 0x3F80_0000, .fz = 1 },
        .expect = .{ .bits = 0x0000_0000, .flags = f.idc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "FZ flushes a tiny result",
        .input = .{ .a = 0x0080_0000, .b = 0x3F00_0000, .fz = 1 },
        .expect = .{ .bits = 0x0000_0000, .flags = f.ufc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "(1+ulp)^2 rounds",
        .input = .{ .a = 0x3F80_0001, .b = 0x3F80_0001 },
        .expect = .{ .bits = 0x3F80_0002, .flags = f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "qNaN*inf passes through",
        .input = .{ .a = 0x7FC0_0001, .b = 0x7F80_0000 },
        .expect = .{ .bits = 0x7FC0_0001 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "0*sNaN",
        .input = .{ .a = 0x0000_0000, .b = 0x7F80_0002 },
        .expect = .{ .bits = 0x7FC0_0002, .flags = f.ioc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "DN with sNaN",
        .input = .{ .a = 0x7F80_0002, .b = 0x3F80_0000, .dn = 1 },
        .expect = .{ .bits = 0x7FC0_0000, .flags = f.ioc },
    },
};

const nmul32 = [_]V32{
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "2*3",
        .input = .{ .a = 0x4000_0000, .b = 0x4040_0000 },
        .expect = .{ .bits = 0xC0C0_0000 },
    },
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "-0*5",
        .input = .{ .a = 0x8000_0000, .b = 0x40A0_0000 },
        .expect = .{ .bits = 0x0000_0000 },
    },
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "inf*0 negates the default NaN",
        .input = .{ .a = 0x7F80_0000, .b = 0x0000_0000 },
        .expect = .{ .bits = 0xFFC0_0000, .flags = f.ioc },
    },
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "qNaN sign flips",
        .input = .{ .a = 0x7FC0_0001, .b = 0x3F80_0000 },
        .expect = .{ .bits = 0xFFC0_0001 },
    },
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "max*2 overflows",
        .input = .{ .a = 0x7F7F_FFFF, .b = 0x4000_0000 },
        .expect = .{ .bits = 0xFF80_0000, .flags = f.ofc | f.ixc },
    },
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "rounds RP before negating",
        .input = .{ .a = 0x3F80_0001, .b = 0x3F80_0001, .mode = .plus_inf },
        .expect = .{ .bits = 0xBF80_0003, .flags = f.ixc },
    },
};

pub const mul64 = [_]V64{
    .{
        .encoding = "VMUL (floating-point)",
        .name = "2*3",
        .input = .{ .a = 0x4000_0000_0000_0000, .b = 0x4008_0000_0000_0000 },
        .expect = .{ .bits = 0x4018_0000_0000_0000 },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "inf*0",
        .input = .{ .a = 0x7FF0_0000_0000_0000, .b = 0 },
        .expect = .{ .bits = 0x7FF8_0000_0000_0000, .flags = f.ioc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "(1+ulp)^2 rounds",
        .input = .{ .a = 0x3FF0_0000_0000_0001, .b = 0x3FF0_0000_0000_0001 },
        .expect = .{ .bits = 0x3FF0_0000_0000_0002, .flags = f.ixc },
    },
    .{
        .encoding = "VMUL (floating-point)",
        .name = "exact denormal result",
        .input = .{ .a = 0x0010_0000_0000_0000, .b = 0x3FE0_0000_0000_0000 },
        .expect = .{ .bits = 0x0008_0000_0000_0000 },
    },
};

const nmul64 = [_]V64{
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "2*3",
        .input = .{ .a = 0x4000_0000_0000_0000, .b = 0x4008_0000_0000_0000 },
        .expect = .{ .bits = 0xC018_0000_0000_0000 },
    },
    .{
        .encoding = "VNMUL (floating-point)",
        .name = "qNaN sign flips",
        .input = .{ .a = 0x7FF8_0000_0000_0001, .b = 0x3FF0_0000_0000_0000 },
        .expect = .{ .bits = 0xFFF8_0000_0000_0001 },
    },
};

pub const claimed = [_][]const u8{
    "VMUL (floating-point)",
    "VNMUL (floating-point)",
};

pub const covered = vector.encodingsOf(case.Binary(u32), case.Result(u32), &mul32) ++
    vector.encodingsOf(case.Binary(u32), case.Result(u32), &nmul32) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &mul64) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &nmul64);

const test_vector = chip_root.core.cpu.conformance.vector;

const format = chip_root.core.cpu.fpu.format;

const mul = chip_root.core.cpu.fpu.mul;

const test_case = chip_root.core.cpu.fpu.case;

const vectors = @This();

const In32 = test_case.Binary(u32);

const Out32 = test_case.Result(u32);

const In64 = test_case.Binary(u64);

const Out64 = test_case.Result(u64);

fn test_mul32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = mul.mul(format.single, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_nmul32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = mul.nmul(format.single, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_mul64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = mul.mul(format.double, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_nmul64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = mul.nmul(format.double, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

test "VMUL.F32 matches FPMul" {
    try test_vector.expectAll(In32, Out32, test_mul32, &vectors.mul32);
}

test "VNMUL.F32 matches FPNeg(FPMul)" {
    try test_vector.expectAll(In32, Out32, test_nmul32, &vectors.nmul32);
}

test "VMUL.F64 matches FPMul" {
    try test_vector.expectAll(In64, Out64, test_mul64, &vectors.mul64);
}

test "VNMUL.F64 matches FPNeg(FPMul)" {
    try test_vector.expectAll(In64, Out64, test_nmul64, &vectors.nmul64);
}

test "every vector is counted in covered" {
    const total = vectors.mul32.len + vectors.nmul32.len + vectors.mul64.len + vectors.nmul64.len;
    try std.testing.expectEqual(total, vectors.covered.len);
}
