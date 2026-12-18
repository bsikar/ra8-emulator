//! Conformance vectors for the decode group `mve_int_mulh` (RA8EMU-278):
//! VMULH and VRMULH (signed and unsigned) and VQDMULH and VQRDMULH, all
//! vector by vector. Expected values are worked from the Arm ARM (DDI0553)
//! pseudocode: the high half of each element product, rounded by adding
//! 2^(esize-1) for the R forms, and for the doubling forms twice the
//! product saturated to signed esize, raising FPSCR.QC only when the
//! saturating element's first byte is active. Results merge byte by byte
//! under the VPT mask, the loop tail and EPSR.ECI. Qd, Qn and Qm are
//! written in that order before the instruction runs. Size 11, fixed bits
//! flipped, one form's tail under the other's hw1, VMLA by scalar and the
//! 16-bit space are left unclaimed.
const std = @import("std");

const defs = @import("mulh_types.zig");

const chip_root = @import("../../../../../../root.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const In = defs.In;
const Out = defs.Out;
const none = defs.none;

const all = high ++ doubling ++ predicated ++ unclaimed;

const high_01 = @import("mulh_high_01.zig");

const high = high_01.values;

const doubling_01 = @import("mulh_doubling_01.zig");

const doubling = doubling_01.values;

const predicated_01 = @import("mulh_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed = [_]V{
    vec("vmulh size 11 is unclaimed", .{ .hw1 = 0xEE31, .hw2 = 0x0E05 }, none),
    vec("vqdmulh size 11 is unclaimed", .{ .hw1 = 0xEF32, .hw2 = 0x0B44 }, none),
    vec("vmulh with hw2[0] clear is unclaimed", .{ .hw1 = 0xEE21, .hw2 = 0x0E04 }, none),
    vec("vqdmulh with hw2[0] set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0B45 }, none),
    vec("vmulh with n set is unclaimed", .{ .hw1 = 0xEE21, .hw2 = 0x0E85 }, none),
    vec("vmulh with m set is unclaimed", .{ .hw1 = 0xEE21, .hw2 = 0x0E25 }, none),
    vec("vqdmulh with m clear is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0B04 }, none),
    vec("vmulh with d set is unclaimed", .{ .hw1 = 0xEE61, .hw2 = 0x0E05 }, none),
    vec("vmulh tail under the vqdmulh hw1", .{ .hw1 = 0xEF22, .hw2 = 0x0E05 }, none),
    vec("vmla by scalar is not vmulh", .{ .hw1 = 0xEE23, .hw2 = 0x0E42 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xEE21, .hw2 = 0x0E05, .size = 2 }, none),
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
    const exec = cpu_ns.ops.mve.int.mulh.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{
        .qd = readQ(&cpu, qd),
        .vpr = @bitCast(cpu.fp.vpr),
        .it = it_state.get(cpu.regs.xpsr),
        .qc = cpu.fp.fpscr.qc,
    };
}

test "mve_int_mulh matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_int_mulh", name);
    }
}
