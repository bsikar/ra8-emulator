//! Conformance vectors for the MVE multiplies in int.mul.zig, worked from
//! the VMULH, VRMULH, VQDMULH, VQRDMULH, VMLA and VMLAS pseudocode in the
//! Arm ARM (DDI0553). The doubling vectors include the most negative value
//! squared, the one case that saturates. The VQ{R}DMLA{S}H vectors come from
//! /workspace/tools/mve_dmlah.py on the lane's box.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../../root.zig");

const int = defs.int;
const vector = defs.vector;
pub const HighCase = defs.HighCase;
pub const ScalarCase = defs.ScalarCase;
pub const DoublingCase = defs.DoublingCase;

const high_01 = @import("high_01.zig");

pub const high = high_01.values;

const scalar_01 = @import("scalar_01.zig");

pub const scalar = scalar_01.values;

const doubling_01 = @import("doubling_01.zig");

pub const doubling = doubling_01.values;

pub const claimed = [_][]const u8{
    "VMULH T1",
    "VRMULH T1",
    "VQDMULH T1",
    "VQRDMULH T1",
    "VMLA T1",
    "VMLAS T1",
    "VQDMLAH T1",
    "VQRDMLAH T1",
    "VQDMLASH T1",
    "VQRDMLASH T1",
};

pub const covered = vector.encodingsOf(HighCase, int.Sat, &high) ++
    vector.encodingsOf(ScalarCase, u128, &scalar) ++
    vector.encodingsOf(DoublingCase, int.Sat, &doubling);

const test_vector = chip_root.core.cpu.conformance.vector;

const test_int = chip_root.core.cpu.mve.int;

const mul = chip_root.core.cpu.mve.int.mul;

const vectors = @This();

fn test_high(in: vectors.HighCase) test_int.Sat {
    return mul.multiplyHigh(in.a, in.b, in.size, in.high);
}

fn test_scalar(in: vectors.ScalarCase) u128 {
    return mul.multiplyAddScalar(in.da, in.n, in.scalar, in.size, in.form);
}

fn test_doubling(in: vectors.DoublingCase) test_int.Sat {
    return mul.doublingMultiplyAccumulateHigh(in.da, in.n, in.scalar, in.size, in.form);
}

test "VMULH, VRMULH, VQDMULH and VQRDMULH match the pseudocode" {
    try test_vector.expectAll(vectors.HighCase, test_int.Sat, test_high, &vectors.high);
}

test "VMLA and VMLAS match the pseudocode" {
    try test_vector.expectAll(vectors.ScalarCase, u128, test_scalar, &vectors.scalar);
}

test "VQDMLAH, VQRDMLAH, VQDMLASH and VQRDMLASH match the pseudocode" {
    try test_vector.expectAll(vectors.DoublingCase, test_int.Sat, test_doubling, &vectors.doubling);
}

test "every vector is counted in covered" {
    try std.testing.expectEqual(vectors.high.len + vectors.scalar.len + vectors.doubling.len, vectors.covered.len);
}
