//! Conformance vectors for the decode group `ldr_literal` (RA8EMU-279):
//! LDR Rt, [PC, #imm8] (T1). Expected values are worked from the Arm ARM
//! (DDI0553): the literal sits at Align(PC, 4) + imm8 * 4 with PC reading
//! as the instruction's address plus 4, so a halfword-aligned instruction
//! reads from the same word as the one before it. A literal outside memory
//! faults and leaves Rt alone.
const std = @import("std");

const vector = @import("../../../vector.zig");

const chip_root = @import("../../../../../../root.zig");
const fixture = @import("../../../../exception/test_ram.zig");

/// The value every low register holds before the load, and the literal.
const fill: u32 = 0x5555_5555;
const literal: u32 = 0xC0DE_F00D;

/// The halfword, its size and address, which register Rt is, and where
/// the literal is placed (0 for nowhere).
const In = struct {
    hw1: u16,
    size: u8 = 2,
    address: u32 = 0x2000_0100,
    rt: u3 = 0,
    at: u32 = 0,
};

/// How the instruction ended.
const Fault = enum { none, unmapped, other };

/// Whether the group claims the encoding, how it ended, Rt afterwards and
/// whether every other low register kept `fill`.
const Out = struct {
    claimed: bool = true,
    fault: Fault = .none,
    rt: u32 = literal,
    others_kept: bool = true,
};

const V = vector.Vector(In, Out);
const group = "ldr_literal";
const none: Out = .{ .claimed = false, .rt = 0, .others_kept = false };

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("ldr r0, [pc, #0]", .{ .hw1 = 0x4800, .at = 0x2000_0104 }, .{}),
    vec("ldr r0, [pc, #4]", .{ .hw1 = 0x4801, .at = 0x2000_0108 }, .{}),
    vec(
        "ldr r0, [pc, #0] from a halfword address aligns PC down",
        .{ .hw1 = 0x4800, .address = 0x2000_0102, .at = 0x2000_0104 },
        .{},
    ),
    vec("ldr r0, [pc, #4] from a halfword address", .{ .hw1 = 0x4801, .address = 0x2000_0102, .at = 0x2000_0108 }, .{}),
    vec("ldr r7, [pc, #8]", .{ .hw1 = 0x4F02, .rt = 7, .at = 0x2000_010C }, .{}),
    vec("ldr r3, [pc, #760] reaches the last word of RAM", .{ .hw1 = 0x4BBE, .rt = 3, .at = 0x2000_03FC }, .{}),
    vec("a literal past RAM faults and leaves rt", .{ .hw1 = 0x4BBF, .rt = 3 }, .{ .fault = .unmapped, .rt = fill }),
    vec("str rt, [rn, rm] belongs to the stores", .{ .hw1 = 0x5000 }, none),
    vec("add rd, rm belongs to special_data", .{ .hw1 = 0x4400 }, none),
    vec("the 32-bit space is unclaimed", .{ .hw1 = 0x4800, .size = 4 }, none),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

fn observe(cpu: *const cpu_ns.cpu.Cpu, rt: u3, ended: vectors.Fault) vectors.Out {
    var kept = true;
    for (0..8) |n| {
        if (n != rt and cpu.regs.get(@intCast(n)) != vectors.fill) kept = false;
    }
    return .{ .fault = ended, .rt = cpu.regs.get(rt), .others_kept = kept };
}

fn run(in: vectors.In) vectors.Out {
    var ram: fixture.Ram = .{};
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = ram.view(), .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    for (0..8) |n| {
        cpu.regs.set(@intCast(n), vectors.fill);
    }
    if (in.at != 0) ram.putWord(in.at, vectors.literal);
    const instr: cpu_ns.instr.Instr = .{ .address = in.address, .hw1 = in.hw1, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.ldr.literal.group.decode(instr) orelse return .{
        .claimed = false,
        .rt = 0,
        .others_kept = false,
    };
    exec(&cpu, instr) catch |err| return observe(&cpu, in.rt, if (err == error.Unmapped) .unmapped else .other);
    return observe(&cpu, in.rt, .none);
}

test "ldr_literal matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("ldr_literal", name);
    }
}
