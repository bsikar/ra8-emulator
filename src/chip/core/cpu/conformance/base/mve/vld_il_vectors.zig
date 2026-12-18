//! Conformance vectors for the decode group `mve.vld_il` (RA8EMU-278): the
//! interleaving VLD20/VLD21, VLD40..VLD43, VST20/VST21 and VST40..VST43
//! {Qd..Qd+n-1}, [Rn]{!}. Expected values are worked from the Arm ARM
//! (DDI0553) pseudocode: each pattern moves four words, one per beat, at
//! the pattern's byte offsets from Rn, and memory element j of the 32 or 64
//! bytes belongs to register j mod n, element j / n. Each beat checks
//! alignment to the element size (MemA) and faults before it reaches
//! memory, unmapped outside the RAM: a faulting load leaves the registers
//! and Rn alone, a faulting store keeps what it already wrote. The
//! instructions are not predicated and leave VPR alone; beats EPSR.ECI marks
//! done are skipped. Writeback adds 32 (VLD2/VST2) or 64 (VLD4/VST4) to Rn.
//! The RAM window at 0x2000_0200 starts as `fill`. Q8 and above, a list past
//! Q7, size 11, a pattern past the list, a PC base, SP with writeback,
//! flipped fixed bits and the 16-bit space are unclaimed.
const std = @import("std");

const defs = @import("vld_il_types.zig");

const chip_root = @import("../../../../../root.zig");
const fixture = @import("../../../exception/test_ram.zig");

const vector = defs.vector;
const Fault = defs.Fault;
const In = defs.In;
const Out = defs.Out;
const window = defs.window;
const fill = defs.fill;
const none = defs.none;

const all = forms ++ predicated ++ unclaimed;

const forms_01 = @import("vld_il_forms_01.zig");
const forms_02 = @import("vld_il_forms_02.zig");
const forms_03 = @import("vld_il_forms_03.zig");

const forms = forms_01.values ++
    forms_02.values ++
    forms_03.values;

const predicated_01 = @import("vld_il_predicated_01.zig");

const predicated = predicated_01.values;

const unclaimed_01 = @import("vld_il_unclaimed_01.zig");

const unclaimed = unclaimed_01.values;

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

/// How many registers of the list exist: two or four from Qd, cut at Q7.
fn count(in: vectors.In) usize {
    const n: usize = if (in.hw2 & 1 == 1) 4 else 2;
    return @min(n, 8 - @as(usize, in.hw2 >> 13));
}

fn qreg(in: vectors.In, r: usize) u3 {
    return @intCast(@as(usize, in.hw2 >> 13) + r);
}

fn observe(cpu: *Cpu, ram: *fixture.Ram, in: vectors.In, fault: vectors.Fault) vectors.Out {
    const offset = vectors.window - fixture.base;
    var out: vectors.Out = .{ .fault = fault, .rn = cpu.regs.get(@intCast(in.hw1 & 0xF)), .vpr = @bitCast(cpu.fp.vpr) };
    for (0..4) |j| {
        out.mem[j] = std.mem.readInt(u128, ram.bytes[offset + 16 * j ..][0..16], .little);
    }
    for (0..count(in)) |r| {
        out.q[r] = readQ(cpu, qreg(in, r));
    }
    return out;
}

fn run(in: vectors.In) vectors.Out {
    var ram: fixture.Ram = .{};
    const offset = vectors.window - fixture.base;
    for (0..64) |i| {
        ram.bytes[offset + i] = vectors.fill(i);
    }
    var cpu: Cpu = .{ .bus = ram.view(), .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    for (0..count(in)) |r| {
        writeQ(&cpu, qreg(in, r), in.q[r]);
    }
    cpu.fp.vpr = @bitCast(in.vpr);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, in.it);
    const rn: u4 = @intCast(in.hw1 & 0xF);
    if (rn != 15) cpu.regs.set(rn, in.base);
    const instr: cpu_ns.instr.Instr = .{
        .address = 0x2000_0100,
        .hw1 = in.hw1,
        .hw2 = in.hw2,
        .size = @intCast(in.size),
    };
    const exec = cpu_ns.ops.mve.vld_il.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| return observe(&cpu, &ram, in, faultOf(err));
    return observe(&cpu, &ram, in, .none);
}

test "mve_vld_il matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("mve_vld_il", name);
    }
}
