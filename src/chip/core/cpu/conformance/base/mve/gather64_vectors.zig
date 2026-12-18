//! Conformance vectors for the decode group `mve_gather64` (RA8EMU-278):
//! the 64-bit gather VLDRD.U64 and scatter VSTRD.64 [Rn, Qm{, uxtw #3}].
//! Expected values are worked from the Arm ARM (DDI0553) pseudocode: each
//! doubleword moves as two word beats, the low word of its Qm doubleword
//! (scaled by 8 under uxtw #3) offsets Rn, the high beat sits four bytes
//! above, and only the low 32 bits of the offset reach the address. Each
//! beat is a word MemA access that faults (unaligned, or unmapped outside
//! the RAM) before reaching memory: a faulting load leaves Qd and VPR
//! alone, and a faulting scatter keeps what it already wrote. Each beat
//! runs under its own predicate bit (VPT, the loop tail, EPSR.ECI); a load
//! zeroes inactive beats and keeps the ones ECI says already ran, a store
//! skips them, and an inactive beat never faults. Rn is never written. The
//! RAM window at 0x2000_0200 starts as `fill`. A load whose Qd is Qm, a PC
//! base, a load with U clear, a store with U set, Q8 and above, flipped
//! fixed bits and the 16-bit space are unclaimed.
const std = @import("std");

const defs = @import("gather64_types.zig");

const chip_root = @import("../../../../../root.zig");
const fixture = @import("../../../exception/test_ram.zig");

const V = defs.V;
const vec = defs.vec;

const vector = defs.vector;
const Fault = defs.Fault;
const In = defs.In;
const Out = defs.Out;
const window = defs.window;
const fill = defs.fill;
const none = defs.none;

const all = forms ++ predicated ++ unclaimed;

const forms_01 = @import("gather64_forms_01.zig");
const forms_02 = @import("gather64_forms_02.zig");

const forms = forms_01.values ++
    forms_02.values;

const predicated_01 = @import("gather64_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed = [_]V{
    vec("a load whose qd is qm is unclaimed", .{ .hw1 = 0xFC91, .hw2 = 0x4FD4, .base = 0x20000200 }, none),
    vec("a pc base is unclaimed", .{ .hw1 = 0xFC9F, .hw2 = 0x4FD6, .base = 0x00000000 }, none),
    vec("a load with u clear has no signed form", .{ .hw1 = 0xEC91, .hw2 = 0x4FD6, .base = 0x20000200 }, none),
    vec("a store with u set is unclaimed", .{ .hw1 = 0xFC81, .hw2 = 0x4FD6, .base = 0x20000200 }, none),
    vec("d set would name q8 and is unclaimed", .{ .hw1 = 0xFCD1, .hw2 = 0x4FD6, .base = 0x20000200 }, none),
    vec("m set would name q8 and is unclaimed", .{ .hw1 = 0xFC91, .hw2 = 0x4FF6, .base = 0x20000200 }, none),
    vec("hw1 bit 5 set is unclaimed", .{ .hw1 = 0xFCB1, .hw2 = 0x4FD6, .base = 0x20000200 }, none),
    vec("hw2 bit 12 set is unclaimed", .{ .hw1 = 0xFC91, .hw2 = 0x5FD6, .base = 0x20000200 }, none),
    vec("hw2 bit 4 clear is unclaimed", .{ .hw1 = 0xFC91, .hw2 = 0x4FC6, .base = 0x20000200 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xFC91, .hw2 = 0x4FD6, .base = 0x20000200, .size = 2 }, none),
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

fn faultOf(err: anyerror) vectors.Fault {
    return switch (err) {
        error.Unaligned => .unaligned,
        error.Unmapped => .unmapped,
        else => .other,
    };
}

fn observe(cpu: *Cpu, ram: *fixture.Ram, in: vectors.In, fault: vectors.Fault) vectors.Out {
    const offset = vectors.window - fixture.base;
    var mem: [4]u128 = undefined;
    for (0..4) |j| {
        mem[j] = std.mem.readInt(u128, ram.bytes[offset + 16 * j ..][0..16], .little);
    }
    return .{
        .fault = fault,
        .qd = readQ(cpu, @intCast(in.hw2 >> 13 & 7)),
        .rn = cpu.regs.get(@intCast(in.hw1 & 0xF)),
        .mem = mem,
        .vpr = @bitCast(cpu.fp.vpr),
    };
}

fn run(in: vectors.In) vectors.Out {
    var ram: fixture.Ram = .{};
    const offset = vectors.window - fixture.base;
    for (0..64) |i| {
        ram.bytes[offset + i] = vectors.fill(i);
    }
    var cpu: Cpu = .{ .bus = ram.view(), .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    writeQ(&cpu, @intCast(in.hw2 >> 13 & 7), in.qd);
    writeQ(&cpu, @intCast(in.hw2 >> 1 & 7), in.qm);
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr = @bitCast(in.fpscr);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const rn: u4 = @intCast(in.hw1 & 0xF);
    if (rn != 15) cpu.regs.set(rn, in.base);
    const instr: cpu_ns.instr.Instr = .{
        .address = 0x2000_0100,
        .hw1 = in.hw1,
        .hw2 = in.hw2,
        .size = @intCast(in.size),
    };
    const exec = cpu_ns.ops.mve.gather64.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| return observe(&cpu, &ram, in, faultOf(err));
    return observe(&cpu, &ram, in, .none);
}

test "mve_gather64 matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_gather64", name);
    }
}
