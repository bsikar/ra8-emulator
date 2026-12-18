//! MOVW (MOV T3) and MOVT (T1): a 16-bit immediate into the low half of Rd,
//! or into the high half keeping the low one. imm16 is imm4:i:imm3:imm8.
//! Neither touches the flags. Rd of SP or PC is UNPREDICTABLE and left
//! unclaimed, so the core stops rather than guess.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with i ([10]) and imm4 ([3:0]) masked out.
    pub const mask: u16 = 0xFBF0;
    pub const movw: u16 = 0xF240;
    pub const movt: u16 = 0xF2C0;
    /// hw2[15] is zero in both.
    pub const hw2_zero: u16 = 0x8000;
};

pub const group: op.Group = .{ .name = "mov_wide", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
    const rd = rdOf(instr);
    if (rd == 13 or rd == 15) return null;
    return switch (instr.hw1 & encodings.mask) {
        encodings.movw => movw,
        encodings.movt => movt,
        else => null,
    };
}

fn rdOf(instr: Instr) u4 {
    return @intCast((instr.hw2 >> 8) & 0xF);
}

pub fn imm16(instr: Instr) u16 {
    const imm4: u16 = instr.hw1 & 0xF;
    const i: u16 = (instr.hw1 >> 10) & 0x1;
    const imm3: u16 = (instr.hw2 >> 12) & 0x7;
    const imm8: u16 = instr.hw2 & 0xFF;
    return (imm4 << 12) | (i << 11) | (imm3 << 8) | imm8;
}

fn movw(cpu: *Cpu, instr: Instr) op.Error!void {
    cpu.regs.set(rdOf(instr), imm16(instr));
}

fn movt(cpu: *Cpu, instr: Instr) op.Error!void {
    const rd = rdOf(instr);
    const low = cpu.regs.get(rd) & 0xFFFF;
    cpu.regs.set(rd, (@as(u32, imm16(instr)) << 16) | low);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const mov_wide = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mov_wide.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb | 0xF000_0000 } };
}

test "imm16 assembles imm4:i:imm3:imm8" {
    try std.testing.expectEqual(@as(u16, 0xA502), mov_wide.imm16(wide(0xF24A, 0x5202)));
    try std.testing.expectEqual(@as(u16, 0x1234), mov_wide.imm16(wide(0xF241, 0x2134)));
    try std.testing.expectEqual(@as(u16, 0x0800), mov_wide.imm16(wide(0xF640, 0x0000)));
    try std.testing.expectEqual(@as(u16, 0xFFFF), mov_wide.imm16(wide(0xF64F, 0x70FF)));
}

test "movw r2, #0xa502 replaces the whole register, flags untouched" {
    var cpu = fresh();
    cpu.regs.low[2] = 0xDEAD_BEEF;
    try run(&cpu, 0xF24A, 0x5202);
    try std.testing.expectEqual(@as(u32, 0xA502), cpu.regs.low[2]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | 0xF000_0000, cpu.regs.xpsr);
}

test "movt keeps the low half" {
    var cpu = fresh();
    cpu.regs.low[1] = 0xDEAD_1234;
    try run(&cpu, 0xF2C4, 0x0101); // movt r1, #0x4001
    try std.testing.expectEqual(@as(u32, 0x4001_1234), cpu.regs.low[1]);
}

test "movw reaches r12 and lr" {
    var cpu = fresh();
    try run(&cpu, 0xF241, 0x2C34);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs.get(12));
    try run(&cpu, 0xF241, 0x2E34);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs.get(14));
}

test "SP, PC, hw2[15] set and neighbours are not claimed" {
    const misses = [_]test_Instr{
        wide(0xF241, 0x2D34), // rd = sp
        wide(0xF241, 0x2F34), // rd = pc
        wide(0xF241, 0xA134), // hw2[15] set
        wide(0xF201, 0x0134), // addw
        wide(0xF2A1, 0x0134), // subw
        .{ .address = 0, .hw1 = 0xF241, .size = 2 },
    };
    for (misses) |instr| {
        try std.testing.expect(mov_wide.group.decode(instr) == null);
    }
}
