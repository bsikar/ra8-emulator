//! Conformance vectors for the FP loads and stores, worked from VLDR,
//! VSTR, VLDM, VSTM, VPUSH and VPOP in the Arm ARM (DDI0553): start
//! address, first S word, word count and writeback for every addressing
//! form, the FLDMX odd-imm8 step, literal alignment, wrapping, and each
//! UNDEFINED and UNPREDICTABLE case.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../root.zig");

const transfer = defs.transfer;
const vector = defs.vector;
pub const Many = defs.Many;
pub const One = defs.One;

const multiple_01 = @import("multiple_01.zig");
const multiple_02 = @import("multiple_02.zig");

pub const multiple = multiple_01.values ++
    multiple_02.values;

const single_01 = @import("single_01.zig");

pub const single = single_01.values;

pub const claimed = [_][]const u8{
    "VLDM",
    "VSTM",
    "VPUSH",
    "VPOP",
    "VLDR",
    "VSTR",
};

pub const covered = vector.encodingsOf(transfer.Multiple, transfer.Plan, &multiple) ++
    vector.encodingsOf(transfer.Single, transfer.Plan, &single);

const test_vector = chip_root.core.cpu.conformance.vector;

const test_transfer = chip_root.core.cpu.fpu.transfer;

const vectors = @This();

test "VLDM, VSTM, VPUSH and VPOP match the pseudocode" {
    try test_vector.expectAll(test_transfer.Multiple, test_transfer.Plan, test_transfer.multiple, &vectors.multiple);
}

test "VLDR and VSTR match the pseudocode" {
    try test_vector.expectAll(test_transfer.Single, test_transfer.Plan, test_transfer.single, &vectors.single);
}

test "VPUSH and VPOP vectors use SP with writeback" {
    for (vectors.multiple) |v| {
        if (!std.mem.startsWith(u8, v.encoding, "VPUSH") and !std.mem.startsWith(u8, v.encoding, "VPOP")) continue;
        try std.testing.expectEqual(@as(u4, 13), v.input.rn);
        try std.testing.expectEqual(@as(u1, 1), v.input.w);
    }
}

test "every vector is counted in covered" {
    try std.testing.expectEqual(vectors.multiple.len + vectors.single.len, vectors.covered.len);
}
