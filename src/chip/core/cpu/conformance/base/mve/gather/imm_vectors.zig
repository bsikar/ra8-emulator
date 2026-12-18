//! Conformance vectors for the decode group `mve_gather_imm` (RA8EMU-278):
//! the vector-base VLDRW.U32, VLDRD.U64, VSTRW.32 and VSTRD.64
//! [Qm, #imm]{!}. Expected values are worked from the Arm ARM (DDI0553)
//! pseudocode: each Qm word (the even word of each doubleword pair for the
//! 64-bit forms) is a base moved by imm7 scaled by 4 (or 8), a doubleword's
//! high beat sits four bytes above, and with writeback every moved address,
//! predicated or not, replaces its Qm word. Each beat is a word MemA access
//! that faults (unaligned, or unmapped outside the RAM) before reaching
//! memory: a fault leaves Qd, Qm and VPR alone, and a faulting scatter
//! keeps what it already wrote. Each beat runs under its own predicate bit
//! (VPT, the loop tail, EPSR.ECI); a load zeroes inactive beats, a store
//! skips them, an inactive beat never faults, and the beats ECI says
//! already ran keep their old Qd and Qm. The RAM window at 0x2000_0200
//! starts as `fill`. A load whose Qd is Qm, Q8 and above, flipped fixed
//! bits and the 16-bit space are unclaimed.
const std = @import("std");

const defs = @import("imm_types.zig");

const chip_root = @import("../../../../../../root.zig");
const fixture = @import("../../../../exception/test_ram.zig");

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

const forms_01 = @import("imm_forms_01.zig");
const forms_02 = @import("imm_forms_02.zig");

const forms = forms_01.values ++
    forms_02.values;

const predicated_01 = @import("imm_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed = [_]V{
    vec("a load whose qd is qm is unclaimed", .{ .hw1 = 0xFDB6, .hw2 = 0x7E01 }, none),
    vec("d set would name q8 and is unclaimed", .{ .hw1 = 0xFDD6, .hw2 = 0x5E01 }, none),
    vec("hw2 bit 7 set would name q8 and is unclaimed", .{ .hw1 = 0xFD96, .hw2 = 0x5E81 }, none),
    vec("hw1 bit 0 set is unclaimed", .{ .hw1 = 0xFD97, .hw2 = 0x5E01 }, none),
    vec("hw1 bit 8 clear is unclaimed", .{ .hw1 = 0xFC96, .hw2 = 0x5E01 }, none),
    vec("hw2 bit 12 clear is unclaimed", .{ .hw1 = 0xFD96, .hw2 = 0x4E01 }, none),
    vec("hw2 bit 9 clear is unclaimed", .{ .hw1 = 0xFD96, .hw2 = 0x5C01 }, none),
    vec("the 16-bit space is unclaimed", .{ .hw1 = 0xFD96, .hw2 = 0x5E01, .size = 2 }, none),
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
        .qm = readQ(cpu, @intCast(in.hw1 >> 1 & 7)),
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
    writeQ(&cpu, @intCast(in.hw1 >> 1 & 7), in.qm);
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.fp.fpscr = @bitCast(in.fpscr);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    cpu.regs.set(14, in.lr);
    const instr: cpu_ns.instr.Instr = .{
        .address = 0x2000_0100,
        .hw1 = in.hw1,
        .hw2 = in.hw2,
        .size = @intCast(in.size),
    };
    const exec = cpu_ns.ops.mve.gather.imm.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| return observe(&cpu, &ram, in, faultOf(err));
    return observe(&cpu, &ram, in, .none);
}

test "mve_gather_imm matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_gather_imm", name);
    }
}
