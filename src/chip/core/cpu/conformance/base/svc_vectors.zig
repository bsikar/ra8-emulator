//! Conformance vectors for the decode group `svc` (RA8EMU-279): SVC (T1).
//! Each expected value is worked from the Arm ARM (DDI0553): every imm8
//! raises exception 11 (SVCall) once the instruction retires, so the PC is
//! the next instruction and no register or flag changes.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");

/// The instruction and NZCV beforehand.
const In = struct {
    hw1: u16,
    nzcv: u4 = 0,
};

/// Whether the group claims the encoding, the exception it raises (zero
/// for none), the PC and NZCV afterwards.
const Out = struct {
    claimed: bool = true,
    raised: u32 = 0,
    pc: u32 = 0,
    nzcv: u4 = 0,
};

const address: u32 = 0x1000;
const next: u32 = address + 2;

const V = vector.Vector(In, Out);
const group = "svc";

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

const all = [_]V{
    vec("svc #0 raises SVCall", .{ .hw1 = 0xDF00 }, .{ .raised = 11, .pc = next }),
    vec(
        "svc #255 raises SVCall, NZCV kept",
        .{ .hw1 = 0xDFFF, .nzcv = 0xF },
        .{ .raised = 11, .pc = next, .nzcv = 0xF },
    ),
    vec("udf is not svc", .{ .hw1 = 0xDE00 }, .{ .claimed = false }),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const svc = cpu_ns.ops.svc;

fn run(in: vectors.In) vectors.Out {
    var cpu: cpu_ns.cpu.Cpu = .{ .bus = undefined, .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    cpu.regs.xpsr |= @as(u32, in.nzcv) << 28;
    cpu.regs.pc = vectors.next;
    const instr: cpu_ns.instr.Instr = .{ .address = vectors.address, .hw1 = in.hw1, .size = 2 };
    const exec = svc.group.decode(instr) orelse return .{ .claimed = false };
    exec(&cpu, instr) catch return .{ .pc = 0xBAD0_BAD0 };
    return .{
        .raised = if (cpu.raised) |r| r else 0,
        .pc = cpu.regs.pc,
        .nzcv = @intCast(cpu.regs.xpsr >> 28),
    };
}

test "svc matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("svc", name);
    }
}
