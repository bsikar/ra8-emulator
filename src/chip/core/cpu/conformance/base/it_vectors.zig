//! Conformance vectors for the decode group `it` (RA8EMU-279): IT (T1).
//! Each expected value is worked from the Arm ARM (DDI0553): ITSTATE
//! becomes firstcond:mask, replacing whatever block was open; mask 0b0000
//! is a hint and not an IT; firstcond 0b1111 is UNPREDICTABLE and the M85
//! model makes it UNDEFINED, leaving ITSTATE alone.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");

/// The instruction and the ITSTATE beforehand.
const In = struct {
    hw1: u16,
    it: u8 = 0,
};

/// Whether the group claims the encoding, whether it is UNDEFINED, and
/// ITSTATE afterwards (zero when unclaimed).
const Out = struct {
    claimed: bool = true,
    undefined: bool = false,
    it: u8 = 0,
};

const V = vector.Vector(In, Out);
const group = "it";

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("it eq", .{ .hw1 = 0xBF08 }, .{ .it = 0x08 }),
    vec("itte ne", .{ .hw1 = 0xBF1C }, .{ .it = 0x1C }),
    vec("itttt gt", .{ .hw1 = 0xBFC1 }, .{ .it = 0xC1 }),
    vec("it al", .{ .hw1 = 0xBFE8 }, .{ .it = 0xE8 }),
    vec("an IT inside a block starts anew", .{ .hw1 = 0xBF08, .it = 0x44 }, .{ .it = 0x08 }),
    vec("firstcond 0b1111 is UNDEFINED", .{ .hw1 = 0xBFF8, .it = 0x44 }, .{ .undefined = true, .it = 0x44 }),
    vec("mask 0b0000 (NOP) is a hint", .{ .hw1 = 0xBF00 }, .{ .claimed = false }),
    vec("mask 0b0000 (YIELD) is a hint", .{ .hw1 = 0xBF10 }, .{ .claimed = false }),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const test_it = cpu_ns.ops.it;

const it_state = cpu_ns.it_state;

fn run(in: vectors.In) vectors.Out {
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = undefined, .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x1000, .hw1 = in.hw1, .size = 2 };
    const exec = test_it.group.decode(instr) orelse return .{ .claimed = false };
    exec(&cpu, instr) catch |err| return .{
        .undefined = err == error.Undefined,
        .it = it_state.get(cpu.regs.xpsr),
    };
    return .{ .it = it_state.get(cpu.regs.xpsr) };
}

test "it matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("it", name);
    }
}
