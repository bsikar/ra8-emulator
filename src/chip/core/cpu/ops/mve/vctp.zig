//! VCTP (RA8EMU-236): create a tail predicate. P0 gets the first Rn
//! elements of the given size set, ANDed with the predicate in force, over
//! the beats this instruction runs; VPT then advances like any MVE
//! instruction. The arithmetic is mve/tail.zig's vctp.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");
const tail = @import("../../mve/all.zig").tail;

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// 0xF0sn 0xE801: s the element size, n Rn.
    pub const first_mask: u16 = 0xFFC0;
    pub const first: u16 = 0xF000;
    pub const second: u16 = 0xE801;
    pub const size_shift: u4 = 4;
    pub const rn_mask: u16 = 0x000F;
    pub const sp: u4 = 13;
    pub const pc: u4 = 15;
};

pub const Fields = struct { size: u2, rn: u4 };

pub const group: op.Group = .{ .name = "mve_vctp", .decode = decode, .oracle = false };

/// The decoded VCTP, or null when this group does not claim it. SP and PC
/// as Rn are UNPREDICTABLE and refused.
pub fn fields(instr: Instr) ?Fields {
    const e = encodings;
    if (instr.size != 4 or instr.hw2 != e.second) return null;
    if (instr.hw1 & e.first_mask != e.first) return null;
    const rn: u4 = @truncate(instr.hw1 & e.rn_mask);
    if (rn == e.sp or rn == e.pc) return null;
    return .{ .size = @truncate(instr.hw1 >> e.size_shift), .rn = rn };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const rn = cpu.regs.get(f.rn);
    cpu.fp.vpr = tail.vctp(cpu.fp.vpr, f.size, rn, mve_beats.mask(cpu), mve_beats.pending(cpu));
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_vctp = @This();

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = test_vctp.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

test "the fields of vctp.8 r0, .16 r3, .32 r12 and .64 r1" {
    try std.testing.expectEqual(test_vctp.Fields{ .size = 0, .rn = 0 }, test_vctp.fields(wide(0xF000, 0xE801)).?);
    try std.testing.expectEqual(test_vctp.Fields{ .size = 1, .rn = 3 }, test_vctp.fields(wide(0xF013, 0xE801)).?);
    try std.testing.expectEqual(test_vctp.Fields{ .size = 2, .rn = 12 }, test_vctp.fields(wide(0xF02C, 0xE801)).?);
    try std.testing.expectEqual(test_vctp.Fields{ .size = 3, .rn = 1 }, test_vctp.fields(wide(0xF031, 0xE801)).?);
}

test "outside a block VCTP sets the first Rn elements" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.vpr.p0 = 0xAAAA;
    cpu.regs.set(12, 3);
    try run(&cpu, 0xF02C, 0xE801);
    try std.testing.expectEqual(@as(u16, 0x0FFF), cpu.fp.vpr.p0);
    cpu.regs.set(1, 1);
    try run(&cpu, 0xF031, 0xE801);
    try std.testing.expectEqual(@as(u16, 0x00FF), cpu.fp.vpr.p0);
    cpu.regs.set(3, 100);
    try run(&cpu, 0xF013, 0xE801);
    try std.testing.expectEqual(@as(u16, 0xFFFF), cpu.fp.vpr.p0);
    cpu.regs.set(0, 0);
    try run(&cpu, 0xF000, 0xE801);
    try std.testing.expectEqual(@as(u16, 0x0000), cpu.fp.vpr.p0);
}

test "inside a block VCTP ANDs with the predicate and advances" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x00FF }, 0b1000);
    cpu.regs.set(12, 3);
    try run(&cpu, 0xF02C, 0xE801);
    try std.testing.expectEqual(@as(u16, 0x00FF), cpu.fp.vpr.p0);
    try std.testing.expect(!vpt.inBlock(cpu.fp.vpr));
}

test "SP and PC as Rn are not claimed" {
    try std.testing.expect(test_vctp.fields(wide(0xF02D, 0xE801)) == null);
    try std.testing.expect(test_vctp.fields(wide(0xF02F, 0xE801)) == null);
}

test "the table routes VCTP here" {
    for ([_]u16{ 0xF000, 0xF013, 0xF02C, 0xF031 }) |hw1| {
        const hit = test_decode.decode(wide(hw1, 0xE801)) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_vctp", hit.group);
    }
}
