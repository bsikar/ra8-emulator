//! MVE VCMP and VPT on F16 and F32 lanes, vector (T1) and by scalar (T2)
//! (RA8EMU-23). hw1 is 111s 1110 0 M 11 Qn 1, with s=1 for F16, and hw2 is
//! mask[2:0] fc2 1111 fc1 R x 0 Qm:fc0 (vector, R=0, x=0) or Rm (scalar,
//! R=1, x=fc0), per QEMU's mve.decode and LLVM's assembler. fc2:fc0:fc1
//! picks EQ, NE, GE, LT, GT or LE; fc2=0 with fc0=1 has no float meaning
//! and is left unclaimed, as is Rm of SP or PC. A zero block mask is VCMP;
//! any other is VPT, which opens a block once P0 is written. The integer
//! group rejects these because their size field reads 0b11. Lane semantics
//! are in src/chip/core/cpu/mve/float.cmp.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");
const vpst = @import("../vpst.zig");

const chip_root = @import("../../../../../root.zig");

const Cond = mve.float.cmp.Cond;

pub const group: op.Group = .{ .name = "mve_vcmp_fp", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with s (12), M (6) and Qn (3:1) masked out.
    pub const hw1_mask: u16 = 0xEFB1;
    pub const hw1: u16 = 0xEE31;
    /// hw2's fixed bits 11:8 and 4.
    pub const hw2_mask: u16 = 0x0F10;
    pub const hw2: u16 = 0x0F00;
    pub const scalar_bit: u16 = 0x0040;
};

/// The fields one VCMP or VPT encoding names.
pub const Fields = struct { qn: u3, qm: u3, rm: u4, scalar: bool, size: mve.float.Size, cond: Cond, mask: u4 };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const scalar = instr.hw2 & encodings.scalar_bit != 0;
    const rm: u4 = @intCast(instr.hw2 & 0xF);
    if (scalar and (rm == 13 or rm == 15)) return null;
    if (!scalar and instr.hw2 & 0x0020 != 0) return null;
    const fc0 = if (scalar) instr.hw2 & 0x0020 != 0 else instr.hw2 & 1 != 0;
    const cond = condOf(instr.hw2 & 0x1000 != 0, fc0, instr.hw2 & 0x0080 != 0) orelse return null;
    return .{
        .qn = @intCast(instr.hw1 >> 1 & 7),
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .rm = rm,
        .scalar = scalar,
        .size = if (instr.hw1 >> 12 & 1 == 1) .half else .word,
        .cond = cond,
        .mask = vpst.mask(instr),
    };
}

/// The condition fc2, fc0 and fc1 name, or null for fc2=0 with fc0=1.
pub fn condOf(fc2: bool, fc0: bool, fc1: bool) ?Cond {
    if (!fc2) return if (fc0) null else if (fc1) .ne else .eq;
    if (fc0) return if (fc1) .le else .gt;
    return if (fc1) .lt else .ge;
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const bank = &cpu.fp.bank;
    const n = mve.qreg.read(bank, f.qn);
    const mask = mve_beats.mask(cpu);
    const p0 = if (f.scalar)
        mve.float.scalar.compare(n, cpu.regs.get(f.rm), f.size, f.cond, mask, &cpu.fp.fpscr)
    else
        mve.float.cmp.compare(n, mve.qreg.read(bank, f.qm), f.size, f.cond, mask, &cpu.fp.fpscr);
    const pending = mve_beats.pending(cpu);
    const done = ~pending;
    cpu.fp.vpr.p0 = (cpu.fp.vpr.p0 & done) | p0;
    mve_beats.finish(cpu);
    if (f.mask != 0) cpu.fp.vpr = mve.vpt.openBeats(cpu.fp.vpr, f.mask, pending);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_vcmp_fp = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_vcmp_fp.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q1 = {1, 2, 3, NaN} and q2 = {2, 2, 2, 2} as F32, low lane first; r2 = 2.0.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x7FC00000_40400000_40000000_3F800000);
    test_qreg.write(&cpu.fp.bank, 2, 0x40000000_40000000_40000000_40000000);
    cpu.regs.set(2, 0x40000000);
    return cpu;
}

