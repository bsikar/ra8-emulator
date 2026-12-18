//! Conformance vectors for the decode group `udf` (RA8EMU-279): UDF T1 and
//! T2. Each expected value is worked from the Arm ARM (DDI0553): every
//! imm8 and imm16 is UNDEFINED and nothing retires, so the PC stays on the
//! next-instruction value the step left; the neighbouring SVC and the
//! non-UDF wide encodings are not claimed.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");

/// The instruction, both halfwords, and its size in bytes.
const In = struct {
    hw1: u16,
    hw2: u16 = 0,
    size: u8 = 2,
};

/// Whether the group claims the encoding, and whether it is UNDEFINED.
const Out = struct {
    claimed: bool = true,
    undefined: bool = false,
};

const V = vector.Vector(In, Out);
const group = "udf";
const undef: Out = .{ .undefined = true };

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("udf #0 (T1)", .{ .hw1 = 0xDE00 }, undef),
    vec("udf #255 (T1)", .{ .hw1 = 0xDEFF }, undef),
    vec("udf.w #0 (T2)", .{ .hw1 = 0xF7F0, .hw2 = 0xA000, .size = 4 }, undef),
    vec("udf.w #65535 (T2)", .{ .hw1 = 0xF7FF, .hw2 = 0xAFFF, .size = 4 }, undef),
    vec("svc is not udf", .{ .hw1 = 0xDF00 }, .{ .claimed = false }),
    vec("hw2 0x8xxx is not udf.w", .{ .hw1 = 0xF7F0, .hw2 = 0x8000, .size = 4 }, .{ .claimed = false }),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const udf = cpu_ns.ops.udf;

fn run(in: vectors.In) vectors.Out {
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = undefined, .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    const instr: cpu_ns.instr.Instr = .{ .address = 0x1000, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = udf.group.decode(instr) orelse return .{ .claimed = false };
    exec(&cpu, instr) catch |err| return .{ .undefined = err == error.Undefined };
    return .{};
}

test "udf matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("udf", name);
    }
}
