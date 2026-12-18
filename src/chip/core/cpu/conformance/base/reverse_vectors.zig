//! Conformance vectors for the decode group `reverse` (RA8EMU-279): 16-bit
//! REV, REV16 and REVSH (T1). Each expected value is worked from the Arm ARM
//! (DDI0553) byte assignments, with NZCV untouched. op 0b10 of the space is
//! unallocated on Armv8-M and must not be claimed.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");

/// The instruction, the value in Rm ([5:3]) and NZCV beforehand.
const In = struct {
    hw1: u16,
    rm: u32,
    nzcv: u4 = 0,
};

/// Whether the group claims the encoding, then Rd ([2:0]) and NZCV
/// afterwards (both zero when unclaimed).
const Out = struct {
    claimed: bool = true,
    rd: u32,
    nzcv: u4,
};

const V = vector.Vector(In, Out);
const group = "reverse";

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("rev r0, r1", .{ .hw1 = 0xBA08, .rm = 0x1234_5678, .nzcv = 0xF }, .{ .rd = 0x7856_3412, .nzcv = 0xF }),
    vec("rev r1, r1: Rd is Rm", .{ .hw1 = 0xBA09, .rm = 0xAABB_CCDD }, .{ .rd = 0xDDCC_BBAA, .nzcv = 0 }),
    vec("rev16 r0, r1", .{ .hw1 = 0xBA48, .rm = 0x1234_5678 }, .{ .rd = 0x3412_7856, .nzcv = 0 }),
    vec("revsh r0, r1: negative result", .{ .hw1 = 0xBAC8, .rm = 0x1234_0080 }, .{ .rd = 0xFFFF_8000, .nzcv = 0 }),
    vec(
        "revsh r0, r1: positive result",
        .{ .hw1 = 0xBAC8, .rm = 0xFFFF_7F12, .nzcv = 0x4 },
        .{ .rd = 0x0000_127F, .nzcv = 0x4 },
    ),
    vec("op 0b10 is unallocated", .{ .hw1 = 0xBA88, .rm = 0x1234_5678 }, .{ .claimed = false, .rd = 0, .nzcv = 0 }),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const reverse = cpu_ns.ops.reverse;

fn run(in: vectors.In) vectors.Out {
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = undefined, .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    cpu.regs.xpsr |= @as(u32, in.nzcv) << 28;
    const rd: u4 = @intCast(in.hw1 & 0x7);
    cpu.regs.set(rd, 0x5555_5555);
    cpu.regs.set(@intCast((in.hw1 >> 3) & 0x7), in.rm);
    const instr: cpu_ns.instr.Instr = .{ .address = 0, .hw1 = in.hw1, .size = 2 };
    const exec = reverse.group.decode(instr) orelse return .{ .claimed = false, .rd = 0, .nzcv = 0 };
    exec(&cpu, instr) catch return .{ .rd = 0xBAD0_BAD0, .nzcv = 0 };
    return .{ .rd = cpu.regs.get(rd), .nzcv = @intCast(cpu.regs.xpsr >> 28) };
}

test "reverse matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("reverse", name);
    }
}
