//! 16-bit B<cond> (T1) and B (T2). Both branch relative to the PC the
//! instruction sees, its own address plus 4. Conditions 0b1110 and 0b1111 of
//! the T1 space are UDF and SVC, which are not branches.
const std = @import("std");

const cond = @import("../../cond.zig");
const Cpu = @import("../../cpu.zig").Cpu;

const chip_root = @import("../../../../root.zig");

pub const future = @import("future.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
pub const wide = @import("wide.zig");

pub const encodings = struct {
    pub const cond_mask: u16 = 0xF000;
    pub const b_cond: u16 = 0xD000;
    pub const b_mask: u16 = 0xF800;
    pub const b: u16 = 0xE000;
};

pub const group: op.Group = .{ .name = "branch", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    if (instr.hw1 & encodings.b_mask == encodings.b) return always;
    if (instr.hw1 & encodings.cond_mask != encodings.b_cond) return null;
    if ((instr.hw1 >> 9) & 0x7 == 0x7) return null; // cond 0b111x: UDF, SVC
    return conditional;
}

fn target(address: u32, offset: i32) u32 {
    return address +% 4 +% @as(u32, @bitCast(offset));
}

fn conditional(cpu: *Cpu, instr: Instr) op.Error!void {
    const c: u4 = @intCast((instr.hw1 >> 8) & 0xF);
    if (!cond.passed(c, cpu.regs.xpsr)) return;
    const imm8: i8 = @bitCast(@as(u8, @truncate(instr.hw1)));
    cpu.regs.pc = target(instr.address, @as(i32, imm8) * 2);
}

fn always(cpu: *Cpu, instr: Instr) op.Error!void {
    const imm11: i11 = @bitCast(@as(u11, @truncate(instr.hw1)));
    cpu.regs.pc = target(instr.address, @as(i32, imm11) * 2);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const flags = chip_root.core.cpu.flags;

const branch = @This();

fn run(cpu: *test_Cpu, address: u32, hw1: u16) !void {
    const instr: test_Instr = .{ .address = address, .hw1 = hw1, .size = 2 };
    const exec = branch.group.decode(instr) orelse return error.NotClaimed;
    cpu.regs.pc = address + 2; // as Cpu.step leaves it before exec
    try exec(cpu, instr);
}

fn fresh(apsr: u32) test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb | apsr } };
}

test "bcc taken goes forward from address + 4" {
    var cpu = fresh(0);
    try run(&cpu, 0x020c0028, 0xD318); // bcc +0x30
    try std.testing.expectEqual(@as(u32, 0x020c005c), cpu.regs.pc);
}

test "bcc not taken falls through" {
    var cpu = fresh(flags.bits.c);
    try run(&cpu, 0x020c0028, 0xD318);
    try std.testing.expectEqual(@as(u32, 0x020c002a), cpu.regs.pc);
}

test "bne backwards with a negative imm8" {
    var cpu = fresh(0);
    try run(&cpu, 0x1000, 0xD1FE); // bne . (offset -4)
    try std.testing.expectEqual(@as(u32, 0x1000), cpu.regs.pc);
}

test "b reaches both ends of imm11" {
    var cpu = fresh(0);
    try run(&cpu, 0x1000, 0xE3FF); // +2046
    try std.testing.expectEqual(@as(u32, 0x1000 + 4 + 2046), cpu.regs.pc);
    try run(&cpu, 0x1000, 0xE400); // -2048
    try std.testing.expectEqual(@as(u32, 0x1000 + 4 - 2048), cpu.regs.pc);
}

test "UDF, SVC and neighbours are not claimed" {
    for ([_]u16{ 0xDE00, 0xDF01, 0xE800, 0xC000, 0xF000 }) |hw1| {
        try std.testing.expect(branch.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}
