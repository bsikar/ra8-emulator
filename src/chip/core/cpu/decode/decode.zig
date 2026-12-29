//! The decoder: asks each group in src/chip/core/cpu/ops/table.zig in turn and
//! returns the first one that recognises the encoding.
//!
//! To avoid scanning all 122 groups on every decode miss, groups are partitioned
//! at comptime by width and `hw1` prefix bits while keeping their exact order
//! from `table.groups`.
const std = @import("std");

pub const fpu_gate = @import("fpu_gate.zig");
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
pub const pac_gate = @import("pac_gate.zig");
const table = @import("../ops/table.zig");

pub const Hit = struct {
    /// The class the instruction was decoded under.
    group: []const u8,
    exec: op.Exec,
    /// Whether a lockstep oracle checks it; see `op.Group`.
    oracle: bool,
    /// How it treats a nonzero EPSR.ECI (RA8EMU-453).
    eci: op.Eci = .refuses,
};

/// The core feature profiles (RA8EMU-233).
pub const profile = @import("../profile.zig");

/// Decode as the Cortex-M85 does: every group in the table.
pub fn decode(instr: Instr) ?Hit {
    return decodeFor(profile.Profile.m85, instr);
}

/// Decode as a core with `core` does: a group whose feature it lacks is
/// not asked.
pub fn decodeFor(core: profile.Profile, instr: Instr) ?Hit {
    if (instr.size == 2) {
        return scan(core, instr, dispatch.buckets16[instr.hw1 >> 10]);
    }
    if (instr.size == 4 and instr.hw1 >= 0xE800) {
        return scan(core, instr, dispatch.buckets32[(instr.hw1 >> 8) - 0xE8]);
    }
    return scanAll(core, instr);
}

/// True when the M85 decodes `instr` but `core` does not: an encoding
/// UNDEFINED on this core, which takes UsageFault UNDEFINSTR.
pub fn refused(core: profile.Profile, instr: Instr) bool {
    return decodeFor(core, instr) == null and decode(instr) != null;
}

/// The decoded-instruction cache in front of `decode` (RA8EMU-317).
pub const cache = @import("cache.zig");

/// Straight-line runs of decoded instructions (RA8EMU-403).
pub const block = @import("../block/block.zig");
pub const block_cache = @import("../block/cache.zig");
pub const code_lines = @import("../code_lines.zig");

/// The disassembler built on this table (RA8EMU-17).
pub const text = @import("../text/all.zig");

const Masks = struct {
    m16: u64 = 0,
    m32: u24 = 0,
};

const MaskEntry = struct {
    name: []const u8,
    masks: Masks,
};

const all_masks: Masks = .{ .m16 = std.math.maxInt(u64), .m32 = std.math.maxInt(u24) };

fn m16(comptime hw1_mask: u16, comptime hw1_val: u16) u64 {
    const hi_mask: u6 = @truncate(hw1_mask >> 10);
    const hi_val: u6 = @truncate((hw1_val & hw1_mask) >> 10);
    var bits: u64 = 0;
    for (0..64) |i| {
        const b: u6 = @intCast(i);
        if ((b & hi_mask) == hi_val) bits |= @as(u64, 1) << b;
    }
    return bits;
}

fn m32(comptime hw1_mask: u16, comptime hw1_val: u16) u24 {
    const hi_mask: u8 = @truncate(hw1_mask >> 8);
    const hi_val: u8 = @truncate((hw1_val & hw1_mask) >> 8);
    var bits: u24 = 0;
    for (0..24) |i| {
        const b: u8 = @intCast(0xE8 + i);
        if ((b & hi_mask) == hi_val) bits |= @as(u24, 1) << @intCast(i);
    }
    return bits;
}

fn only16(comptime name: []const u8, comptime bits: u64) MaskEntry {
    return .{ .name = name, .masks = .{ .m16 = bits } };
}

fn only32(comptime name: []const u8, comptime bits: u24) MaskEntry {
    return .{ .name = name, .masks = .{ .m32 = bits } };
}