test "vcmp.f32 eq, ne, ge, lt, gt and le, q1, q2" {
    const cases = [_]struct { hw2: u16, p0: u16 }{
        .{ .hw2 = 0x0F04, .p0 = 0x00F0 }, .{ .hw2 = 0x0F84, .p0 = 0xFF0F },
        .{ .hw2 = 0x1F04, .p0 = 0x0FF0 }, .{ .hw2 = 0x1F84, .p0 = 0xF00F },
        .{ .hw2 = 0x1F05, .p0 = 0x0F00 }, .{ .hw2 = 0x1F85, .p0 = 0xF0FF },
    };
    for (cases) |c| {
        var cpu = loaded();
        try test_run(&cpu, 0xEE33, c.hw2);
        try std.testing.expectEqual(c.p0, cpu.fp.vpr.p0);
    }
}

test "ordered compares signal IOC on a quiet NaN, EQ does not" {
    var cpu = loaded();
    try test_run(&cpu, 0xEE33, 0x0F04);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ioc);
    try test_run(&cpu, 0xEE33, 0x1F04);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "by scalar: vcmp.f32 eq and gt, q1, r2, and vcmp.f16 le, q1, r12" {
    var cpu = loaded();
    try test_run(&cpu, 0xEE33, 0x0F42);
    try std.testing.expectEqual(@as(u16, 0x00F0), cpu.fp.vpr.p0);
    try test_run(&cpu, 0xEE33, 0x1F62);
    try std.testing.expectEqual(@as(u16, 0x0F00), cpu.fp.vpr.p0);
    test_qreg.write(&cpu.fp.bank, 1, 0x4400_4200_4000_3C00_4400_4200_4000_3C00);
    cpu.regs.set(12, 0xFFFF4000);
    try test_run(&cpu, 0xFE33, 0x1FEC);
    try std.testing.expectEqual(@as(u16, 0x0F0F), cpu.fp.vpr.p0);
}

test "vpt.f32 ge, q1, q2 opens a one-instruction block" {
    var cpu = loaded();
    try test_run(&cpu, 0xEE73, 0x1F04);
    try std.testing.expectEqual(@as(u16, 0x0FF0), cpu.fp.vpr.p0);
    try std.testing.expect(test_vpt.inBlock(cpu.fp.vpr));
}

test "floating VPT resumed after A0 opens its remaining mask and retires ECI" {
    var cpu = loaded();
    cpu.regs.xpsr = chip_root.core.cpu.it_state.put(cpu.regs.xpsr, 0x10);
    try test_run(&cpu, 0xEE73, 0x1F04);
    try std.testing.expectEqual(@as(u4, 0b1000), cpu.fp.vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0b1000), cpu.fp.vpr.mask23);
    try std.testing.expectEqual(@as(u8, 0), chip_root.core.cpu.it_state.get(cpu.regs.xpsr));
}

test "the table routes the float compares here and the integer ones elsewhere" {
    for ([_][2]u16{ .{ 0xEE33, 0x0F04 }, .{ 0xFE33, 0x0F04 }, .{ 0xEE33, 0x1F62 }, .{ 0xEE73, 0xFFC2 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_vcmp_fp", hit.group);
    }
    const int = test_decode.decode(wide(0xFE23, 0x0F04)) orelse return error.NotClaimed;
    try std.testing.expectEqualStrings("mve_vcmp", int.group);
}

test "unclaimed: fc2 clear with fc0 set, M of Qm set, SP or PC as Rm" {
    try std.testing.expect(mve_vcmp_fp.group.decode(wide(0xEE33, 0x0F05)) == null);
    try std.testing.expect(mve_vcmp_fp.group.decode(wide(0xEE33, 0x0F62)) == null);
    try std.testing.expect(mve_vcmp_fp.group.decode(wide(0xEE33, 0x0F24)) == null);
    try std.testing.expect(mve_vcmp_fp.group.decode(wide(0xEE33, 0x0F4D)) == null);
    try std.testing.expect(mve_vcmp_fp.group.decode(wide(0xEE33, 0x0F4F)) == null);
}
