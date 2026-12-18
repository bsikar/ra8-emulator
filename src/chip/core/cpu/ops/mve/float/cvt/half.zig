//! MVE VCVTB and VCVTT between F16 and F32 lanes (T1), predicated by VPR
//! (RA8EMU-23). hw1 is 111 op 1110 0 D 11 1111 and hw2 is Qd T 1110 0 0 M
//! 0 Qm 1, per QEMU's mve.decode and LLVM's assembler: op=0 narrows F32 to
//! F16 (vcvtb/vcvtt.f16.f32), op=1 widens F16 to F32, and T picks the top
//! half of each word. D and M would name Q8 and above, so they must be
//! zero. hw2 bit 7 set is VMAXNMA/VMINNMA and is left to its own group.
//! The lane semantics are in src/chip/core/cpu/mve/float/cvt/cvt.zig.
const std = @import("std");

const Cpu = @import("../../../../cpu.zig").Cpu;
const Instr = @import("../../../../instr.zig").Instr;
const mve = @import("../../../../mve/all.zig");
const mve_beats = @import("../../beats.zig");
const op = @import("../../../../op.zig");

const chip_root = @import("../../../../../../root.zig");

pub const group: op.Group = .{ .name = "mve_float_cvt_half", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with op (bit 12) masked out.
    pub const hw1: u16 = 0xEE3F;
    pub const hw1_mask: u16 = 0xEFFF;
    /// hw2 with Qd (15:13), T (12) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0E01;
    pub const hw2_mask: u16 = 0x0FF1;
};

/// The fields one encoding names.
pub const Fields = struct { qd: u3, qm: u3, widen: bool, top: bool };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    return .{
        .qd = @intCast(instr.hw2 >> 13 & 7),
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .widen = instr.hw1 >> 12 & 1 == 1,
        .top = instr.hw2 >> 12 & 1 == 1,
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
    const result = if (f.widen)
        mve.float.cvt.fromHalf(old, m, f.top, mask, &cpu.fp.fpscr)
    else
        mve.float.cvt.toHalf(old, m, f.top, mask, &cpu.fp.fpscr);
    mve.qreg.write(bank, f.qd, result);
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_cvt = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = test_cvt.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q0 starts as 0xAAAA in every half; q1 = {1, -2, 0.5, 65520} as F32.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0xAAAAAAAA_AAAAAAAA_AAAAAAAA_AAAAAAAA);
    test_qreg.write(&cpu.fp.bank, 1, 0x477FF000_3F000000_C0000000_3F800000);
    return cpu;
}

test "vcvtb.f16.f32 q0, q1 writes the bottom halves and keeps the tops" {
    var cpu = loaded();
    try test_run(&cpu, 0xEE3F, 0x0E03);
    // 65520 rounds to infinity and raises OFC and IXC.
    try std.testing.expectEqual(@as(u128, 0xAAAA7C00_AAAA3800_AAAAC000_AAAA3C00), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ofc);
}

test "vcvtt.f16.f32 q0, q1 writes the top halves and keeps the bottoms" {
    var cpu = loaded();
    try test_run(&cpu, 0xEE3F, 0x1E03);
    try std.testing.expectEqual(@as(u128, 0x7C00AAAA_3800AAAA_C000AAAA_3C00AAAA), test_qreg.read(&cpu.fp.bank, 0));
}

test "vcvtb.f32.f16 q0, q1 and vcvtt.f32.f16 q7, q6 widen the chosen half" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x3800_3C00_C000_3800_3C00_C000_4000_3C00);
    try test_run(&cpu, 0xFE3F, 0x0E03);
    try std.testing.expectEqual(@as(u128, 0x3F800000_3F000000_C0000000_3F800000), test_qreg.read(&cpu.fp.bank, 0));
    test_qreg.write(&cpu.fp.bank, 6, 0x3800_3C00_C000_3800_3C00_C000_4000_3C00);
    try test_run(&cpu, 0xFE3F, 0xFE0D);
    try std.testing.expectEqual(@as(u128, 0x3F000000_C0000000_3F800000_40000000), test_qreg.read(&cpu.fp.bank, 7));
}

test "the table routes all four forms here" {
    for ([_][2]u16{ .{ 0xEE3F, 0x0E03 }, .{ 0xEE3F, 0x1E03 }, .{ 0xFE3F, 0x0E03 }, .{ 0xFE3F, 0xFE0D } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_cvt_half", hit.group);
    }
}

test "unclaimed: D or M set, or the VMAXNMA tail" {
    try std.testing.expect(test_cvt.fields(wide(0xEE7F, 0x0E03)) == null);
    try std.testing.expect(test_cvt.fields(wide(0xEE3F, 0x0E23)) == null);
    try std.testing.expect(test_cvt.fields(wide(0xEE3F, 0x0E83)) == null);
}