const group_masks = blk: {
    @setEvalBranchQuota(100_000);
    break :blk [_]MaskEntry{
        .{ .name = "hint", .masks = .{ .m16 = m16(0xFF0F, 0xBF00), .m32 = m32(0xFFFF, 0xF3AF) } },
        only32("barrier", m32(0xFFFF, 0xF3BF)),
        only16("push_pop", m16(0xFE00, 0xB400) | m16(0xFE00, 0xBC00)),
        only16("sp_arith", m16(0xFF00, 0xB000) | m16(0xF800, 0xA800) | m16(0xF800, 0xA000)),
        only16("ldr_literal", m16(0xF800, 0x4800)),
        only16("ldst_imm", m16(0xC000, 0x6000) | m16(0xE000, 0x8000)),
        only16("ldst_reg", m16(0xF000, 0x5000)),
        only16("ldm_stm", m16(0xF000, 0xC000)),
        only16("shift_imm", m16(0xE000, 0x0000)),
        only16("add_sub", m16(0xF800, 0x1800) | m16(0xE000, 0x2000)),
        only16("dp_reg", m16(0xFC00, 0x4000)),
        only16("special_data", m16(0xFC00, 0x4400)),
        only16("cps", m16(0xFFE8, 0xB660)),
        only16("cbz", m16(0xF500, 0xB100)),
        only16("extend", m16(0xFF00, 0xB200)),
        only16("reverse", m16(0xFF00, 0xBA00)),
        only16("it", m16(0xFF00, 0xBF00)),
        only16("branch", m16(0xF000, 0xD000) | m16(0xF800, 0xE000)),
        only32("mov_wide", m32(0xFBF0, 0xF240) | m32(0xFBF0, 0xF2C0)),
        only32("divide", m32(0xFFF0, 0xFB90) | m32(0xFFF0, 0xFBB0)),
        only32("dp_shifted", m32(0xFE00, 0xEA00)),
        only32("shift_reg", m32(0xFF80, 0xFA00)),
        only32("add_sub_wide", m32(0xFBF0, 0xF200) | m32(0xFBF0, 0xF2A0)),
        only32("long_mul", m32(0xFF00, 0xFB00)),
        only32("mrs_msr", m32(0xFF00, 0xF300)),
        only32("ldst_reg_wide", m32(0xFE00, 0xF800)),
        only32("bitfield", m32(0xFF00, 0xF300)),
        only32("mul_acc", m32(0xFFF0, 0xFB00)),
        only32("saturate", m32(0xFF00, 0xF300)),
        only32("misc_wide", m32(0xFF00, 0xFA00)),
        only32("extend_wide", m32(0xFF00, 0xFA00)),
        only32("pkh", m32(0xFFF0, 0xEAC0)),
        only32("parallel", m32(0xFF80, 0xFA80)),
        only32("sel", m32(0xFFF0, 0xFAA0)),
        only32("sat_arith", m32(0xFFF0, 0xFA80)),
        only32("extend_b16", m32(0xFF00, 0xFA00)),
        only32("sat16", m32(0xFF00, 0xF300)),
        only32("usad8", m32(0xFFF0, 0xFB70)),
        only32("umaal", m32(0xFFF0, 0xFBE0)),
        only32("dsp_mul16", m32(0xFF00, 0xFB00)),
        only32("dsp_dual", m32(0xFF00, 0xFB00)),
        only32("dsp_mulhi", m32(0xFF00, 0xFB00)),
        only32("dsp_long_mul", m32(0xFF00, 0xFB00)),
        only32("csel", m32(0xFFF0, 0xEA50)),
        only32("lob", m32(0xFF00, 0xF000)),
        only32("long_shift", m32(0xFFF0, 0xEA50)),
        only32("long_shift_reg", m32(0xFFF0, 0xEA50)),
        only32("long_shift_sat", m32(0xFFF0, 0xEA50)),
        only32("long_shift_sat64", m32(0xFFF0, 0xEA50)),
        .{ .name = "udf", .masks = .{ .m16 = m16(0xFF00, 0xDE00), .m32 = m32(0xFFF0, 0xF7F0) } },
        only16("bkpt", m16(0xFF00, 0xBE00)),
        only16("svc", m16(0xFF00, 0xDF00)),
        only32("table_branch", m32(0xFFF0, 0xE8D0)),
        only16("blxns", m16(0xFF87, 0x4784)),
        only16("bxns", m16(0xFF87, 0x4704)),
        only32("sg", m32(0xFFFF, 0xE97F)),
        only32("tt", m32(0xFFF0, 0xE840)),
        only32("imm_logic", m32(0xFA00, 0xF000)),
        only32("imm_arith", m32(0xFA00, 0xF000)),
        only32("branch_wide", m32(0xF800, 0xF000)),
        only32("branch_future", m32(0xF800, 0xF000)),
        only32("ldst_wide", m32(0xFE00, 0xF800)),
        only32("ldr_literal_wide", m32(0xFE1F, 0xF81F)),
        only32("preload", m32(0xFE50, 0xF810)),
        only32("fp_arith", m32(0xFF00, 0xEE00)),
        only32("fp_unary", m32(0xFFB0, 0xEEB0)),
        only32("fp_system", m32(0xFF00, 0xEE00)),
        only32("fp_convert", m32(0xFFB0, 0xEEB0)),
        only32("fp_directed", m32(0xFF00, 0xFE00) | m32(0xFF00, 0xEE00)),
        only32("fp_move", m32(0xFFE0, 0xEE00) | m32(0xFFE0, 0xEC40)),
        only32("vscclrm", m32(0xFFBF, 0xEC9F)),
        only32("vlldm_vlstm", m32(0xFFE0, 0xEC20)),
        only32("vlldm_vlstm_t2", m32(0xFFE0, 0xEC20)),
        only32("fp_mem", m32(0xFE00, 0xEC00)),
        only32("mve_vpst", m32(0xFFBF, 0xFE31)),
        only32("mve_int", m32(0xEFC1, 0xEF00)),
        only32("mve_bitwise", m32(0xEFC1, 0xEF00)),
        only32("mve_modimm", m32(0xEFF8, 0xEF80)),
        only32("mve_widen", m32(0xEFE0, 0xEEA0) | m32(0xEFF3, 0xEE31)),
        only32("mve_shift_imm", m32(0xEFC0, 0xEF80)),
        only32("mve_int_pair", m32(0xEFC1, 0xEF00)),
        only32("mve_int_shift", m32(0xEFF1, 0xEE31) | m32(0xEFC1, 0xEF00)),
        only32("mve_int_mulh", m32(0xEFC1, 0xEE01) | m32(0xEFC1, 0xEF00)),
        only32("mve_int_vmla", m32(0xEFC1, 0xEE01)),
        only32("mve_int_scalar", m32(0xEFC1, 0xEE01) | m32(0xEFC1, 0xEE00)),
        only32("mve_vcmp", m32(0xFF81, 0xFE01)),
        only32("mve_vpred", m32(0xFFF1, 0xFE31)),
        only32("mve_vctp", m32(0xFFC0, 0xF000)),
        only32("mve_lob_tp", m32(0xFF00, 0xF000)),
        only32("mve_vdup", m32(0xFFB1, 0xEEA0)),
        only32("mve_lane_move", m32(0xFF00, 0xEE00)),
        only32("mve_lane_pair", m32(0xFFE0, 0xEC00)),
        only32("mve_vmaxv", m32(0xEFF0, 0xEEE0)),
        only32("mve_reduce", m32(0xEF00, 0xEE00)),
        only32("mve_int_vqdmlah", m32(0xFFC1, 0xEE00)),
        only32("mve_vldr", m32(0xFE40, 0xEC00)),
        only32("mve_vldr_wide", m32(0xEE40, 0xEC00)),
        only32("mve_gather", m32(0xEFA0, 0xEC80)),
        only32("mve_gather64", m32(0xEFE0, 0xEC80)),
        only32("mve_gather_imm", m32(0xFF01, 0xFD00)),
        only32("mve_vld_il", m32(0xFFC0, 0xFC80)),
        only32("mve_float", m32(0xEFC1, 0xEF00)),
        only32("mve_float_scalar", m32(0xEFF1, 0xEE30) | m32(0xEFF1, 0xEE31)),
        only32("mve_vcmp_fp", m32(0xEFB1, 0xEE31)),
        only32("mve_float_fma", m32(0xFFC1, 0xEF00)),
        only32("mve_float_unary", m32(0xFFF3, 0xFFB1)),
        only32("mve_float_cvt_half", m32(0xEFFF, 0xEE3F)),
        only32("mve_float_cvt_int", m32(0xFFF3, 0xFFB3)),
        only32("mve_float_cvt_fixed", m32(0xEFE0, 0xEFA0) | m32(0xEFF0, 0xEFB0)),
        only32("mve_float_rint", m32(0xFFF3, 0xFFB2)),
        only32("mve_float_maxnm", m32(0xFFC1, 0xFF00)),
        only32("mve_float_maxnma", m32(0xEFFF, 0xEE3F)),
        only32("mve_float_maxnmv", m32(0xEFFD, 0xEEEC)),
        only32("mve_float_vcadd", m32(0xFEE1, 0xFC80)),
        only32("mve_float_vcmla", m32(0xFE61, 0xFC20)),
        only32("mve_float_vcmul", m32(0xEFF1, 0xEE30)),
        only32("ldrd_strd", m32(0xFE40, 0xE840)),
        only32("exclusive", m32(0xFF00, 0xE800) | m32(0xFFFF, 0xF3BF)),
        only32("acq_rel", m32(0xFF00, 0xE800)),
        only32("clrm", m32(0xFFFF, 0xE89F)),
        only32("ldm_stm_wide", m32(0xFE00, 0xE800)),
        only32("pac", m32(0xFFFF, 0xF3AF) | m32(0xFF00, 0xFB00)),
    };
};

