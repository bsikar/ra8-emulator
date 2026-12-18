//! LSL, LSR, ASR and ROR by a register, 32-bit (T2): Rd = Rn shifted by the
//! bottom byte of Rm. With S set they write N, Z and C (C only when the
//! amount is non-zero, as Shift_C leaves it otherwise).
//!
//! SP or PC in any register field is UNPREDICTABLE and left unclaimed.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const flags = @import("../../flags.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const shift = @import("../../shift.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1[15:7] = 0b111110100, then type, S and Rn.
    pub const hw1_mask: u16 = 0xFF80;
    pub const hw1_space: u16 = 0xFA00;
    /// hw2 = 0b1111 Rd 0b0000 Rm.
    pub const hw2_mask: u16 = 0xF0F0;
    pub const hw2_space: u16 = 0xF000;
};

pub const group: op.Group = .{ .name = "shift_reg", .decode = decode };

pub const Fields = struct {
    kind: shift.Kind,
    s: bool,
    rn: u4,
    rd: u4,
    rm: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1_space) return null;
        if (instr.hw2 & encodings.hw2_mask != encodings.hw2_space) return null;
        return .{
            .kind = @fromBackingInt(@intCast((instr.hw1 >> 5) & 0x3)),
            .s = instr.hw1 & 0x10 != 0,
            .rn = @intCast(instr.hw1 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rn) or spOrPc(f.rm)) return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const amount = cpu.regs.get(f.rm) & 0xFF;
    const out = shift.shiftC(cpu.regs.get(f.rn), f.kind, amount, flags.carry(&cpu.regs));
    cpu.regs.set(f.rd, out.result);
    if (f.s) flags.setNZC(&cpu.regs, out.result, out.carry);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const test_flags = chip_root.core.cpu.flags;

const shift_reg = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const t_exec = shift_reg.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(cpu, wide(hw1, hw2));
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "lsl.w r3, r2, r3 is the threadx_blink encoding and keeps the flags" {
    var cpu = fresh();
    cpu.regs.low[2] = 1;
    cpu.regs.low[3] = 0x0000_0105; // only the bottom byte counts: 5
    try run(&cpu, 0xFA02, 0xF303);
    try std.testing.expectEqual(@as(u32, 32), cpu.regs.low[3]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb, cpu.regs.xpsr);
}

test "lsrs.w by 32 clears the result and moves bit 31 into C" {
    var cpu = fresh();
    cpu.regs.low[1] = 0x8000_0000;
    cpu.regs.low[2] = 32;
    try run(&cpu, 0xFA31, 0xF002); // lsrs.w r0, r1, r2
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0]);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.z != 0);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.c != 0);
}

test "asr.w and ror.w by a register" {
    var cpu = fresh();
    cpu.regs.low[1] = 0x8000_0000;
    cpu.regs.low[2] = 4;
    try run(&cpu, 0xFA41, 0xF002); // asr.w r0, r1, r2
    try std.testing.expectEqual(@as(u32, 0xF800_0000), cpu.regs.low[0]);
    cpu.regs.low[1] = 0x0000_00F1;
    try run(&cpu, 0xFA61, 0xF002); // ror.w r0, r1, r2
    try std.testing.expectEqual(@as(u32, 0x1000_000F), cpu.regs.low[0]);
}

test "movs with a zero amount keeps C" {
    var cpu = fresh();
    cpu.regs.xpsr |= test_flags.bits.c;
    cpu.regs.low[1] = 5;
    cpu.regs.low[2] = 0x100;
    try run(&cpu, 0xFA11, 0xF002); // lsls.w r0, r1, r2 by 0
    try std.testing.expectEqual(@as(u32, 5), cpu.regs.low[0]);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.c != 0);
}

test "SP or PC fields and the extend space stay unclaimed" {
    try std.testing.expect(shift_reg.group.decode(wide(0xFA02, 0xFD03)) == null);
    try std.testing.expect(shift_reg.group.decode(wide(0xFA0D, 0xF303)) == null);
    try std.testing.expect(shift_reg.group.decode(wide(0xFA02, 0xF30F)) == null);
    try std.testing.expect(shift_reg.group.decode(wide(0xFA0F, 0xF083)) == null); // SXTH.W
}
