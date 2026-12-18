//! VPST (T1): opens a VPT block by writing its mask into VPR.MASK01 and
//! MASK23 (src/chip/core/cpu/mve/vpt.zig). hw1 is 1111 1110 0 M 11 0001 and
//! hw2 is mask[2:0] 0 1111 0100 1101, with M as mask[3]. A zero mask is a
//! different encoding and stays unclaimed. Each predicated MVE instruction
//! advances the block itself when it retires.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");
const vpt = @import("../../mve/vpt.zig");

const chip_root = @import("../../../../root.zig");

pub const group: op.Group = .{ .name = "mve_vpst", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with M (bit 6) masked out.
    pub const vpst_hw1: u16 = 0xFE31;
    /// hw2 with mask[2:0] (bits 15:13) masked out.
    pub const vpst_hw2: u16 = 0x0F4D;
};

/// The 4-bit block mask, M:hw2[15:13].
pub fn mask(instr: Instr) u4 {
    return @intCast((instr.hw1 >> 6 & 1) << 3 | instr.hw2 >> 13);
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & 0xFFBF != encodings.vpst_hw1) return null;
    if (instr.hw2 & 0x1FFF != encodings.vpst_hw2) return null;
    if (mask(instr) == 0) return null;
    return run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const pending = mve_beats.pending(cpu);
    cpu.fp.vpr = vpt.openBeats(cpu.fp.vpr, mask(instr), pending);
    mve_beats.finishEci(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_vpst = @This();

const it_state = chip_root.core.cpu.it_state;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_vpst.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "the assembler's VPST masks decode as written" {
    const cases = [_]struct { hw1: u16, hw2: u16, mask: u4 }{
        .{ .hw1 = 0xFE71, .hw2 = 0x0F4D, .mask = 0b1000 }, // vpst
        .{ .hw1 = 0xFE31, .hw2 = 0x8F4D, .mask = 0b0100 }, // vpstt
        .{ .hw1 = 0xFE71, .hw2 = 0x8F4D, .mask = 0b1100 }, // vpste
        .{ .hw1 = 0xFE71, .hw2 = 0x4F4D, .mask = 0b1010 }, // vpstee
        .{ .hw1 = 0xFE31, .hw2 = 0x2F4D, .mask = 0b0001 }, // vpsttttt
        .{ .hw1 = 0xFE71, .hw2 = 0xEF4D, .mask = 0b1111 }, // vpstete
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.mask, mve_vpst.mask(wide(c.hw1, c.hw2)));
    }
}

test "vpste opens the block in both beat pairs and keeps P0" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.vpr.p0 = 0x1234;
    try test_run(&cpu, 0xFE71, 0x8F4D);
    try std.testing.expectEqual(@as(u4, 0b1100), cpu.fp.vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0b1100), cpu.fp.vpr.mask23);
    try std.testing.expectEqual(@as(u16, 0x1234), cpu.fp.vpr.p0);
}

test "vpst resumed after beat A0 opens the remaining VPT mask and retires ECI" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, 0x10);
    try test_run(&cpu, 0xFE71, 0x8F4D);
    try std.testing.expectEqual(@as(u4, 0b1100), cpu.fp.vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0b1100), cpu.fp.vpr.mask23);
    try std.testing.expectEqual(@as(u8, 0), it_state.get(cpu.regs.xpsr));
}

test "the table permits ECI for VPST" {
    const hit = test_decode.decode(wide(0xFE71, 0x8F4D)) orelse return error.NotClaimed;
    try std.testing.expectEqual(chip_root.core.cpu.op.Eci.beat_wise, hit.eci);
}

test "unclaimed: a zero mask, other hw2 bits, the narrow size" {
    try std.testing.expect(mve_vpst.group.decode(wide(0xFE31, 0x0F4D)) == null);
    try std.testing.expect(mve_vpst.group.decode(wide(0xFE71, 0x0F4F)) == null);
    try std.testing.expect(mve_vpst.group.decode(wide(0xFE71, 0x1F4D)) == null);
    try std.testing.expect(mve_vpst.group.decode(.{ .address = 0, .hw1 = 0xFE71, .hw2 = 0, .size = 2 }) == null);
}