fn lookupMasks(comptime name: []const u8) Masks {
    for (group_masks) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.masks;
    }
    return all_masks;
}

const Dispatch = struct {
    buckets16: [64][]const u8,
    buckets32: [24][]const u8,
};

const dispatch: Dispatch = buildDispatch();

fn buildDispatch() Dispatch {
    @setEvalBranchQuota(500_000);
    std.debug.assert(table.groups.len <= 256);
    var bits16: [table.groups.len]u64 = undefined;
    var bits32: [table.groups.len]u24 = undefined;
    for (table.groups, 0..) |g, i| {
        const masks = lookupMasks(g.name);
        bits16[i] = masks.m16;
        bits32[i] = masks.m32;
    }
    return .{
        .buckets16 = buildBuckets(64, u64, bits16),
        .buckets32 = buildBuckets(24, u24, bits32),
    };
}

fn buildBuckets(
    comptime n: usize,
    comptime MaskInt: type,
    comptime group_bits: [table.groups.len]MaskInt,
) [n][]const u8 {
    var out: [n][]const u8 = undefined;
    inline for (0..n) |bucket| {
        const bit: MaskInt = @as(MaskInt, 1) << @intCast(bucket);
        comptime var count: usize = 0;
        inline for (group_bits) |bits| {
            if (bits & bit != 0) count += 1;
        }
        comptime var list: [count]u8 = undefined;
        comptime var pos: usize = 0;
        inline for (group_bits, 0..) |bits, idx| {
            if (bits & bit != 0) {
                list[pos] = @intCast(idx);
                pos += 1;
            }
        }
        const frozen = list;
        out[bucket] = &frozen;
    }
    return out;
}

