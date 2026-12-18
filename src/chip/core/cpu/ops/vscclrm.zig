//! VSCCLRM (T1 double, T2 single), Armv8.1-M: zero a run of FP registers
//! and VPR, as the Secure-to-Non-secure veneers do before BXNS. It sits in
//! the VLDMIA space with Rn = PC. hw2[8] picks doubles: d = D:Vd and imm8/2
//! registers; clear, singles: d = Vd:D and imm8 registers. An empty run
//! clears VPR alone.
//!
//! With FPCCR.ASPEN set and CONTROL_S.SFPA clear there is no Secure FP
//! context to scrub, so the instruction is a NOP: no ExecuteFPCheck, no
//! context creation, nothing cleared. Otherwise ExecuteFPCheck runs first.
//! A veneer whose Secure callee used no FP reaches its VSCCLRM this way, and
//! CONTROL has to come out unchanged (RA8EMU-372).
//!
//! VSCCLRM is UNDEFINED in Non-secure state (RA8EMU-549); that check comes
//! before the NOP case. The CPACR NOCP check is RA8EMU-145, the same gap
//! the other FP groups have.
//!
//! Left unclaimed (UNPREDICTABLE): a run past S31 or D15, and an odd imm8
//! in the double form.
const std = @import("std");

const control_bits = @import("../regs.zig").control_bits;
const Cpu = @import("../cpu.zig").Cpu;
const fp_gate = @import("fp/gate.zig");
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    /// hw1 with D ([6]) masked out.
    pub const mask: u16 = 0xFFBF;
    pub const vscclrm: u16 = 0xEC9F;
    pub const d_bit: u16 = 1 << 6;
    /// hw2[11:9] = 0b101, the FP register-transfer coprocessor space.
    pub const hw2_mask: u16 = 0x0E00;
    pub const hw2_fixed: u16 = 0x0A00;
    pub const double: u16 = 1 << 8;
};

pub const group: op.Group = .{ .name = "vscclrm", .decode = decode };

/// The single-precision registers a VSCCLRM clears: first and count.
pub const Run = struct { first: u6, count: u6 };

/// The run an encoding clears, or null when it is not VSCCLRM or is
/// UNPREDICTABLE.
pub fn run(instr: Instr) ?Run {
    if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.vscclrm) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2_fixed) return null;
    const d: u1 = @intFromBool(instr.hw1 & encodings.d_bit != 0);
    const vd: u6 = @intCast(instr.hw2 >> 12);
    const imm8: u8 = @truncate(instr.hw2);
    if (instr.hw2 & encodings.double != 0) {
        if (imm8 & 1 != 0) return null;
        const first: u6 = @as(u6, d) << 4 | vd;
        if (@as(u8, first) + imm8 / 2 > 16) return null;
        return .{ .first = first * 2, .count = @intCast(imm8) };
    }
    const first: u6 = vd << 1 | d;
    if (@as(u8, first) + imm8 > 32) return null;
    return .{ .first = first, .count = @intCast(imm8) };
}

fn decode(instr: Instr) ?op.Exec {
    return if (run(instr) != null) exec else null;
}

/// True when VSCCLRM has no Secure FP context to clear and does nothing.
pub fn idle(cpu: *const Cpu) bool {
    return cpu.fp.context.fpccr.aspen == 1 and cpu.regs.control & control_bits.sfpa == 0;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    if (cpu.banked.current != .secure) return error.Undefined;
    if (idle(cpu)) return;
    try fp_gate.check(cpu);
    const r = run(instr).?;
    var i: u6 = 0;
    while (i < r.count) : (i += 1) {
        cpu.fp.bank.writeS(@intCast(r.first + i), 0);
    }
    cpu.fp.vpr = .{};
}

const test_vscclrm = @This();

const table = chip_root.core.cpu.ops.table;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_exec(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    try test_vscclrm.group.decode(wide(hw1, hw2)).?(cpu, wide(hw1, hw2));
}

const test_sfpa = chip_root.core.cpu.regs.control_bits.sfpa;

/// A core with every S register non-zero, VPR set, and an active Secure FP
/// context (CONTROL.SFPA), so VSCCLRM has something to clear.
fn filled(ram: *fixture.Ram) !test_Cpu {
    var cpu = try fixture.boot(ram);
    cpu.regs.control |= test_sfpa;
    var n: u6 = 0;
    while (n < 32) : (n += 1) {
        cpu.fp.bank.writeS(@intCast(n), 0x3F80_0000 + @as(u32, n));
    }
    cpu.fp.vpr = @bitCast(@as(u32, 0x00FF_ABCD));
    return cpu;
}

