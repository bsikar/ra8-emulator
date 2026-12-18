//! MVE VMOV between two 32-bit lanes and two general-purpose registers
//! (RA8EMU-25): VMOV Qd[2+i], Qd[i], Rt, Rt2 and VMOV Rt, Rt2, Qd[2+i],
//! Qd[i]. Per LLVM's assembler the encoding is hw1 1110 1100 000 op Rt2
//! (op set moves into the vector) and hw2 Qd 0 1111 000 i Rt. Rt pairs with
//! lane 2+i and Rt2 with lane i. Following QEMU's trans_VMOV_to_2gp and
//! trans_VMOV_from_2gp, neither form is predicated or advances a VPT block.
//! They are beat-wise: a lane in a beat EPSR.ECI marks done is not moved,
//! and ECI moves on after.
//! Rt or Rt2 of 13 or 15, and the same register twice when reading into
//! the core, are UNPREDICTABLE and left unclaimed.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const group: op.Group = .{ .name = "mve_lane_pair", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// The direction bit (4) and Rt2 masked out.
    pub const hw1_mask: u16 = 0xFFE0;
    pub const hw1: u16 = 0xEC00;
    /// Qd, the index bit (4) and Rt masked out.
    pub const hw2_mask: u16 = 0x1FE0;
    pub const hw2: u16 = 0x0F00;
};

/// The operands an encoding names: Rt pairs with lane 2+i, Rt2 with lane i.
pub const Fields = struct { qd: u3, high: u8, low: u8, rt: u4, rt2: u4, to_vector: bool };

pub fn fields(instr: Instr) Fields {
    const i: u8 = @intCast(instr.hw2 >> 4 & 1);
    return .{
        .qd = @intCast(instr.hw2 >> 13),
        .high = 2 + i,
        .low = i,
        .rt = @intCast(instr.hw2 & 0xF),
        .rt2 = @intCast(instr.hw1 & 0xF),
        .to_vector = instr.hw1 >> 4 & 1 == 1,
    };
}

fn unpredictable(r: u4) bool {
    return r == 13 or r == 15;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const f = fields(instr);
    if (unpredictable(f.rt) or unpredictable(f.rt2)) return null;
    if (f.to_vector) return toVector;
    if (f.rt == f.rt2) return null;
    return toCore;
}

fn toVector(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr);
    const bank = &cpu.fp.bank;
    var q = mve.qreg.read(bank, f.qd);
    if (pending(cpu, f.high)) q = mve.qreg.setElem(q, .word, f.high, cpu.regs.get(f.rt));
    if (pending(cpu, f.low)) q = mve.qreg.setElem(q, .word, f.low, cpu.regs.get(f.rt2));
    mve.qreg.write(bank, f.qd, q);
    mve_beats.finishEci(cpu);
}

/// Whether word lane `e`'s beat is still to run under EPSR.ECI.
fn pending(cpu: *const Cpu, e: u8) bool {
    return mve_beats.pending(cpu) >> @intCast(e * 4) & 1 == 1;
}

fn toCore(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr);
    const q = mve.qreg.read(&cpu.fp.bank, f.qd);
    if (pending(cpu, f.high)) cpu.regs.set(f.rt, mve.qreg.elem(q, .word, f.high));
    if (pending(cpu, f.low)) cpu.regs.set(f.rt2, mve.qreg.elem(q, .word, f.low));
    mve_beats.finishEci(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const lane_pair = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = lane_pair.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

const lanes: u128 = 0x44444444_33333333_22222222_11111111;

test "vmov q0[2], q0[0], r1, r2 writes words 2 and 0 only" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, lanes);
    cpu.regs.set(1, 0xAAAA_AAAA);
    cpu.regs.set(2, 0xBBBB_BBBB);
    try run(&cpu, 0xEC12, 0x0F01);
    try std.testing.expectEqual(@as(u128, 0x44444444_AAAAAAAA_22222222_BBBBBBBB), test_qreg.read(&cpu.fp.bank, 0));
}

test "vmov q7[3], q7[1] through the index bit and Qd field" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(12, 0xC);
    cpu.regs.set(11, 0xB);
    try run(&cpu, 0xEC1B, 0xEF1C);
    try std.testing.expectEqual(@as(u128, 0xC_00000000_0000000B_00000000), test_qreg.read(&cpu.fp.bank, 7));
}

test "vmov r1, r11, q5[2], q5[0] reads the pair" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 5, lanes);
    try run(&cpu, 0xEC0B, 0xAF01);
    try std.testing.expectEqual(@as(u32, 0x3333_3333), cpu.regs.get(1));
    try std.testing.expectEqual(@as(u32, 0x1111_1111), cpu.regs.get(11));
}

test "vmov r12, r2, q0[3], q0[1] leaves VPT alone" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, lanes);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0 }, 0b1000);
    const before = cpu.fp.vpr;
    try run(&cpu, 0xEC02, 0x0F1C);
    try std.testing.expectEqual(@as(u32, 0x4444_4444), cpu.regs.get(12));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), cpu.regs.get(2));
    try std.testing.expectEqual(before, cpu.fp.vpr);
}

test "the same register twice is fine into the vector" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(1, 7);
    try run(&cpu, 0xEC11, 0x0F01);
    try std.testing.expectEqual(@as(u128, 7 << 64 | 7), test_qreg.read(&cpu.fp.bank, 0));
}

test "the table routes both directions here" {
    for ([_][2]u16{ .{ 0xEC12, 0x0F01 }, .{ 0xEC02, 0x0F01 }, .{ 0xEC0B, 0xAF01 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_lane_pair", hit.group);
    }
}

test "unclaimed: Rt or Rt2 of 13 or 15, a repeated core register, stray bits" {
    try std.testing.expect(lane_pair.group.decode(wide(0xEC1D, 0x0F01)) == null);
    try std.testing.expect(lane_pair.group.decode(wide(0xEC12, 0x0F0F)) == null);
    try std.testing.expect(lane_pair.group.decode(wide(0xEC01, 0x0F01)) == null);
    try std.testing.expect(lane_pair.group.decode(wide(0xEC12, 0x1F01)) == null);
    try std.testing.expect(lane_pair.group.decode(wide(0xEC12, 0x0F21)) == null);
    try std.testing.expect(lane_pair.group.decode(wide(0xEC32, 0x0F01)) == null);
}

test "ECI skips the lane whose beat is done and still moves the other" {
    const it_state = chip_root.core.cpu.it_state;
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, lanes);
    cpu.regs.xpsr = it_state.put(0, 0x10);
    cpu.regs.set(1, 0xAAAA_AAAA);
    cpu.regs.set(2, 0xBBBB_BBBB);
    try run(&cpu, 0xEC12, 0x0F01);
    try std.testing.expectEqual(@as(u128, 0x44444444_AAAAAAAA_22222222_11111111), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u8, 0), it_state.get(cpu.regs.xpsr));
}
