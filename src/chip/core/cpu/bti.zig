//! EPSR.B tracking for Armv8.1-M branch target identification.
const std = @import("std");

const Instr = @import("instr.zig").Instr;
const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

pub const bit: u32 = 1 << 21;

/// BTI is selected independently for privileged and unprivileged execution.
pub fn enabled(r: *const regs.Regs, implements_bti: bool) bool {
    if (!implements_bti) return false;
    const unprivileged = !r.handlerMode() and r.control & regs.control_bits.npriv != 0;
    const control_bit = if (unprivileged) regs.control_bits.ubti_en else regs.control_bits.bti_en;
    return r.control & control_bit != 0;
}

/// A branch through a non-LR register requires a landing pad when enabled.
pub fn setForBranch(r: *regs.Regs, target_register: u4, implements_bti: bool) void {
    if (target_register != 14) setForAddress(r, implements_bti);
}

/// A load into PC sets the branch target flag when BTI is enabled.
pub fn setForAddress(r: *regs.Regs, implements_bti: bool) void {
    if (enabled(r, implements_bti)) r.xpsr |= bit;
}

/// BLX is a BTI setting instruction regardless of its source register.
pub fn setForCall(r: *regs.Regs, implements_bti: bool) void {
    if (enabled(r, implements_bti)) r.xpsr |= bit;
}

/// BTI and PACBTI are the landing pads a checked indirect branch may reach.
pub fn clearing(instr: Instr) bool {
    return instr.size == 4 and instr.hw1 == 0xF3AF and (instr.hw2 == 0x800F or instr.hw2 == 0x800D);
}

/// BKPT ignores EPSR.B; other executed instructions fault while it is set.
pub fn allowed(instr: Instr) bool {
    return clearing(instr) or (instr.size == 2 and instr.hw1 & 0xFF00 == 0xBE00);
}

const test_regs = chip_root.core.cpu.regs;

const memmap = chip_root.core.memmap;

const Cpu = chip_root.core.cpu.cpu.Cpu;

const enabled_faults: u32 = 1 << 18;

const invstate: u32 = 1 << 17;

fn branchToTarget(ram: *fixture.Ram, target: u32) !Cpu {
    ram.putWord(memmap.scb.shcsr, enabled_faults);
    ram.putWord(fixture.base + 3 * 4, fixture.handler | 1);
    ram.putWord(fixture.base + 6 * 4, fixture.handler | 1);
    ram.putHalf(fixture.code, 0x4700); // bx r0
    ram.putHalf(fixture.code + 2, 0xBF00);
    var cpu = try fixture.boot(ram);
    cpu.regs.low[0] = target | 1;
    cpu.regs.control |= test_regs.control_bits.bti_en;
    return cpu;
}

fn putBti(ram: *fixture.Ram, target: u32) void {
    ram.putHalf(target, 0xF3AF);
    ram.putHalf(target + 2, 0x800F);
}

test "BTI enabled accepts an indirect branch to a BTI landing pad" {
    var ram: fixture.Ram = .{};
    const target = fixture.code + 8;
    putBti(&ram, target);
    var cpu = try branchToTarget(&ram, target);

    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expect(cpu.regs.xpsr & test_regs.xpsr_bits.bti != 0);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & test_regs.xpsr_bits.bti);
    try std.testing.expectEqual(target + 4, cpu.regs.pc);
}

test "BTI enabled raises INVSTATE after an indirect branch to a non-BTI target" {
    var ram: fixture.Ram = .{};
    const target = fixture.code + 8;
    ram.putHalf(target, 0xBF00);
    var cpu = try branchToTarget(&ram, target);

    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(invstate, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & test_regs.xpsr_bits.bti);
}

test "BTI disabled does not require a landing pad on an indirect branch" {
    var ram: fixture.Ram = .{};
    const target = fixture.code + 8;
    ram.putHalf(target, 0xBF00);
    var cpu = try branchToTarget(&ram, target);
    cpu.regs.control &= ~test_regs.control_bits.bti_en;

    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(target + 2, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & test_regs.xpsr_bits.bti);
}

test "PACBTI is a landing pad and clears EPSR.B" {
    var ram: fixture.Ram = .{};
    const target = fixture.code + 8;
    ram.putHalf(target, 0xF3AF);
    ram.putHalf(target + 2, 0x800D); // pacbti r12, lr, sp
    var cpu = try branchToTarget(&ram, target);

    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(target + 4, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & test_regs.xpsr_bits.bti);
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr));
}

test "BTI runs as a NOP on the M33 profile" {
    var ram: fixture.Ram = .{};
    putBti(&ram, fixture.code);
    var cpu = try fixture.boot(&ram);
    cpu.profile = chip_root.core.cpu.decode.profile.Profile.m33;

    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr));
}

test "BTI enable is selected from the active security and privilege CONTROL bank" {
    const State = chip_root.core.banked.State;
    const states = [_]State{ .secure, .non_secure };
    for (states) |state| {
        for ([_]bool{ true, false }) |privileged| {
            var ram: fixture.Ram = .{};
            const target = fixture.code + 8;
            ram.putHalf(target, 0xBF00);
            var cpu = try branchToTarget(&ram, target);
            cpu.regs.control = 0;
            if (state == .non_secure) cpu.banked.switchTo(&cpu.regs, state);
            const t_bit = if (privileged) test_regs.control_bits.bti_en else test_regs.control_bits.ubti_en;
            cpu.regs.control = t_bit | (if (privileged) 0 else test_regs.control_bits.npriv);

            try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
            try std.testing.expect(cpu.regs.xpsr & test_regs.xpsr_bits.bti != 0);
        }
    }
}

test "M33 profile ignores BTI CONTROL enables and never checks EPSR.B" {
    var ram: fixture.Ram = .{};
    const target = fixture.code + 8;
    ram.putHalf(target, 0xBF00);
    var cpu = try branchToTarget(&ram, target);
    cpu.profile = chip_root.core.cpu.decode.profile.Profile.m33;
    cpu.regs.control = test_regs.control_bits.bti_en;
    cpu.regs.xpsr |= test_regs.xpsr_bits.bti;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr) & invstate);
    try std.testing.expectEqual(test_regs.xpsr_bits.bti, cpu.regs.xpsr & test_regs.xpsr_bits.bti);
}

test "Cortex-M55 ignores BTI on indirect branches even when CONTROL.BTI_EN bit is set" {
    var ram: fixture.Ram = .{};
    const target: u32 = fixture.code + 8;
    ram.putHalf(target, 0xBF00); // NOP landing without BTI
    ram.putHalf(target + 2, 0xBF00); // NOP
    var cpu = try branchToTarget(&ram, target);
    cpu.profile = chip_root.core.cpu.decode.profile.Profile.m55;
    cpu.regs.control |= test_regs.control_bits.bti_en;
    cpu.regs.xpsr &= ~test_regs.xpsr_bits.bti;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step()); // BX R0
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & test_regs.xpsr_bits.bti);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step()); // NOP without BTI fault
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr) & invstate);
    try std.testing.expectEqual(target + 2, cpu.regs.pc);
}