/// Each S register is zero inside [first, first + count) and untouched
/// outside it, and VPR is zero.
fn expectCleared(cpu: *const test_Cpu, first: u6, count: u6) !void {
    var n: u6 = 0;
    while (n < 32) : (n += 1) {
        const inside = n >= first and n < first + count;
        const want: u32 = if (inside) 0 else 0x3F80_0000 + @as(u32, n);
        try std.testing.expectEqual(want, cpu.fp.bank.readS(@intCast(n)));
    }
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(cpu.fp.vpr)));
}

test "vscclrm {vpr} clears VPR alone" {
    var ram: fixture.Ram = .{};
    var cpu = try filled(&ram);
    try test_exec(&cpu, 0xEC9F, 0x0B00);
    try expectCleared(&cpu, 0, 0);
}

test "single runs: s0-s15 (the ra8_nsc veneer), s1, s31, s0-s31" {
    const cases = [_]struct { hw1: u16, hw2: u16, first: u6, count: u6 }{
        .{ .hw1 = 0xEC9F, .hw2 = 0x0A10, .first = 0, .count = 16 },
        .{ .hw1 = 0xECDF, .hw2 = 0x0A01, .first = 1, .count = 1 },
        .{ .hw1 = 0xECDF, .hw2 = 0xFA01, .first = 31, .count = 1 },
        .{ .hw1 = 0xEC9F, .hw2 = 0x0A20, .first = 0, .count = 32 },
    };
    for (cases) |c| {
        var ram: fixture.Ram = .{};
        var cpu = try filled(&ram);
        try test_exec(&cpu, c.hw1, c.hw2);
        try expectCleared(&cpu, c.first, c.count);
    }
}

test "double runs: d0-d7 and d8-d15" {
    var ram: fixture.Ram = .{};
    var cpu = try filled(&ram);
    try test_exec(&cpu, 0xEC9F, 0x0B10);
    try expectCleared(&cpu, 0, 16);
    var ram2: fixture.Ram = .{};
    var cpu2 = try filled(&ram2);
    try test_exec(&cpu2, 0xEC9F, 0x8B10);
    try expectCleared(&cpu2, 16, 16);
}

test "runs past the bank and odd double counts stay unclaimed" {
    const unclaimed = [_][2]u16{
        .{ 0xECDF, 0xFA02 }, // s31 plus one
        .{ 0xEC9F, 0x0A21 }, // 33 singles
        .{ 0xEC9F, 0x8B12 }, // d8 plus nine
        .{ 0xEC9F, 0x0B03 }, // odd imm8, double
        .{ 0xECDF, 0x0B02 }, // d16
    };
    for (unclaimed) |e| {
        try std.testing.expect(test_vscclrm.group.decode(wide(e[0], e[1])) == null);
    }
}

test "the table routes the veneer's vscclrm to this group alone" {
    var claimed: usize = 0;
    for (table.groups) |g| {
        if (g.decode(wide(0xEC9F, 0x0A10)) == null) continue;
        claimed += 1;
        try std.testing.expectEqualStrings("vscclrm", g.name);
    }
    try std.testing.expectEqual(@as(usize, 1), claimed);
}

test "vscclrm with ASPEN set and SFPA clear is a NOP" {
    var ram: fixture.Ram = .{};
    var cpu = try filled(&ram);
    cpu.regs.control &= ~test_sfpa;
    const control = cpu.regs.control;
    try std.testing.expect(test_vscclrm.idle(&cpu));
    try test_exec(&cpu, 0xEC9F, 0x0A10);
    var n: u6 = 0;
    while (n < 32) : (n += 1) {
        try std.testing.expectEqual(0x3F80_0000 + @as(u32, n), cpu.fp.bank.readS(@intCast(n)));
    }
    try std.testing.expectEqual(@as(u32, 0x00FF_ABCD), @as(u32, @bitCast(cpu.fp.vpr)));
    try std.testing.expectEqual(control, cpu.regs.control);
}

test "vscclrm with ASPEN clear clears even without SFPA" {
    var ram: fixture.Ram = .{};
    var cpu = try filled(&ram);
    cpu.regs.control &= ~test_sfpa;
    cpu.fp.context.fpccr.aspen = 0;
    try std.testing.expect(!test_vscclrm.idle(&cpu));
    try test_exec(&cpu, 0xEC9F, 0x0A10);
    try expectCleared(&cpu, 0, 16);
}
