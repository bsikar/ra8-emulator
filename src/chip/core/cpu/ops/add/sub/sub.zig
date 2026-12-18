//! 16-bit ADD and SUB with a register or a 3-bit immediate (T1), and MOV,
//! CMP, ADD and SUB with an 8-bit immediate (T1/T1/T2/T2). CMP always sets
//! the flags; the rest set them only outside an IT block. MOV sets N and Z
//! and leaves C and V.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const flags = @import("../../../flags.zig");
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const wide = @import("wide.zig");

pub const encodings = struct {
    pub const three_mask: u16 = 0xFE00;
    pub const add_reg: u16 = 0x1800;
    pub const sub_reg: u16 = 0x1A00;
    pub const add_imm3: u16 = 0x1C00;
    pub const sub_imm3: u16 = 0x1E00;
    pub const imm8_mask: u16 = 0xF800;
    pub const mov_imm8: u16 = 0x2000;
    pub const cmp_imm8: u16 = 0x2800;
    pub const add_imm8: u16 = 0x3000;
    pub const sub_imm8: u16 = 0x3800;
};

pub const group: op.Group = .{ .name = "add_sub", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    const e = encodings;
    switch (instr.hw1 & e.three_mask) {
        e.add_reg, e.sub_reg, e.add_imm3, e.sub_imm3 => return threeOperand,
        else => {},
    }
    return switch (instr.hw1 & e.imm8_mask) {
        e.mov_imm8 => movImm8,
        e.cmp_imm8 => cmpImm8,
        e.add_imm8, e.sub_imm8 => arithImm8,
        else => null,
    };
}

/// Rn + y, or Rn - y as Rn + NOT(y) + 1.
fn addOrSub(x: u32, y: u32, subtract: bool) flags.Sum {
    return if (subtract) flags.addWithCarry(x, ~y, true) else flags.addWithCarry(x, y, false);
}

fn threeOperand(cpu: *Cpu, instr: Instr) op.Error!void {
    const hw1 = instr.hw1;
    const field: u32 = (hw1 >> 6) & 0x7;
    const y = if (hw1 & 0x0400 != 0) field else cpu.regs.get(@intCast(field));
    const rn: u4 = @intCast((hw1 >> 3) & 0x7);
    const sum = addOrSub(cpu.regs.get(rn), y, hw1 & 0x0200 != 0);
    cpu.regs.set(@intCast(hw1 & 0x7), sum.result);
    if (!flags.inItBlock(&cpu.regs)) flags.setNZCV(&cpu.regs, sum);
}

fn rdn(hw1: u16) u4 {
    return @intCast((hw1 >> 8) & 0x7);
}

fn movImm8(cpu: *Cpu, instr: Instr) op.Error!void {
    const value: u32 = instr.hw1 & 0xFF;
    cpu.regs.set(rdn(instr.hw1), value);
    if (!flags.inItBlock(&cpu.regs)) flags.setNZ(&cpu.regs, value);
}

fn cmpImm8(cpu: *Cpu, instr: Instr) op.Error!void {
    flags.setNZCV(&cpu.regs, addOrSub(cpu.regs.get(rdn(instr.hw1)), instr.hw1 & 0xFF, true));
}

fn arithImm8(cpu: *Cpu, instr: Instr) op.Error!void {
    const rd = rdn(instr.hw1);
    const sum = addOrSub(cpu.regs.get(rd), instr.hw1 & 0xFF, instr.hw1 & 0x0800 != 0);
    cpu.regs.set(rd, sum.result);
    if (!flags.inItBlock(&cpu.regs)) flags.setNZCV(&cpu.regs, sum);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_regs = chip_root.core.cpu.regs;

const test_flags = chip_root.core.cpu.flags;

const add_sub = @This();

const thumb = test_regs.xpsr_bits.thumb;

fn run(cpu: *test_Cpu, hw1: u16) !void {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = hw1, .size = 2 };
    const exec = add_sub.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = thumb } };
}

test "adds r0, r1, r2 carries and zeroes" {
    var cpu = fresh();
    cpu.regs.low[1] = 0xFFFF_FFFF;
    cpu.regs.low[2] = 1;
    try run(&cpu, 0x1888);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0]);
    try std.testing.expectEqual(thumb | test_flags.bits.z | test_flags.bits.c, cpu.regs.xpsr);
}

test "subs r3, r4, #1 borrows below zero" {
    var cpu = fresh();
    try run(&cpu, 0x1E63);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[3]);
    try std.testing.expectEqual(thumb | test_flags.bits.n, cpu.regs.xpsr);
}

test "subs r0, r1, r2 overflows from most negative" {
    var cpu = fresh();
    cpu.regs.low[1] = 0x8000_0000;
    cpu.regs.low[2] = 1;
    try run(&cpu, 0x1A88);
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), cpu.regs.low[0]);
    try std.testing.expectEqual(thumb | test_flags.bits.c | test_flags.bits.v, cpu.regs.xpsr);
}

test "movs r5, #0 sets Z and keeps C and V" {
    var cpu = fresh();
    cpu.regs.xpsr |= test_flags.bits.c | test_flags.bits.v;
    cpu.regs.low[5] = 9;
    try run(&cpu, 0x2500);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[5]);
    try std.testing.expectEqual(thumb | test_flags.bits.z | test_flags.bits.c | test_flags.bits.v, cpu.regs.xpsr);
}

test "cmp r2, #7 sets flags and leaves r2" {
    var cpu = fresh();
    cpu.regs.low[2] = 7;
    try run(&cpu, 0x2A07);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.low[2]);
    try std.testing.expectEqual(thumb | test_flags.bits.z | test_flags.bits.c, cpu.regs.xpsr);
}

test "cmp sets flags even inside an IT block, adds does not" {
    var cpu = fresh();
    const it: u32 = 1 << 12;
    cpu.regs.xpsr |= it;
    cpu.regs.low[2] = 3;
    try run(&cpu, 0x2A07); // cmp r2, #7
    try std.testing.expectEqual(thumb | it | test_flags.bits.n, cpu.regs.xpsr);
    cpu.regs.xpsr = thumb | it;
    try run(&cpu, 0x3201); // adds r2, #1
    try std.testing.expectEqual(@as(u32, 4), cpu.regs.low[2]);
    try std.testing.expectEqual(thumb | it, cpu.regs.xpsr);
}

test "adds and subs #imm8 update Rdn" {
    var cpu = fresh();
    cpu.regs.low[6] = 0x10;
    try run(&cpu, 0x36F0); // adds r6, #0xf0
    try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.low[6]);
    try run(&cpu, 0x3EFF); // subs r6, #0xff
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[6]);
    try std.testing.expectEqual(thumb | test_flags.bits.c, cpu.regs.xpsr);
}

test "shifts and other encodings are not claimed" {
    for ([_]u16{ 0x0048, 0x0808, 0x1000, 0x4000, 0x428B }) |hw1| {
        try std.testing.expect(add_sub.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}
