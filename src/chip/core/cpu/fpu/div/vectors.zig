//! Conformance vectors for VDIV, worked from FPDiv in the Arm ARM
//! (DDI0553). Finite results were checked against an exact rational model
//! rounded per mode. They cover each rounding mode on a non-terminating
//! quotient, 0/0 and inf/inf, division by zero (DZC) against infinity over
//! zero (no flag), signed zeros and infinities, NaN propagation, overflow,
//! exact and inexact denormal results, and FZ turning a denormal divisor
//! into a zero.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../root.zig");

const case = defs.case;
const vector = defs.vector;
pub const V32 = defs.V32;
pub const V64 = defs.V64;

const div32_01 = @import("div32_01.zig");
const div32_02 = @import("div32_02.zig");

pub const div32 = div32_01.values ++
    div32_02.values;

const div64_01 = @import("div64_01.zig");

pub const div64 = div64_01.values;

pub const claimed = [_][]const u8{
    "VDIV",
};

pub const covered = vector.encodingsOf(case.Binary(u32), case.Result(u32), &div32) ++
    vector.encodingsOf(case.Binary(u64), case.Result(u64), &div64);

const test_vector = chip_root.core.cpu.conformance.vector;

const format = chip_root.core.cpu.fpu.format;

const div = chip_root.core.cpu.fpu.div;

const test_case = chip_root.core.cpu.fpu.case;

const vectors = @This();

const In32 = test_case.Binary(u32);

const Out32 = test_case.Result(u32);

const In64 = test_case.Binary(u64);

const Out64 = test_case.Result(u64);

fn test_div32(in: In32) Out32 {
    var fpscr = in.fpscr();
    const bits = div.div(format.single, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_div64(in: In64) Out64 {
    var fpscr = in.fpscr();
    const bits = div.div(format.double, in.a, in.b, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

test "VDIV.F32 matches FPDiv" {
    try test_vector.expectAll(In32, Out32, test_div32, &vectors.div32);
}

test "VDIV.F64 matches FPDiv" {
    try test_vector.expectAll(In64, Out64, test_div64, &vectors.div64);
}

test "every vector is counted in covered" {
    try std.testing.expectEqual(vectors.div32.len + vectors.div64.len, vectors.covered.len);
}
