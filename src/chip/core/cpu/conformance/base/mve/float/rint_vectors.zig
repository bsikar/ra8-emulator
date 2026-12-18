//! Conformance vectors for the decode group `mve.float.rint` (RA8EMU-278):
//! VRINTN, VRINTX, VRINTA, VRINTZ, VRINTM and VRINTP on F32 and F16 lanes.
//! Expected values are worked from the Arm ARM (DDI0553) pseudocode:
//! FPRoundInt under StandardFPSCRValue (DN and FZ set whatever FPSCR holds,
//! FZ16 left clear here). N and X round to nearest even, A to nearest with
//! ties away, Z toward zero, M toward -inf and P toward +inf; only X raises
//! IXC, and only when the value changed. A NaN gives the default NaN (IOC
//! for a signalling one), zeros and infinities return themselves, an F32
//! denormal flushes to a signed zero with IDC, and a zero result keeps the
//! operand's sign. A lane is computed when any of its bytes is in the mask
//! (VPT, loop tail, EPSR.ECI), its flags count only when its first byte is,
//! and the result merges byte by byte. Qd then Qm is written. Sizes 00 and
//! 11, ops 100 and 110, D or M set, flipped fixed bits and the 16-bit space
//! are left unclaimed.
const std = @import("std");

const defs = @import("rint_types.zig");

const chip_root = @import("../../../../../../root.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const In = defs.In;
const Out = defs.Out;
const none = defs.none;

const all = forms ++ predicated ++ unclaimed;

const forms_01 = @import("rint_forms_01.zig");
const forms_02 = @import("rint_forms_02.zig");

const forms = forms_01.values ++
    forms_02.values;

const predicated_01 = @import("rint_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed = [_]V{
    vec("size 00 is unclaimed", .{ .hw1 = 0xFFB2, .hw2 = 0x0444 }, none),
    vec("size 11 is unclaimed", .{ .hw1 = 0xFFBE, .hw2 = 0x0444 }, none),
    vec("op 100 is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0644 }, none),
    vec("op 110 is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0744 }, none),
    vec("d set is unclaimed", .{ .hw1 = 0xFFFA, .hw2 = 0x0444 }, none),
    vec("m set is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0464 }, none),
    vec("hw2[0] set is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0445 }, none),
    vec("hw2[12:10] other than 001 is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0C44 }, none),
    vec("hw2[4] set is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0454 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xFFBA, .hw2 = 0x0444, .size = 2 }, none),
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

fn readQ(cpu: *Cpu, n: u3) u128 {
    var out: u128 = 0;
    for (0..4) |k| {
        out |= @as(u128, cpu.fp.bank.readS(@as(u5, n) * 4 + @as(u5, @intCast(k)))) << @intCast(32 * k);
    }
    return out;
}

fn run(in: vectors.In) vectors.Out {
    var cpu: Cpu = .{ .bus = undefined };
    const qd: u3 = @intCast(in.hw2 >> 13);
    writeQ(&cpu, qd, in.qd);
    writeQ(&cpu, @intCast(in.hw2 >> 1 & 7), in.qm);
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr = @bitCast(in.fpscr);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const instr: cpu_ns.instr.Instr = .{ .address = 0x100, .hw1 = in.hw1, .hw2 = in.hw2, .size = @intCast(in.size) };
    const exec = cpu_ns.ops.mve.float.rint.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| @panic(@errorName(err));
    return .{
        .qd = readQ(&cpu, qd),
        .fpscr = @bitCast(cpu.fp.fpscr),
        .vpr = @bitCast(cpu.fp.vpr),
        .it = it_state.get(cpu.regs.xpsr),
    };
}

test "mve_float_rint matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_float_rint", name);
    }
}
