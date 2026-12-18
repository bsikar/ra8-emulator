//! Conformance vectors for the decode group `mve_int_scalar` (RA8EMU-278):
//! the vector-by-scalar VADD, VSUB, VMUL, VBRSR, VQ{R}DMULH, VQADD, VQSUB,
//! VHADD and VHSUB. Expected values are worked from the Arm ARM (DDI0553)
//! pseudocode with Rm's low esize bits in every lane (VBRSR takes Rm[7:0]
//! as a bit count). Results merge byte by byte under the VPT mask, the loop
//! tail and EPSR.ECI; FPSCR.QC is set only by a saturating element whose
//! first byte is active. Qd and Qn are written in that order first. Size
//! 11, Rm of SP or PC, encodings from the other half, N, D or hw2[4] set,
//! VMLA's encoding and the 16-bit space are left unclaimed.
const std = @import("std");

const defs = @import("scalar_types.zig");

const chip_root = @import("../../../../../../root.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const In = defs.In;
const Out = defs.Out;
const none = defs.none;

const all = modulo ++ saturating ++ predicated ++ unclaimed;

const modulo_01 = @import("scalar_modulo_01.zig");

const modulo = modulo_01.values;

const saturating_01 = @import("scalar_saturating_01.zig");

const saturating = saturating_01.values;

const predicated_01 = @import("scalar_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed = [_]V{
    vec("size 11 is unclaimed", .{ .hw1 = 0xEE33, .hw2 = 0x0F42 }, none),
    vec("rm = sp is unclaimed", .{ .hw1 = 0xEE23, .hw2 = 0x0F4D }, none),
    vec("rm = pc is unclaimed", .{ .hw1 = 0xEE23, .hw2 = 0x0F4F }, none),
    vec("vmul tail in the saturating half", .{ .hw1 = 0xEE22, .hw2 = 0x1E62 }, none),
    vec("vqadd tail in the modulo half", .{ .hw1 = 0xEE23, .hw2 = 0x0F62 }, none),
    vec("n set is unclaimed", .{ .hw1 = 0xEE23, .hw2 = 0x0FC2 }, none),
    vec("hw2[4] set is unclaimed", .{ .hw1 = 0xEE23, .hw2 = 0x0F52 }, none),
    vec("d set is unclaimed", .{ .hw1 = 0xEE63, .hw2 = 0x0F42 }, none),
    vec("vmla is not vadd", .{ .hw1 = 0xEE23, .hw2 = 0x0E42 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xEE23, .hw2 = 0x0F42, .size = 2 }, none),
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
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr.ltpsize = in.ltpsize;
    cpu.fp.fpscr.qc = in.qc;
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const rm: u4 = @intCast(in.hw2 & 0xF);
    if (rm != 13 and rm != 15) cpu.regs.set(rm, in.rm);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x100, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.mve.int.scalar.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{
        .qd = readQ(&cpu, qd),
        .vpr = @bitCast(cpu.fp.vpr),
        .it = it_state.get(cpu.regs.xpsr),
        .qc = cpu.fp.fpscr.qc,
    };
}

test "mve_int_scalar matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_int_scalar", name);
    }
}
