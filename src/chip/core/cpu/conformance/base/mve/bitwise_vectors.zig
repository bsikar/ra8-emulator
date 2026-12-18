//! Conformance vectors for the decode group `mve.bitwise` (RA8EMU-630):
//! VAND, VBIC (register), VORR (register), VORN and VEOR T1. Expected values
//! are worked from the Arm ARM (DDI0553) pseudocode: each result is the
//! bitwise op of Qn and Qm over all 128 bits. Results merge byte by byte
//! under the VPT mask, the loop tail and the beats EPSR.ECI marks done.
//! U with sz != 0, D/N/M set and fixed bits flipped are left unclaimed.
const std = @import("std");

const mve_int = @import("int/vectors.zig");
const vector = @import("../../vector.zig");

const chip_root = @import("../../../../../root.zig");

const In = mve_int.In;
const Out = mve_int.Out;

const V = vector.Vector(In, Out);
const group = "mve_bitwise";
const none = mve_int.none;

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const qd: u128 = 0xDEADBEEF_CAFEF00D_01234567_89ABCDEF;
const qn: u128 = 0x12345678_FFFFFFFF_80000000_7FFFFFFF;
const qm: u128 = 0x87654321_00000002_80000000_00000001;

fn on(hw1: u16, hw2: u16) In {
    return .{ .hw1 = hw1, .hw2 = hw2, .qd = qd, .qn = qn, .qm = qm };
}

const all = ops ++ predicated ++ unclaimed;

const ops = [_]V{
    vec("vand q0, q1, q2", on(0xEF02, 0x0154), .{ .qd = 0x02244220_00000002_80000000_00000001 }),
    vec("vbic q0, q1, q2", on(0xEF12, 0x0154), .{ .qd = 0x10101458_FFFFFFFD_00000000_7FFFFFFE }),
    vec("vorr q0, q1, q2", on(0xEF22, 0x0154), .{ .qd = 0x97755779_FFFFFFFF_80000000_7FFFFFFF }),
    vec("vorn q0, q1, q2", on(0xEF32, 0x0154), .{ .qd = 0x7ABEFEFE_FFFFFFFF_FFFFFFFF_FFFFFFFF }),
    vec("veor q0, q1, q2", on(0xFF02, 0x0154), .{ .qd = 0x95511559_FFFFFFFD_00000000_7FFFFFFE }),
    vec("vmov q4, q1 copies", .{ .hw1 = 0xEF22, .hw2 = 0x8152, .qd = qd, .qn = qn, .qm = qn }, .{ .qd = qn }),
    vec("veor q7, q6, q6 clears", .{ .hw1 = 0xFF0C, .hw2 = 0xE15C, .qd = qd, .qn = qn, .qm = qn }, .{ .qd = 0 }),
};

const predicated = [_]V{
    vec(
        "vpt p0 0xff00 writes the high half and ends the block",
        .{ .hw1 = 0xFF02, .hw2 = 0x0154, .qd = qd, .qn = qn, .qm = qm, .vpr = 0x0088FF00 },
        .{ .qd = 0x95511559_FFFFFFFD_01234567_89ABCDEF, .vpr = 0x0000FF00 },
    ),
    vec(
        "the loop tail writes the first bytes",
        .{ .hw1 = 0xEF22, .hw2 = 0x0154, .qd = qd, .qn = qn, .qm = qm, .ltpsize = 0, .lr = 5 },
        .{ .qd = 0xDEADBEEF_CAFEF00D_01234500_7FFFFFFF },
    ),
    vec(
        "eci a0a1a2b0 hands beat 0 of the next instruction on",
        .{ .hw1 = 0xEF02, .hw2 = 0x0154, .qd = qd, .qn = qn, .qm = qm, .it = 0x50 },
        .{ .qd = 0x02244220_CAFEF00D_01234567_89ABCDEF, .it = 0x10 },
    ),
};

const unclaimed = [_]V{
    vec("u with sz 01 is unclaimed", .{ .hw1 = 0xFF12, .hw2 = 0x0154 }, none),
    vec("u with sz 10 is unclaimed", .{ .hw1 = 0xFF22, .hw2 = 0x0154 }, none),
    vec("u with sz 11 is unclaimed", .{ .hw1 = 0xFF32, .hw2 = 0x0154 }, none),
    vec("d set is unclaimed", .{ .hw1 = 0xEF62, .hw2 = 0x0154 }, none),
    vec("hw1[0] set is unclaimed", .{ .hw1 = 0xEF23, .hw2 = 0x0154 }, none),
    vec("n set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x01D4 }, none),
    vec("m set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0174 }, none),
    vec("hw2[0] set is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0155 }, none),
    vec("hw2[4] clear is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0144 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xEF22, .hw2 = 0x0154, .size = 2 }, none),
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
    const t_qd: u3 = @intCast(in.hw2 >> 13);
    writeQ(&cpu, t_qd, in.qd);
    writeQ(&cpu, @intCast(in.hw1 >> 1 & 7), in.qn);
    writeQ(&cpu, @intCast(in.hw2 >> 1 & 7), in.qm);
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr.ltpsize = in.ltpsize;
    cpu.fp.fpscr.qc = in.qc;
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x100, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.mve.bitwise.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{
        .qd = readQ(&cpu, t_qd),
        .vpr = @bitCast(cpu.fp.vpr),
        .it = it_state.get(cpu.regs.xpsr),
        .qc = cpu.fp.fpscr.qc,
    };
}

test "mve_bitwise matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_bitwise", name);
    }
}

test {
    _ = mve_int;
}
