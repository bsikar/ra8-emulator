//! CPS (T1): CPSIE and CPSID on PRIMASK (I) and FAULTMASK (F).
//!
//! Only privileged code changes either mask; unprivileged Thread mode runs
//! it as a NOP. FAULTMASK is not raised from NMI or HardFault, whose
//! priority is already -2 or -1. An encoding with neither I nor F, or with
//! the should-be-zero bit 3 set, is left unclaimed.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const regs = @import("../regs.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with im ([4]), I ([1]) and F ([0]) masked out.
    pub const mask: u16 = 0xFFE8;
    pub const cps: u16 = 0xB660;
    pub const disable: u16 = 1 << 4;
    pub const i: u16 = 1 << 1;
    pub const f: u16 = 1 << 0;
};

pub const exceptions = struct {
    pub const nmi: u32 = 2;
    pub const hard_fault: u32 = 3;
};

pub const group: op.Group = .{ .name = "cps", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.cps) return null;
    if (instr.hw1 & (encodings.i | encodings.f) == 0) return null;
    return exec;
}

pub fn privileged(file: *const regs.Regs) bool {
    return file.handlerMode() or file.control & regs.control_bits.npriv == 0;
}

fn mayRaiseFaultmask(file: *const regs.Regs) bool {
    const exception = file.xpsr & regs.xpsr_bits.ipsr;
    return exception != exceptions.nmi and exception != exceptions.hard_fault;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const file = &cpu.regs;
    if (!privileged(file)) return;
    const disable = instr.hw1 & encodings.disable != 0;
    if (instr.hw1 & encodings.i != 0) file.primask = @intFromBool(disable);
    if (instr.hw1 & encodings.f != 0) {
        if (!disable) file.faultmask = 0 else if (mayRaiseFaultmask(file)) file.faultmask = 1;
    }
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const test_cps = @This();

fn narrow(hw1: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = 0, .size = 2 };
}

fn run(cpu: *test_Cpu, hw1: u16) !void {
    const t_exec = test_cps.group.decode(narrow(hw1)) orelse return error.NotClaimed;
    try t_exec(cpu, narrow(hw1));
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "cpsid i and cpsie i set and clear PRIMASK" {
    var cpu = fresh();
    try run(&cpu, 0xB672);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.primask);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.faultmask);
    try run(&cpu, 0xB662);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.primask);
}

test "cpsid f and cpsie f set and clear FAULTMASK" {
    var cpu = fresh();
    try run(&cpu, 0xB671);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.faultmask);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.primask);
    try run(&cpu, 0xB661);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.faultmask);
}

test "unprivileged thread mode leaves both masks alone" {
    var cpu = fresh();
    cpu.regs.control = test_regs.control_bits.npriv;
    try run(&cpu, 0xB673);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.primask);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.faultmask);
}

test "handler mode is privileged even with nPRIV set" {
    var cpu = fresh();
    cpu.regs.control = test_regs.control_bits.npriv;
    cpu.regs.xpsr |= 15;
    try run(&cpu, 0xB672);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.primask);
}

test "HardFault does not raise FAULTMASK but still sets PRIMASK" {
    var cpu = fresh();
    cpu.regs.xpsr |= test_cps.exceptions.hard_fault;
    try run(&cpu, 0xB673);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.primask);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.faultmask);
}

test "no I or F, or bit 3 set, is not claimed" {
    try std.testing.expect(test_cps.group.decode(narrow(0xB670)) == null);
    try std.testing.expect(test_cps.group.decode(narrow(0xB67A)) == null);
    try std.testing.expect(test_cps.group.decode(narrow(0xB650)) == null);
}