fn scan(core: profile.Profile, instr: Instr, indices: []const u8) ?Hit {
    for (indices) |idx| {
        if (tryGroup(core, instr, table.groups[idx])) |hit| return hit;
    }
    return null;
}

fn scanAll(core: profile.Profile, instr: Instr) ?Hit {
    for (table.groups) |group| {
        if (tryGroup(core, instr, group)) |hit| return hit;
    }
    return null;
}

fn tryGroup(core: profile.Profile, instr: Instr, group: op.Group) ?Hit {
    if (!core.has(group.needs)) return null;
    const exec = group.decode(instr) orelse return null;
    if (!fpu_gate.allows(core, group.name, instr)) return null;
    if (!pac_gate.allows(core, group.name, instr)) return null;
    return .{
        .group = group.name,
        .exec = exec,
        .oracle = group.oracle,
        .eci = group.eciOf(instr),
    };
}

const test_decode = @This();

test "a known encoding comes back with its class" {
    const hit = test_decode.decode(.{ .address = 0, .hw1 = 0xBF00, .size = 2 }).?;
    try std.testing.expectEqualStrings("hint", hit.group);
    try std.testing.expect(hit.oracle);
}

test "an encoding no group claims is refused" {
    // ba80, REV with op 0b10: unallocated on Armv8-M. (UDF is claimed: it
    // decodes and is taken as UNDEFINSTR, RA8EMU-282.)
    try std.testing.expect(test_decode.decode(.{ .address = 0, .hw1 = 0xBA80, .size = 2 }) == null);
}

