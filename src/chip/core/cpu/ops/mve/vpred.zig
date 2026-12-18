//! MVE VPNOT and VPSEL (T1), the two instructions that work on P0 itself
//! (RA8EMU-25). Encodings per LLVM's assembler: VPNOT is exactly
//! 0xFE31 0x0F4D (VPST's space with a zero mask); VPSEL is hw1 1111 1110
//! 0 D 11 Qn 1 and hw2 Qd 0 1111 0 N 0 M 0 Qm 1. Following QEMU's helpers:
//! VPNOT writes P0 as NOT P0 ANDed with the element mask (the VCMP rule),
//! and VPSEL picks each byte from Qn where P0 is set and from Qm where it
//! is clear, reading raw P0 rather than the element mask. Both then advance
//! the VPT block.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const group: op.Group = .{ .name = "mve_vpred", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const vpnot_hw1: u16 = 0xFE31;
    pub const vpnot_hw2: u16 = 0x0F4D;
    /// VPSEL with D, Qn, Qd, N, M and Qm masked out.
    pub const vpsel_hw1_mask: u16 = 0xFFF1;
    pub const vpsel_hw1: u16 = 0xFE31;
    pub const vpsel_hw2_mask: u16 = 0x1FF1;
    pub const vpsel_hw2: u16 = 0x0F01;
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    const e = encodings;
    if (instr.hw1 == e.vpnot_hw1 and instr.hw2 == e.vpnot_hw2) return vpnot;
    if (instr.hw1 & e.vpsel_hw1_mask == e.vpsel_hw1 and instr.hw2 & e.vpsel_hw2_mask == e.vpsel_hw2) return vpsel;
    return null;
}

fn vpnot(cpu: *Cpu, _: Instr) op.Error!void {
    const done = ~mve_beats.pending(cpu);
    cpu.fp.vpr.p0 = (cpu.fp.vpr.p0 & done) | (~cpu.fp.vpr.p0 & mve_beats.mask(cpu));
    mve_beats.finish(cpu);
}

fn vpsel(cpu: *Cpu, instr: Instr) op.Error!void {
    const qd: u3 = @intCast(instr.hw2 >> 13);
    const n = mve.qreg.read(&cpu.fp.bank, @intCast(instr.hw1 >> 1 & 7));
    const m = mve.qreg.read(&cpu.fp.bank, @intCast(instr.hw2 >> 1 & 7));
    mve_beats.keep(cpu, qd, mve.predicate.merge(m, n, cpu.fp.vpr.p0));
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const vpred = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = vpred.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "vpnot outside a block inverts every P0 bit" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.vpr.p0 = 0x0F0F;
    try run(&cpu, 0xFE31, 0x0F4D);
    try std.testing.expectEqual(@as(u16, 0xF0F0), cpu.fp.vpr.p0);
}

test "vpnot inside a block clears the bytes it masks off and advances" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x00FF }, 0b1000);
    try run(&cpu, 0xFE31, 0x0F4D);
    try std.testing.expectEqual(@as(u16, 0x0000), cpu.fp.vpr.p0);
    try std.testing.expect(!vpt.inBlock(cpu.fp.vpr));
}

test "vpsel q0, q1, q2 takes Qn where P0 is set and Qm elsewhere" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x1111_1111);
    test_qreg.write(&cpu.fp.bank, 2, 0x2222_2222);
    cpu.fp.vpr.p0 = 0x0005;
    try run(&cpu, 0xFE33, 0x0F05);
    try std.testing.expectEqual(@as(u128, 0x2211_2211), test_qreg.read(&cpu.fp.bank, 0));
}

test "vpsel q7, q0, q0 and q0, q7, q0 read the register fields" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0xAB);
    try run(&cpu, 0xFE31, 0xEF01);
    try std.testing.expectEqual(@as(u128, 0xAB), test_qreg.read(&cpu.fp.bank, 7));
    test_qreg.write(&cpu.fp.bank, 7, 0xCD);
    cpu.fp.vpr.p0 = 0xFFFF;
    try run(&cpu, 0xFE3F, 0x0F01);
    try std.testing.expectEqual(@as(u128, 0xCD), test_qreg.read(&cpu.fp.bank, 0));
}

test "the table routes VPNOT and VPSEL here" {
    for ([_][2]u16{ .{ 0xFE31, 0x0F4D }, .{ 0xFE33, 0x0F05 }, .{ 0xFE3F, 0x0F01 }, .{ 0xFE31, 0x0F0F } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_vpred", hit.group);
    }
}

test "unclaimed: VPST, Q8+ operands, VCMP space" {
    try std.testing.expect(vpred.group.decode(wide(0xFE71, 0x0F4D)) == null);
    try std.testing.expect(vpred.group.decode(wide(0xFE73, 0x0F05)) == null);
    try std.testing.expect(vpred.group.decode(wide(0xFE33, 0x0F25)) == null);
    try std.testing.expect(vpred.group.decode(wide(0xFE21, 0x0F02)) == null);
}
