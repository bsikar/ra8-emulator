//! Conformance vectors for the decode group `mve_vcmp` (RA8EMU-278): the
//! integer VCMP and VPT forms, vector by vector and vector by scalar, at
//! every size and condition. Expected values are worked from the Arm ARM
//! (DDI0553) pseudocode: each element's compare (EQ and NE on the raw
//! bits, CS and HI unsigned, GE, LT, GT and LE signed) sets or clears the
//! P0 bits of its bytes, ANDed with the element mask (VPT P0, the loop
//! tail); P0 bytes of beats EPSR.ECI marks done keep their value. A VCMP
//! inside a block advances it; a VPT then opens its mask in each pair whose
//! odd beat has not run. Qn is written, then Qm for the vector forms only
//! (in the scalar forms those bits are Rm's). Size 11, Rm
//! of SP or PC, fixed bits flipped and the 16-bit space are left unclaimed.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../../../root.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const In = defs.In;
const Out = defs.Out;
const none = defs.none;

const all = by_vector ++ by_scalar ++ blocks ++ unclaimed;

const by_vector_01 = @import("by_vector_01.zig");
const by_vector_02 = @import("by_vector_02.zig");

const by_vector = by_vector_01.values ++
    by_vector_02.values;

const by_scalar_01 = @import("by_scalar_01.zig");

const by_scalar = by_scalar_01.values;

const blocks_01 = @import("blocks_01.zig");

const blocks = blocks_01.values;

const unclaimed = [_]V{
    vec("size 11 is unclaimed", .{ .hw1 = 0xFE33, .hw2 = 0x0F04 }, none),
    vec("rm = sp is unclaimed", .{ .hw1 = 0xFE23, .hw2 = 0x0F4D }, none),
    vec("rm = pc is unclaimed", .{ .hw1 = 0xFE23, .hw2 = 0x0F4F }, none),
    vec("the vector form with hw2[5] set is unclaimed", .{ .hw1 = 0xFE23, .hw2 = 0x0F24 }, none),
    vec("hw2[4] set is unclaimed", .{ .hw1 = 0xFE23, .hw2 = 0x0F14 }, none),
    vec("hw2[11:8] other than 1111 is unclaimed", .{ .hw1 = 0xFE23, .hw2 = 0x0E04 }, none),
    vec("hw1[0] clear is unclaimed", .{ .hw1 = 0xFE22, .hw2 = 0x0F04 }, none),
    vec("hw1[12] clear is unclaimed", .{ .hw1 = 0xEE23, .hw2 = 0x0F04 }, none),
    vec("hw1[7] set is unclaimed", .{ .hw1 = 0xFEA3, .hw2 = 0x0F04 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xFE23, .hw2 = 0x0F04, .size = 2 }, none),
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
    cpu.fp.fpscr.ltpsize = in.ltpsize;
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const rm: u4 = @intCast(in.hw2 & 0xF);
    if (in.hw2 & 0x40 != 0 and rm != 13 and rm != 15) cpu.regs.set(rm, in.rm);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x100, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.mve.vcmp.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{ .vpr = @bitCast(cpu.fp.vpr), .it = it_state.get(cpu.regs.xpsr) };
}

test "mve_vcmp matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_vcmp", name);
    }
}
