//! Conformance vectors for VRINTA, VRINTN, VRINTP, VRINTM, VRINTZ, VRINTR
//! and VRINTX, worked from FPRoundInt in the Arm ARM (DDI0553). They cover
//! each rounding and its ties, zero results keeping the operand's sign,
//! values that are already integral, denormals with and without FZ, NaN
//! handling, and IXC raised only by VRINTX.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../root.zig");

const case = defs.case;
const vector = defs.vector;
pub const V32 = defs.V32;
pub const V64 = defs.V64;

const rint32_01 = @import("rint32_01.zig");
const rint32_02 = @import("rint32_02.zig");

const rint32 = rint32_01.values ++
    rint32_02.values;

const rint64_01 = @import("rint64_01.zig");

const rint64 = rint64_01.values;

pub const claimed = [_][]const u8{
    "VRINTA",
    "VRINTN",
    "VRINTP",
    "VRINTM",
    "VRINTZ",
    "VRINTR",
    "VRINTX",
};

pub const covered = vector.encodingsOf(case.Integral(u32), case.Result(u32), &rint32) ++
    vector.encodingsOf(case.Integral(u64), case.Result(u64), &rint64);

const test_vector = chip_root.core.cpu.conformance.vector;

const fpu = chip_root.core.cpu.fpu;

const test_case = fpu.case;

const vectors = fpu.rint.vectors;

fn test_rint32(in: test_case.Integral(u32)) test_case.Result(u32) {
    var fpscr = in.fpscr();
    const bits = fpu.rint.rint(fpu.format.single, in.a, in.rounding, in.exact, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

fn test_rint64(in: test_case.Integral(u64)) test_case.Result(u64) {
    var fpscr = in.fpscr();
    const bits = fpu.rint.rint(fpu.format.double, in.a, in.rounding, in.exact, &fpscr);
    return .{ .bits = bits, .flags = test_case.flagsOf(fpscr) };
}

test "VRINT .F32 forms match FPRoundInt" {
    try test_vector.expectAll(test_case.Integral(u32), test_case.Result(u32), test_rint32, &vectors.rint32);
}

test "VRINT .F64 forms match FPRoundInt" {
    try test_vector.expectAll(test_case.Integral(u64), test_case.Result(u64), test_rint64, &vectors.rint64);
}

test "every vector is counted in covered" {
    try std.testing.expectEqual(vectors.rint32.len + vectors.rint64.len, vectors.covered.len);
}
