//! The preload hints PLD, PLDW and PLI (RA8EMU-132): the immediate (T1
//! imm12, T2 negative imm8), literal and register forms. They are the
//! 32-bit byte loads with Rt = PC, hw1 = 1111 100 S U 0 W 1 Rn.
//!
//! A preload is a hint with no architectural effect, so the core makes no
//! bus access and raises no fault; the MPU and SAU never see it. The
//! halfword loads with Rt = PC (other than PLDW) are unallocated hints and
//! stay unclaimed, as do the register forms with Rm = SP or PC.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    /// hw1 with S ([8]), U ([7]), W ([5]) and Rn masked out: a byte load.
    pub const mask: u16 = 0xFE50;
    pub const match: u16 = 0xF810;
    pub const pli_bit: u16 = 0x0100;
    pub const imm12_bit: u16 = 0x0080;
    pub const w_bit: u16 = 0x0020;
    /// hw2[11:8] of the T2 form: P = 1, U = 0, W = 0.
    pub const t2_negative: u16 = 0x0C00;
};

pub const group: op.Group = .{ .name = "preload", .decode = decode };

pub const Kind = enum { pld, pldw, pli };

pub fn kind(instr: Instr) ?Kind {
    const e = encodings;
    if (instr.size != 4 or instr.hw2 >> 12 != 15) return null;
    if (instr.hw1 & e.mask != e.match) return null;
    const pli = instr.hw1 & e.pli_bit != 0;
    const w = instr.hw1 & e.w_bit != 0;
    if (pli and w) return null;
    if (instr.hw1 & 0xF == 15) {
        if (w) return null;
    } else if (instr.hw1 & e.imm12_bit == 0 and !lowForm(instr.hw2)) return null;
    return if (pli) .pli else if (w) .pldw else .pld;
}

/// The forms with U clear and Rn not PC: T2 negative imm8, or a register
/// offset with hw2[11:6] zero.
fn lowForm(hw2: u16) bool {
    if (hw2 & 0x0F00 == encodings.t2_negative) return true;
    if (hw2 & 0x0FC0 != 0) return false;
    const rm = hw2 & 0xF;
    return rm != 13 and rm != 15;
}

fn decode(instr: Instr) ?op.Exec {
    return if (kind(instr) == null) null else preload;
}

fn preload(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = cpu;
    _ = instr;
}

const test_preload = @This();

const test_Instr = chip_root.core.cpu.instr.Instr;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn expectKind(expected: test_preload.Kind, hw1: u16, hw2: u16) !void {
    try std.testing.expectEqual(@as(?test_preload.Kind, expected), test_preload.kind(wide(hw1, hw2)));
}

test "the immediate forms: T1 imm12 and T2 negative imm8" {
    try expectKind(.pld, 0xF890, 0xF010); // pld [r0, #16]
    try expectKind(.pldw, 0xF8B0, 0xF010); // pldw [r0, #16]
    try expectKind(.pli, 0xF990, 0xF010); // pli [r0, #16]
    try expectKind(.pld, 0xF810, 0xFC08); // pld [r0, #-8]
    try expectKind(.pldw, 0xF830, 0xFC08); // pldw [r0, #-8]
    try expectKind(.pli, 0xF910, 0xFC08); // pli [r0, #-8]
}

test "the literal forms, with U set and clear" {
    try expectKind(.pld, 0xF89F, 0xF010); // pld [pc, #16]
    try expectKind(.pld, 0xF81F, 0xF010); // pld [pc, #-16]
    try expectKind(.pli, 0xF99F, 0xF010); // pli [pc, #16]
    try expectKind(.pli, 0xF91F, 0xF010); // pli [pc, #-16]
}

test "the register forms" {
    try expectKind(.pld, 0xF810, 0xF021); // pld [r0, r1, lsl #2]
    try expectKind(.pldw, 0xF830, 0xF001); // pldw [r0, r1]
    try expectKind(.pli, 0xF910, 0xF031); // pli [r0, r1, lsl #3]
}

test "Rm of SP or PC, PLI with W, literal with W, other Rt and index forms stay unclaimed" {
    const cases = [_][2]u16{
        .{ 0xF810, 0xF00D }, // pld [r0, sp]
        .{ 0xF810, 0xF00F }, // pld [r0, pc]
        .{ 0xF930, 0xF010 }, // ldrsh pc: unallocated hint
        .{ 0xF8BF, 0xF010 }, // ldrh pc, literal: unallocated hint
        .{ 0xF890, 0xE010 }, // ldrb lr, [r0, #16]
        .{ 0xF810, 0xF910 }, // post-indexed byte load to pc
        .{ 0xF800, 0xF010 }, // a store
        .{ 0xF8D0, 0xF010 }, // ldr.w pc, [r0, #16]
    };
    for (cases) |c| {
        try std.testing.expect(test_preload.kind(wide(c[0], c[1])) == null);
    }
    try std.testing.expect(test_preload.kind(.{ .address = 0, .hw1 = 0xF890, .size = 2 }) == null);
}

test "a preload changes no register and makes no bus access, even at an unmapped address" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.set(0, 0xFFFF_0000); // nothing is mapped there
    cpu.regs.set(1, 0x40);
    const before = cpu.regs;
    const instrs = [_]test_Instr{ wide(0xF890, 0xF010), wide(0xF810, 0xF021), wide(0xF99F, 0xF010) };
    for (instrs) |instr| {
        try test_preload.group.decode(instr).?(&cpu, instr);
    }
    try std.testing.expectEqual(before, cpu.regs);
}
