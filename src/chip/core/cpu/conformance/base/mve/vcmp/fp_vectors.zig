//! Conformance vectors for the decode group `mve_vcmp_fp` (RA8EMU-278): the
//! F32 and F16 VCMP and VPT forms, vector by vector and vector by scalar,
//! for EQ, NE, GE, LT, GT and LE. Expected values are worked from the Arm
//! ARM (DDI0553) pseudocode: FPCompareEQ, FPCompareGE or FPCompareGT under
//! StandardFPSCRValue, NE, LT and LE being their negations, so an
//! unordered lane is true for exactly those three. EQ and NE raise IOC
//! only for a signalling NaN, the ordered conditions for any NaN; an F32
//! denormal reads as zero with IDC (FZ16 is clear here), and -0 equals +0.
//! A lane is compared when any of its bytes is in the mask (VPT, loop
//! tail, EPSR.ECI), its flags count only when its first byte is, and its
//! P0 bits are masked; P0 bytes of done beats keep their value. A VCMP in a
//! block advances it; a VPT opens its mask in each pair whose odd beat is
//! still pending. Qn and Qm are written in that order. fc2=0 with fc0=1,
//! Rm of SP or PC, flipped fixed bits and the 16-bit space are unclaimed.
const std = @import("std");

const defs = @import("fp_types.zig");

const chip_root = @import("../../../../../../root.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const In = defs.In;
const Out = defs.Out;
const none = defs.none;

const all = by_vector ++ by_scalar ++ blocks ++ unclaimed;

const by_vector_01 = @import("fp_by_vector_01.zig");
const by_vector_02 = @import("fp_by_vector_02.zig");

const by_vector = by_vector_01.values ++
    by_vector_02.values;

const by_scalar_01 = @import("fp_by_scalar_01.zig");

const by_scalar = by_scalar_01.values;

const blocks_01 = @import("fp_blocks_01.zig");

const blocks = blocks_01.values;

const unclaimed = [_]V{
    vec("fc2=0 with fc0=1 is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F05 }, none),
    vec("the scalar form with fc2=0, fc0=1 is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F62 }, none),
    vec("rm = sp is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F4D }, none),
    vec("rm = pc is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F4F }, none),
    vec("the vector form with hw2[5] set is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F24 }, none),
    vec("hw2[4] set is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F14 }, none),
    vec("hw2[11:8] other than 1111 is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0E04 }, none),
    vec("hw1[0] clear is unclaimed", .{ .hw1 = 0xEE32, .hw2 = 0x0F04 }, none),
    vec("integer size 10 is not this group", .{ .hw1 = 0xFE23, .hw2 = 0x0F04 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F04, .size = 2 }, none),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const Cpu = cpu_ns.cpu.Cpu;

const it_state = cpu_ns.it_state;

fn writeQ(cpu: *Cpu, n: u3, value: u128) void {
    for (0..4) |k| {
        cpu.fp.bank.writeS(@as(u5, n) * 4 + @as(u5, @intCast(k)), @truncate(value >> @intCast(32 * k)));
    }
}

fn run(in: vectors.In) vectors.Out {
    var cpu: Cpu = .{ .bus = undefined };
    writeQ(&cpu, @intCast(in.hw1 >> 1 & 7), in.qn);
    if (in.hw2 & 0x40 == 0) writeQ(&cpu, @intCast(in.hw2 >> 1 & 7), in.qm);
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr = @bitCast(in.fpscr);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const rm: u4 = @intCast(in.hw2 & 0xF);
    if (in.hw2 & 0x40 != 0 and rm != 13 and rm != 15) cpu.regs.set(rm, in.rm);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x100, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.mve.vcmp.fp.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{ .vpr = @bitCast(cpu.fp.vpr), .fpscr = @bitCast(cpu.fp.fpscr), .it = it_state.get(cpu.regs.xpsr) };
}

test "mve_vcmp_fp matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_vcmp_fp", name);
    }
}