test "every table group is classified and 16-bit buckets exclude 32-bit-only groups" {
    for (table.groups) |g| {
        var found = false;
        for (group_masks) |entry| {
            if (std.mem.eql(u8, entry.name, g.name)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
    for (dispatch.buckets16) |bucket| {
        try std.testing.expect(bucket.len <= 4);
        for (bucket, 0..) |idx, i| {
            if (i > 0) try std.testing.expect(bucket[i - 1] < idx);
        }
    }
    for (dispatch.buckets32) |bucket| {
        for (bucket, 0..) |idx, i| {
            if (i > 0) try std.testing.expect(bucket[i - 1] < idx);
        }
    }
}

test "16-bit bucket dispatch matches linear scan for all 65536 encodings" {
    const profiles = [_]profile.Profile{ profile.Profile.m85, profile.Profile.m55, profile.Profile.m33 };
    for (profiles) |core| {
        for (0..65536) |raw| {
            const instr: Instr = .{ .address = 0, .hw1 = @intCast(raw), .size = 2 };
            try expectSameHit(scanAll(core, instr), test_decode.decodeFor(core, instr));
        }
    }
}

test "32-bit bucket dispatch matches linear scan across all prefixes and fallback paths" {
    const profiles = [_]profile.Profile{ profile.Profile.m85, profile.Profile.m55, profile.Profile.m33 };
    const sample_hw2 = [_]u16{
        0x0000, 0x0010, 0x0040, 0x0800, 0x0A00, 0x0A10, 0x0B10, 0x0C50,
        0x0E01, 0x0F00, 0x0F4D, 0x0F8F, 0x8000, 0x8F2F, 0x8F4F, 0x9000,
        0xA000, 0xC001, 0xD000, 0xE001, 0xE801, 0xE97F, 0xF000, 0xF080,
        0xF0F0, 0xF300, 0xFFFF,
    };
    for (profiles) |core| {
        var hw1: u32 = 0xE800;
        while (hw1 <= 0xFFFF) : (hw1 += 1) {
            for (sample_hw2) |hw2| {
                const instr: Instr = .{ .address = 0, .hw1 = @intCast(hw1), .hw2 = hw2, .size = 4 };
                try expectSameHit(scanAll(core, instr), test_decode.decodeFor(core, instr));
            }
        }
        // Synthetic non-fetched shapes fall back to full scan identically.
        const odd_cases = [_]Instr{
            .{ .address = 0, .hw1 = 0xBF00, .hw2 = 0x8000, .size = 4 },
            .{ .address = 0, .hw1 = 0xF3AF, .hw2 = 0x8000, .size = 0 },
            .{ .address = 0, .hw1 = 0xF3AF, .hw2 = 0x8000, .size = 3 },
        };
        for (odd_cases) |instr| {
            try expectSameHit(scanAll(core, instr), test_decode.decodeFor(core, instr));
        }
    }
}

fn expectSameHit(want: ?Hit, got: ?Hit) !void {
    if (want == null) {
        try std.testing.expect(got == null);
        return;
    }
    const w = want.?;
    const g = got orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(w.group, g.group);
    try std.testing.expectEqual(w.exec, g.exec);
    try std.testing.expectEqual(w.oracle, g.oracle);
    try std.testing.expectEqual(w.eci, g.eci);
}

test {
    _ = fpu_gate;
    _ = pac_gate;
    _ = table;
}
