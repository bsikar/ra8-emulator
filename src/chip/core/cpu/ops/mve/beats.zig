//! The CPU side of beat-wise MVE execution (RA8EMU-107): mve/beats.zig
//! applied to the core's VPR and the IT byte in its xPSR.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const it_state = @import("../../it_state.zig");
const mve = @import("../../mve/all.zig");

const chip_root = @import("../../../../root.zig");

fn itOf(cpu: *const Cpu) u8 {
    return it_state.get(cpu.regs.xpsr);
}

/// The byte lanes this instruction writes: VPT, ECI and, on the last
/// iteration of a tail-predicated loop, the elements LR has left
/// (RA8EMU-236).
pub fn mask(cpu: *const Cpu) u16 {
    const tail = mve.tail.mask(cpu.fp.fpscr.ltpsize, cpu.regs.lr);
    return mve.beats.mask(cpu.fp.vpr, itOf(cpu)) & tail;
}

/// The byte lanes of the beats ECI leaves to run.
pub fn pending(cpu: *const Cpu) u16 {
    return mve.beats.pending(itOf(cpu));
}

/// Writes Qd, keeping the lanes of beats ECI says already ran.
pub fn keep(cpu: *Cpu, qd: u3, value: u128) void {
    const old = mve.qreg.read(&cpu.fp.bank, qd);
    mve.qreg.write(&cpu.fp.bank, qd, mve.predicate.merge(old, value, pending(cpu)));
}

/// Retires the instruction: VPT advances over the beats that ran and
/// ECI moves on.
pub fn finish(cpu: *Cpu) void {
    const r = mve.beats.retire(cpu.fp.vpr, itOf(cpu));
    cpu.fp.vpr = r.vpr;
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, r.it);
}

/// Retires an instruction that is not predicated (VLD2/VLD4): only ECI
/// moves on.
pub fn finishEci(cpu: *Cpu) void {
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, mve.eci.next(itOf(cpu)));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const Instr = chip_root.core.cpu.instr.Instr;

const ops = chip_root.core.cpu.ops;

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_it_state = chip_root.core.cpu.it_state;

fn wide(hw1: u16, hw2: u16) Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(group: anytype, cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn withEci(it: u8) test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.xpsr = test_it_state.put(0, it);
    test_qreg.write(&cpu.fp.bank, 0, 0xAAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA);
    test_qreg.write(&cpu.fp.bank, 1, 0x0000_0004_0000_0003_0000_0002_0000_0001);
    test_qreg.write(&cpu.fp.bank, 2, 0x0000_0010_0000_0010_0000_0010_0000_0010);
    return cpu;
}

test "vadd.i32 resumed after A0 and A1 writes only beats 2 and 3" {
    var cpu = withEci(0x20);
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_AAAA_AAAA_AAAA_AAAA), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u8, 0), test_it_state.get(cpu.regs.xpsr));
}

test "B0 done carries over as A0 of the next instruction" {
    var cpu = withEci(0x50);
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u8, 0x10), test_it_state.get(cpu.regs.xpsr));
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_0000_0012_AAAA_AAAA), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u8, 0), test_it_state.get(cpu.regs.xpsr));
}

test "an open IT block is not ECI: every beat runs and IT is left alone" {
    var cpu = withEci(0x28);
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_0000_0012_0000_0011), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u8, 0x28), test_it_state.get(cpu.regs.xpsr));
}

test "vpnot resumed after A0 keeps beat 0 of P0" {
    var cpu = withEci(0x10);
    cpu.fp.vpr.p0 = 0x00F0;
    try run(ops.mve.vpred.group, &cpu, 0xFE31, 0x0F4D);
    try std.testing.expectEqual(@as(u16, 0xFF00), cpu.fp.vpr.p0);
}

test "the last tail-predicated iteration writes only the elements LR has left" {
    var cpu = withEci(0);
    cpu.fp.fpscr.ltpsize = 2;
    cpu.regs.lr = 3;
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0xAAAA_AAAA_0000_0013_0000_0012_0000_0011), test_qreg.read(&cpu.fp.bank, 0));
}

test "a tail-predicated iteration before the last writes every lane" {
    var cpu = withEci(0);
    cpu.fp.fpscr.ltpsize = 2;
    cpu.regs.lr = 5;
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_0000_0012_0000_0011), test_qreg.read(&cpu.fp.bank, 0));
}

test "outside a tail-predicated loop LR does not mask anything" {
    var cpu = withEci(0);
    cpu.regs.lr = 1;
    try run(ops.mve.int.group, &cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_0000_0012_0000_0011), test_qreg.read(&cpu.fp.bank, 0));
}

test "tail predication and VCTP combine: VCTP.8 with LR 2 of 32-bit elements" {
    var cpu = withEci(0);
    cpu.fp.fpscr.ltpsize = 2;
    cpu.regs.lr = 2;
    cpu.regs.set(0, 16);
    try run(ops.mve.vctp.group, &cpu, 0xF000, 0xE801);
    try std.testing.expectEqual(@as(u16, 0x00FF), cpu.fp.vpr.p0);
}
