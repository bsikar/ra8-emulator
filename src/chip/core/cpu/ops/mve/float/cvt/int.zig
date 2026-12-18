//! MVE VCVT between float and integer lanes (T1) and VCVTA/N/P/M, float to
//! integer with a named rounding, predicated by VPR (RA8EMU-23). hw1 is
//! 1111 1111 1 D 11 size 11; size 1 pairs F16 with 16-bit integers, size 2
//! pairs F32 with 32-bit ones, and sizes 0 and 3 are left unclaimed. hw2
//! is Qd 0 011 op 1 M 0 Qm 0 for VCVT, where op is 00 S->F, 01 U->F, 10
//! F->S and 11 F->U (toward zero), or Qd 000 rm U 1 M 0 Qm 0 for VCVTA/N/
//! P/M, where rm 00 is ties away, 01 nearest, 10 toward +inf and 11 toward
//! -inf. Both layouts follow QEMU's mve.decode and LLVM's assembler. D and
//! M would name Q8 and above, so they must be zero. The lane semantics are
//! in src/chip/core/cpu/mve/float/int/int.zig.
const std = @import("std");

const Cpu = @import("../../../../cpu.zig").Cpu;
const fpu = @import("../../../../fpu/all.zig");
const Instr = @import("../../../../instr.zig").Instr;
const mve = @import("../../../../mve/all.zig");
const mve_beats = @import("../../beats.zig");
const op = @import("../../../../op.zig");

const chip_root = @import("../../../../../../root.zig");

const Rounding = fpu.rounding.Rounding;

pub const group: op.Group = .{ .name = "mve_float_cvt_int", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with size (3:2) masked out.
    pub const hw1: u16 = 0xFFB3;
    pub const hw1_mask: u16 = 0xFFF3;
    /// VCVT: hw2 with Qd, op (8:7) and Qm masked out.
    pub const plain_hw2: u16 = 0x0640;
    pub const plain_mask: u16 = 0x1E71;
    /// VCVTA/N/P/M: hw2 with Qd, rm (9:8), U (7) and Qm masked out.
    pub const rmode_hw2: u16 = 0x0040;
    pub const rmode_mask: u16 = 0x1C71;
};

/// The fields one encoding names. `rounding` is null for an int-to-float
/// conversion.
pub const Fields = struct { qd: u3, qm: u3, size: mve.float.Size, unsigned: bool, rounding: ?Rounding };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    const size: mve.float.Size = switch (instr.hw1 >> 2 & 3) {
        1 => .half,
        2 => .word,
        else => return null,
    };
    const rounding: ?Rounding = if (instr.hw2 & encodings.plain_mask == encodings.plain_hw2)
        (if (instr.hw2 >> 8 & 1 == 1) .zero else null)
    else if (instr.hw2 & encodings.rmode_mask == encodings.rmode_hw2)
        rmode(@intCast(instr.hw2 >> 8 & 3))
    else
        return null;
    return .{
        .qd = @intCast(instr.hw2 >> 13 & 7),
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .size = size,
        .unsigned = instr.hw2 >> 7 & 1 == 1,
        .rounding = rounding,
    };
}

