//! Conformance vectors for the decode group `extend` (RA8EMU-279): 16-bit
//! SXTH, SXTB, UXTH and UXTB (T1). Each expected value is worked from the
//! Arm ARM (DDI0553): SignExtend or ZeroExtend of Rm<15:0> or Rm<7:0> with
//! no rotation, and NZCV untouched.
const std = @import("std");

const vector = @import("../../vector.zig");

const chip_root = @import("../../../../../root.zig");

/// The instruction, the value in Rm ([5:3]) and NZCV beforehand.
const In = struct {
    hw1: u16,
    rm: u32,
    nzcv: u4 = 0,
};

/// Rd ([2:0]) and NZCV afterwards.
const Out = struct {
    rd: u32,
    nzcv: u4,
};

const V = vector.Vector(In, Out);
const group = "extend";

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("sxth r0, r1: negative halfword", .{ .hw1 = 0xB208, .rm = 0x0000_8001 }, .{ .rd = 0xFFFF_8001, .nzcv = 0 }),
    vec(
        "sxth r0, r1: top half dropped",
        .{ .hw1 = 0xB208, .rm = 0xABCD_7FFF, .nzcv = 0xF },
        .{ .rd = 0x0000_7FFF, .nzcv = 0xF },
    ),
    vec("sxtb r0, r1: negative byte", .{ .hw1 = 0xB248, .rm = 0x0000_0080 }, .{ .rd = 0xFFFF_FF80, .nzcv = 0 }),
    vec("sxtb r0, r1: positive byte", .{ .hw1 = 0xB248, .rm = 0xFFFF_FF7F }, .{ .rd = 0x0000_007F, .nzcv = 0 }),
    vec("uxth r0, r1", .{ .hw1 = 0xB288, .rm = 0xFFFF_8001, .nzcv = 0x8 }, .{ .rd = 0x0000_8001, .nzcv = 0x8 }),
    vec("uxtb r0, r1", .{ .hw1 = 0xB2C8, .rm = 0xFFFF_FF80 }, .{ .rd = 0x0000_0080, .nzcv = 0 }),
    vec("sxtb r1, r1: Rd is Rm", .{ .hw1 = 0xB249, .rm = 0x0000_00FF }, .{ .rd = 0xFFFF_FFFF, .nzcv = 0 }),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const extend = cpu_ns.ops.extend;

fn run(in: vectors.In) vectors.Out {
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = undefined, .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    cpu.regs.xpsr |= @as(u32, in.nzcv) << 28;
    const rd: u4 = @intCast(in.hw1 & 0x7);
    cpu.regs.set(rd, 0x5555_5555);
    cpu.regs.set(@intCast((in.hw1 >> 3) & 0x7), in.rm);
    const instr: cpu_ns.instr.Instr = .{ .address = 0, .hw1 = in.hw1, .size = 2 };
    const exec = extend.group.decode(instr) orelse return .{ .rd = 0xDEAD_DEAD, .nzcv = 0 };
    exec(&cpu, instr) catch return .{ .rd = 0xBAD0_BAD0, .nzcv = 0 };
    return .{ .rd = cpu.regs.get(rd), .nzcv = @intCast(cpu.regs.xpsr >> 28) };
}

test "extend matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("extend", name);
    }
}
