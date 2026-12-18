//! MVE vector bitwise operations from the Arm ARM (DDI0553) pseudocode
//! (RA8EMU-630): VAND, VBIC (register), VORR (register), VORN and VEOR.
//! Each works on the whole 128-bit vector at once; lane size does not
//! matter for a bitwise op. `vmov qd, qm` is VORR qd, qm, qm. Predication
//! and beats are applied by whoever writes the result back.

const std = @import("std");

pub const vectors = @import("vectors.zig");

pub const Op = enum { @"and", bic, orr, orn, eor };

/// The result of `op` on vectors `a` (Qn) and `b` (Qm).
pub fn apply(a: u128, b: u128, op: Op) u128 {
    return switch (op) {
        .@"and" => a & b,
        .bic => a & ~b,
        .orr => a | b,
        .orn => a | ~b,
        .eor => a ^ b,
    };
}

const bitwise = @This();

const ones: u128 = ~@as(u128, 0);

const x: u128 = 0xF0F0_F0F0_0000_FFFF_1234_5678_AAAA_5555;

test "each op against all-zero and all-one Qm" {
    try std.testing.expectEqual(@as(u128, 0), bitwise.apply(x, 0, .@"and"));
    try std.testing.expectEqual(x, bitwise.apply(x, ones, .@"and"));
    try std.testing.expectEqual(x, bitwise.apply(x, 0, .bic));
    try std.testing.expectEqual(@as(u128, 0), bitwise.apply(x, ones, .bic));
    try std.testing.expectEqual(x, bitwise.apply(x, 0, .orr));
    try std.testing.expectEqual(ones, bitwise.apply(x, ones, .orr));
    try std.testing.expectEqual(ones, bitwise.apply(x, 0, .orn));
    try std.testing.expectEqual(x, bitwise.apply(x, ones, .orn));
    try std.testing.expectEqual(x, bitwise.apply(x, 0, .eor));
    try std.testing.expectEqual(~x, bitwise.apply(x, ones, .eor));
}

test "VORR with Qn == Qm is a copy" {
    try std.testing.expectEqual(x, bitwise.apply(x, x, .orr));
}

test {
    _ = vectors;
}
