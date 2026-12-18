//! Conformance vectors for the decode group `mve_int_shift` (RA8EMU-278):
//! VSHL, VRSHL, VQSHL and VQRSHL (register), signed and unsigned at 8, 16
//! and 32 bits. Expected values are worked from the Arm ARM (DDI0553)
//! pseudocode: each Qm element shifts by the signed bottom byte of the
//! matching Qn element, left for positive and arithmetic or logical right
//! for negative, the R forms adding 2^(-1-shift) first when shifting
//! right, the Q forms saturating to esize and raising FPSCR.QC only when
//! the saturating element's first byte is active, the others truncating.
//! Results merge byte by byte under the VPT mask, the loop tail and
//! EPSR.ECI. Qd, Qn and Qm are written in that order. Size 11, fixed bits
//! flipped, VHADD's encoding and the 16-bit space are left unclaimed.
const std = @import("std");

const defs = @import("shift_types.zig");

const chip_root = @import("../../../../../../root.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const In = defs.In;
const Out = defs.Out;
const none = defs.none;

const all = plain ++ saturating ++ predicated ++ unclaimed;

const plain_01 = @import("shift_plain_01.zig");

const plain = plain_01.values;

const saturating_01 = @import("shift_saturating_01.zig");
const saturating_02 = @import("shift_saturating_02.zig");

const saturating = saturating_01.values ++
    saturating_02.values;

const predicated_01 = @import("shift_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed = [_]V{
    vec("size 11 is unclaimed", .{ .hw1 = 0xEF32, .hw2 = 0x0444 }, none),
    vec("d set is unclaimed", .{ .hw1 = 0xEF62, .hw2 = 0x0444 }, none),
    vec("hw1[0] set is unclaimed", .{ .hw1 = 0xEF23, .hw2 = 0x0444 }, none),
    vec("n set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x04C4 }, none),
    vec("m set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0464 }, none),
    vec("hw2[0] set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0445 }, none),
    vec("hw2[12] set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x1444 }, none),
    vec("hw2[6] clear is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0404 }, none),
    vec("vhadd is not vshl", .{ .hw1 = 0xEF22, .hw2 = 0x0044 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0444, .size = 2 }, none),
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

fn readQ(cpu: *const Cpu, n: u3) u128 {
    var q: u128 = 0;
    var k: u5 = 4;
    while (k > 0) : (k -= 1) {
        q = q << 32 | cpu.fp.bank.readS(@as(u5, n) * 4 + (k - 1));
    }
    return q;
}

fn run(in: vectors.In) vectors.Out {
    var cpu: Cpu = .{ .bus = undefined };
    const qd: u3 = @intCast(in.hw2 >> 13);
    writeQ(&cpu, qd, in.qd);
    writeQ(&cpu, @intCast(in.hw1 >> 1 & 7), in.qn);
    writeQ(&cpu, @intCast(in.hw2 >> 1 & 7), in.qm);
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr.ltpsize = in.ltpsize;
    cpu.fp.fpscr.qc = in.qc;
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x100, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.mve.int.shift.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{
        .qd = readQ(&cpu, qd),
        .vpr = @bitCast(cpu.fp.vpr),
        .it = it_state.get(cpu.regs.xpsr),
        .qc = cpu.fp.fpscr.qc,
    };
}

test "mve_int_shift matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_int_shift", name);
    }
}
