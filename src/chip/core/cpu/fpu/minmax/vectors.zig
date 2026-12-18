//! Conformance vectors for VMAXNM and VMINNM, worked from FPMaxNum and
//! FPMinNum in the Arm ARM (DDI0553). They cover ordering, signed zeros in
//! both orders, a single quiet NaN losing to any number (infinities
//! included), two quiet NaNs, signalling NaNs winning with IOC, DN, and FZ
//! turning denormals into zeros.
const std = @import("std");

const case = @import("../case.zig");
const vector = @import("../../conformance/vector.zig");

const chip_root = @import("../../../../root.zig");

const f = case.flag;

pub const V32 = vector.Vector(case.Binary(u32), case.Result(u32));
pub const V64 = vector.Vector(case.Binary(u64), case.Result(u64));

const max32 = [_]V32{
    .{
        .encoding = "VMAXNM",
        .name = "2 over 1",
        .input = .{ .a = 0x3F80_0000, .b = 0x4000_0000 },
        .expect = .{ .bits = 0x4000_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "-1 over -2",
        .input = .{ .a = 0xBF80_0000, .b = 0xC000_0000 },
        .expect = .{ .bits = 0xBF80_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "+0 over -0",
        .input = .{ .a = 0x0000_0000, .b = 0x8000_0000 },
        .expect = .{ .bits = 0x0000_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "+0 over -0, swapped",
        .input = .{ .a = 0x8000_0000, .b = 0x0000_0000 },
        .expect = .{ .bits = 0x0000_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "two -0 give -0",
        .input = .{ .a = 0x8000_0000, .b = 0x8000_0000 },
        .expect = .{ .bits = 0x8000_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "a quiet NaN in a loses",
        .input = .{ .a = 0x7FC0_0000, .b = 0x3F80_0000 },
        .expect = .{ .bits = 0x3F80_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "a quiet NaN in b loses",
        .input = .{ .a = 0x3F80_0000, .b = 0xFFC0_0000 },
        .expect = .{ .bits = 0x3F80_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "a quiet NaN loses even to -inf",
        .input = .{ .a = 0x7FC0_0000, .b = 0xFF80_0000 },
        .expect = .{ .bits = 0xFF80_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "two quiet NaNs give the first",
        .input = .{ .a = 0x7FC0_0001, .b = 0xFFC0_0002 },
        .expect = .{ .bits = 0x7FC0_0001 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "two quiet NaNs under DN",
        .input = .{ .a = 0x7FC0_0001, .b = 0xFFC0_0002, .dn = 1 },
        .expect = .{ .bits = 0x7FC0_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "an sNaN wins and signals",
        .input = .{ .a = 0x7F80_0001, .b = 0x3F80_0000 },
        .expect = .{ .bits = 0x7FC0_0001, .flags = f.ioc },
    },
    .{
        .encoding = "VMAXNM",
        .name = "an sNaN beats a quiet NaN",
        .input = .{ .a = 0x7FC0_0001, .b = 0xFF80_0002 },
        .expect = .{ .bits = 0xFFC0_0002, .flags = f.ioc },
    },
    .{
        .encoding = "VMAXNM",
        .name = "+inf",
        .input = .{ .a = 0x7F80_0000, .b = 0x3F80_0000 },
        .expect = .{ .bits = 0x7F80_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "a denormal over zero",
        .input = .{ .a = 0x0000_0001, .b = 0x0000_0000 },
        .expect = .{ .bits = 0x0000_0001 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "FZ: flushed denormals are zeros",
        .input = .{ .a = 0x0000_0001, .b = 0x8000_0000, .fz = 1 },
        .expect = .{ .bits = 0x0000_0000, .flags = f.idc },
    },
};

const min32 = [_]V32{
    .{
        .encoding = "VMINNM",
        .name = "1 under 2",
        .input = .{ .a = 0x3F80_0000, .b = 0x4000_0000 },
        .expect = .{ .bits = 0x3F80_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "-0 under +0",
        .input = .{ .a = 0x0000_0000, .b = 0x8000_0000 },
        .expect = .{ .bits = 0x8000_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "-0 under +0, swapped",
        .input = .{ .a = 0x8000_0000, .b = 0x0000_0000 },
        .expect = .{ .bits = 0x8000_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "a quiet NaN in a loses",
        .input = .{ .a = 0x7FC0_0000, .b = 0x3F80_0000 },
        .expect = .{ .bits = 0x3F80_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "a quiet NaN in b loses",
        .input = .{ .a = 0x3F80_0000, .b = 0x7FC0_0000 },
        .expect = .{ .bits = 0x3F80_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "a quiet NaN loses even to +inf",
        .input = .{ .a = 0xFFC0_0000, .b = 0x7F80_0000 },
        .expect = .{ .bits = 0x7F80_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "an sNaN wins and signals",
        .input = .{ .a = 0x3F80_0000, .b = 0x7F80_0003 },
        .expect = .{ .bits = 0x7FC0_0003, .flags = f.ioc },
    },
    .{
        .encoding = "VMINNM",
        .name = "-inf",
        .input = .{ .a = 0xFF80_0000, .b = 0x3F80_0000 },
        .expect = .{ .bits = 0xFF80_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "FZ: a flushed -denormal makes -0",
        .input = .{ .a = 0x8000_0001, .b = 0x0000_0001, .fz = 1 },
        .expect = .{ .bits = 0x8000_0000, .flags = f.idc },
    },
};

pub const max64 = [_]V64{
    .{
        .encoding = "VMAXNM",
        .name = "1.5 over 1",
        .input = .{ .a = 0x3FF0_0000_0000_0000, .b = 0x3FF8_0000_0000_0000 },
        .expect = .{ .bits = 0x3FF8_0000_0000_0000 },
    },
    .{
        .encoding = "VMAXNM",
        .name = "a quiet NaN loses to -1",
        .input = .{ .a = 0x7FF8_0000_0000_0000, .b = 0xBFF0_0000_0000_0000 },
        .expect = .{ .bits = 0xBFF0_0000_0000_0000 },
    },
};

pub const min64 = [_]V64{
    .{
        .encoding = "VMINNM",
        .name = "-0 under +0",
        .input = .{ .a = 0x0000_0000_0000_0000, .b = 0x8000_0000_0000_0000 },
        .expect = .{ .bits = 0x8000_0000_0000_0000 },
    },
    .{
        .encoding = "VMINNM",
        .name = "an sNaN wins and signals",
        .input = .{ .a = 0x7FF0_0000_0000_0001, .b = 0x0000_0000_0000_0000 },
        .expect = .{ .bits = 0x7FF8_0000_0000_0001, .flags = f.ioc },
    },
};

pub const claimed = [_][]const u8{
    "VMAXNM",
    "VMINNM",
};

pub const covered = vector.encodingsOf(case.Binary(u32), case.Result(u32), &max32) ++
    vector.encodingsOf(case.Binary(u32), case.Result(u32), &min32) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &max64) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &min64);

const test_vector = chip_root.core.cpu.conformance.vector;

const fpu = chip_root.core.cpu.fpu;

const test_case = fpu.case;

const vectors = fpu.minmax.vectors;

const In32 = test_case.Binary(u32);

const Out32 = test_case.Result(u32);

const In64 = test_case.Binary(u64);

const Out64 = test_case.Result(u64);

fn test_max32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = fpu.minmax.num(fpu.format.single, in.a, in.b, .max, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_min32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = fpu.minmax.num(fpu.format.single, in.a, in.b, .min, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_max64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = fpu.minmax.num(fpu.format.double, in.a, in.b, .max, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_min64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = fpu.minmax.num(fpu.format.double, in.a, in.b, .min, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

test "VMAXNM.F32 matches FPMaxNum" {
    try test_vector.expectAll(In32, Out32, test_max32, &vectors.max32);
}

test "VMINNM.F32 matches FPMinNum" {
    try test_vector.expectAll(In32, Out32, test_min32, &vectors.min32);
}

test "VMAXNM.F64 matches FPMaxNum" {
    try test_vector.expectAll(In64, Out64, test_max64, &vectors.max64);
}

test "VMINNM.F64 matches FPMinNum" {
    try test_vector.expectAll(In64, Out64, test_min64, &vectors.min64);
}

test "every vector is counted in covered" {
    const n = vectors.max32.len + vectors.min32.len + vectors.max64.len + vectors.min64.len;
    try std.testing.expectEqual(n, vectors.covered.len);
}