/// The rounding a VCVTA/N/P/M rm field names.
pub fn rmode(rm: u2) Rounding {
    return switch (rm) {
        0 => .ties_away,
        1 => .nearest,
        2 => .plus_inf,
        3 => .minus_inf,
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
    const result = if (f.rounding) |r|
        mve.float.int.toInt(old, m, f.size, f.unsigned, r, 0, mask, fpscr)
    else
        mve.float.int.fromInt(old, m, f.size, f.unsigned, 0, mask, fpscr);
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

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16, q1: u128) !u128 {
    test_qreg.write(&cpu.fp.bank, 1, q1);
    const instr = wide(hw1, hw2);
    const exec = cvt.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
    return test_qreg.read(&cpu.fp.bank, 0);
}

// {2.5, -2.5, 1.5, -0.5} as F32.
const halves: u128 = 0xBF000000_3FC00000_C0200000_40200000;

test "vcvt.f32.s32 and vcvt.f32.u32 q0, q1" {
    var cpu: test_Cpu = .{ .bus = undefined };
    // {1, -1, 3, 0} signed.
    try std.testing.expectEqual(
        @as(u128, 0x00000000_40400000_BF800000_3F800000),
        try test_run(&cpu, 0xFFBB, 0x0642, 0x00000000_00000003_FFFFFFFF_00000001),
    );
    // 0xFFFFFFFF unsigned rounds to 2^32.
    try std.testing.expectEqual(@as(u128, 0x4F800000), try test_run(&cpu, 0xFFBB, 0x06C2, 0xFFFFFFFF));
}

test "vcvt.s32.f32 and vcvt.u32.f32 round toward zero" {
    var cpu: test_Cpu = .{ .bus = undefined };
    try std.testing.expectEqual(
        @as(u128, 0x00000000_00000001_FFFFFFFE_00000002),
        try test_run(&cpu, 0xFFBB, 0x0742, halves),
    );
    // Negative lanes saturate to 0 unsigned and raise IOC.
    try std.testing.expectEqual(
        @as(u128, 0x00000000_00000001_00000000_00000002),
        try test_run(&cpu, 0xFFBB, 0x07C2, halves),
    );
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "vcvta, vcvtn and vcvtp pick their rounding" {
    var cpu: test_Cpu = .{ .bus = undefined };
    // Ties away: {3, -3, 2, -1}.
    try std.testing.expectEqual(
        @as(u128, 0xFFFFFFFF_00000002_FFFFFFFD_00000003),
        try test_run(&cpu, 0xFFBB, 0x0042, halves),
    );
    // Toward +inf: {3, -2, 2, 0}.
    try std.testing.expectEqual(
        @as(u128, 0x00000000_00000002_FFFFFFFE_00000003),
        try test_run(&cpu, 0xFFBB, 0x0242, halves),
    );
    // Nearest even, unsigned: {2, 0, 2, 0}.
    try std.testing.expectEqual(
        @as(u128, 0x00000000_00000002_00000000_00000002),
        try test_run(&cpu, 0xFFBB, 0x01C2, halves),
    );
}

test "F16 forms: vcvt.f16.s16 q7, q6 and vcvtm.u16.f16 q2, q4" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 6, 0x0001_FFFF_0002_FFFE_0003_FFFD_0004_FFFC);
    var instr = wide(0xFFB7, 0xE64C);
    try (cvt.group.decode(instr) orelse return error.NotClaimed)(&cpu, instr);
    try std.testing.expectEqual(@as(u128, 0x3C00_BC00_4000_C000_4200_C200_4400_C400), test_qreg.read(&cpu.fp.bank, 7));
    // 1.5 rounds down to 1 in every lane.
    test_qreg.write(&cpu.fp.bank, 4, 0x3E00_3E00_3E00_3E00_3E00_3E00_3E00_3E00);
    instr = wide(0xFFB7, 0x43C8);
    try (cvt.group.decode(instr) orelse return error.NotClaimed)(&cpu, instr);
    try std.testing.expectEqual(@as(u128, 0x0001_0001_0001_0001_0001_0001_0001_0001), test_qreg.read(&cpu.fp.bank, 2));
}

test "the table routes every form here" {
    const all = [_][2]u16{
        .{ 0xFFBB, 0x0642 }, .{ 0xFFBB, 0x06C2 }, .{ 0xFFBB, 0x0742 }, .{ 0xFFBB, 0x07C2 }, .{ 0xFFB7, 0xE64C },
        .{ 0xFFB7, 0x67CA }, .{ 0xFFBB, 0x0042 }, .{ 0xFFBB, 0x01C2 }, .{ 0xFFBB, 0x0242 }, .{ 0xFFB7, 0x43C8 },
    };
    for (all) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_cvt_int", hit.group);
    }
}

test "unclaimed: size 0 or 3, D or M set" {
    try std.testing.expect(cvt.fields(wide(0xFFB3, 0x0642)) == null);
    try std.testing.expect(cvt.fields(wide(0xFFBF, 0x0642)) == null);
    try std.testing.expect(cvt.fields(wide(0xFFFB, 0x0642)) == null);
    try std.testing.expect(cvt.fields(wide(0xFFBB, 0x0662)) == null);
    try std.testing.expect(cvt.fields(wide(0xFFBB, 0x0062)) == null);
}
