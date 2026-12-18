//! MVE VCVT between float and fixed-point lanes (T1), predicated by VPR
//! (RA8EMU-23). hw1 is 111U 1111 1 D imm6 and hw2 is Qd 0 11 s op 0 1 M 1
//! Qm 0, per QEMU's mve.decode and LLVM's assembler. s=1 pairs F32 with
//! 32-bit fixed point and needs imm6<5> set, fbits = 32 - imm6<4:0>; s=0
//! pairs F16 with 16-bit fixed point and needs imm6<5:4> = 11, fbits = 16 -
//! imm6<3:0>. op=0 converts fixed to float (round to nearest), op=1 float
//! to fixed (toward zero), and U picks unsigned. D and M would name Q8 and
//! above, so they must be zero. The lane semantics are in
//! src/chip/core/cpu/mve/float/int/int.zig.
const std = @import("std");

const Cpu = @import("../../../../cpu.zig").Cpu;
const Instr = @import("../../../../instr.zig").Instr;
const mve = @import("../../../../mve/all.zig");
const mve_beats = @import("../../beats.zig");
const op = @import("../../../../op.zig");

const chip_root = @import("../../../../../../root.zig");

pub const group: op.Group = .{ .name = "mve_float_cvt_fixed", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// F32: hw1 with U (12) and imm6<4:0> masked out.
    pub const word_hw1: u16 = 0xEFA0;
    pub const word_hw1_mask: u16 = 0xEFE0;
    /// F16: hw1 with U (12) and imm6<3:0> masked out.
    pub const half_hw1: u16 = 0xEFB0;
    pub const half_hw1_mask: u16 = 0xEFF0;
    /// hw2 with Qd, s (9), op (8) and Qm masked out.
    pub const hw2: u16 = 0x0C50;
    pub const hw2_mask: u16 = 0x1CF1;
    pub const word_bit: u16 = 0x0200;
};

/// The fields one encoding names.
pub const Fields = struct { qd: u3, qm: u3, size: mve.float.Size, unsigned: bool, to_fixed: bool, fbits: u6 };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const word = instr.hw2 & encodings.word_bit != 0;
    const fbits: u6 = if (word) blk: {
        if (instr.hw1 & encodings.word_hw1_mask != encodings.word_hw1) return null;
        break :blk @intCast(32 - (instr.hw1 & 0x1F));
    } else blk: {
        if (instr.hw1 & encodings.half_hw1_mask != encodings.half_hw1) return null;
        break :blk @intCast(16 - (instr.hw1 & 0xF));
    };
    return .{
        .qd = @intCast(instr.hw2 >> 13 & 7),
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .size = if (word) .word else .half,
        .unsigned = instr.hw1 >> 12 & 1 == 1,
        .to_fixed = instr.hw2 >> 8 & 1 == 1,
        .fbits = fbits,
    };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const bank = &cpu.fp.bank;
    const old = mve.qreg.read(bank, f.qd);
    const m = mve.qreg.read(bank, f.qm);
    const mask = mve_beats.mask(cpu);
    const fpscr = &cpu.fp.fpscr;
    const result = if (f.to_fixed)
        mve.float.int.toInt(old, m, f.size, f.unsigned, .zero, f.fbits, mask, fpscr)
    else
        mve.float.int.fromInt(old, m, f.size, f.unsigned, f.fbits, mask, fpscr);
    mve.qreg.write(bank, f.qd, result);
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const cvt = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = cvt.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "vcvt.f32.s32 q0, q1, #1 and vcvt.f32.u32 q0, q1, #32" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x80000000_00000000_FFFFFFFF_00000003);
    try test_run(&cpu, 0xEFBF, 0x0E52);
    // {1.5, -0.5, 0, -2^30}
    try std.testing.expectEqual(@as(u128, 0xCE800000_00000000_BF000000_3FC00000), test_qreg.read(&cpu.fp.bank, 0));
    try test_run(&cpu, 0xFFA0, 0x0E52);
    // 0x80000000 unsigned with 32 fraction bits is 0.5.
    try std.testing.expectEqual(@as(u32, 0x3F000000), @as(u32, @truncate(test_qreg.read(&cpu.fp.bank, 0) >> 96)));
}

test "vcvt.s32.f32 q0, q1, #16 and vcvt.u32.f32 q7, q6, #3 round toward zero" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x00000000_00000000_BF000000_3FC00000);
    try test_run(&cpu, 0xEFB0, 0x0F52);
    try std.testing.expectEqual(@as(u128, 0x00000000_00000000_FFFF8000_00018000), test_qreg.read(&cpu.fp.bank, 0));
    test_qreg.write(&cpu.fp.bank, 6, 0x40100000_40100000_40100000_40100000);
    try test_run(&cpu, 0xFFBD, 0xEF5C);
    try std.testing.expectEqual(@as(u128, 0x00000012_00000012_00000012_00000012), test_qreg.read(&cpu.fp.bank, 7));
}

test "F16 forms: vcvt.f16.s16 #1, vcvt.s16.f16 q2, q4, #8, and a saturating vcvt.u16.f16 #2" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x0003_0003_0003_0003_0003_0003_0003_0003);
    try test_run(&cpu, 0xEFBF, 0x0C52);
    try std.testing.expectEqual(@as(u128, 0x3E00_3E00_3E00_3E00_3E00_3E00_3E00_3E00), test_qreg.read(&cpu.fp.bank, 0));
    test_qreg.write(&cpu.fp.bank, 4, 0xB800_3E00_B800_3E00_B800_3E00_B800_3E00);
    try test_run(&cpu, 0xEFB8, 0x4D58);
    try std.testing.expectEqual(@as(u128, 0xFF80_0180_FF80_0180_FF80_0180_FF80_0180), test_qreg.read(&cpu.fp.bank, 2));
    test_qreg.write(&cpu.fp.bank, 1, 0x7BFF_7BFF_7BFF_7BFF_7BFF_7BFF_7BFF_7BFF);
    try test_run(&cpu, 0xFFBE, 0x0D52);
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "the table routes every form here" {
    const all = [_][2]u16{
        .{ 0xEFBF, 0x0E52 }, .{ 0xFFA0, 0x0E52 }, .{ 0xEFB0, 0x0F52 }, .{ 0xFFBD, 0xEF5C },
        .{ 0xEFBF, 0x0C52 }, .{ 0xFFB0, 0x0C52 }, .{ 0xEFB8, 0x4D58 }, .{ 0xFFBE, 0x0D52 },
    };
    for (all) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_cvt_fixed", hit.group);
    }
}

test "unclaimed: an F32 imm6 below 32, an F16 imm6 below 48, D or M set" {
    try std.testing.expect(cvt.fields(wide(0xEF9F, 0x0E52)) == null);
    try std.testing.expect(cvt.fields(wide(0xEFA8, 0x0C52)) == null);
    try std.testing.expect(cvt.fields(wide(0xEFFF, 0x0E52)) == null);
    try std.testing.expect(cvt.fields(wide(0xEFBF, 0x0E72)) == null);
}
