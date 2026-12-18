//! Conformance vectors for the decode group `bkpt` (RA8EMU-279): BKPT (T1).
//! Each expected value is worked from the Arm ARM (DDI0553): every imm8
//! raises a debug event instead of retiring.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");

const In = struct {
    hw1: u16,
};

/// Whether the group claims the encoding, and whether it breaks.
const Out = struct {
    claimed: bool = true,
    breakpoint: bool = false,
};

const V = vector.Vector(In, Out);
const group = "bkpt";

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("bkpt #0", .{ .hw1 = 0xBE00 }, .{ .breakpoint = true }),
    vec("bkpt #0xAB (semihosting)", .{ .hw1 = 0xBEAB }, .{ .breakpoint = true }),
    vec("nop is not bkpt", .{ .hw1 = 0xBF00 }, .{ .claimed = false }),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const bkpt = cpu_ns.ops.bkpt;

fn run(in: vectors.In) vectors.Out {
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = undefined, .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    const instr: cpu_ns.instr.Instr = .{ .address = 0x1000, .hw1 = in.hw1, .size = 2 };
    const exec = bkpt.group.decode(instr) orelse return .{ .claimed = false };
    exec(&cpu, instr) catch |err| return .{ .breakpoint = err == error.Breakpoint };
    return .{};
}

test "bkpt matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("bkpt", name);
    }
}
