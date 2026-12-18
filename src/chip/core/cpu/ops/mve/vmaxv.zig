//! MVE VMAXV, VMINV, VMAXAV and VMINAV (T1) into the decoder (RA8EMU-25).
//! Per LLVM's assembler and QEMU's mve.decode: hw1 111U 1110 1110 size op
//! with op 10 for VMAXV/VMINV and 00 for VMAXAV/VMINAV (U clear only);
//! hw2 Rda 1111 min 0 M 0 Qm 0. Size 11 is the floating-point VMAXNMV
//! family and stays unclaimed, as do M set and Rda of 13 or 15
//! (UNPREDICTABLE). The fold reads the VPT element mask and the instruction
//! advances the block.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Size = mve.qreg.Size;
const Form = mve.reduce.minmax.Form;

pub const group: op.Group = .{ .name = "mve_vmaxv", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// U, size and op masked out.
    pub const hw1_mask: u16 = 0xEFF0;
    pub const hw1: u16 = 0xEEE0;
    /// Rda, the min bit and Qm masked out; M must be clear.
    pub const hw2_mask: u16 = 0x0F71;
    pub const hw2: u16 = 0x0F00;
};

pub const Fields = struct { size: Size, form: Form };

/// The size and form an encoding names, or null when this group does not
/// claim it.
pub fn fieldsOf(instr: Instr) ?Fields {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const rda = instr.hw2 >> 12;
    if (rda == 13 or rda == 15) return null;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    const size: Size = switch (instr.hw1 >> 2 & 3) {
        0 => .byte,
        1 => .half,
        2 => .word,
        else => return null,
    };
    const abs = switch (instr.hw1 & 3) {
        0b10 => false,
        0b00 => true,
        else => return null,
    };
    if (abs and unsigned) return null;
    const kind: mve.reduce.minmax.Kind = if (instr.hw2 >> 7 & 1 == 1) .min else .max;
    return .{ .size = size, .form = .{ .kind = kind, .unsigned = unsigned, .abs = abs } };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fieldsOf(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fieldsOf(instr).?;
    const rda: u4 = @intCast(instr.hw2 >> 12);
    const qm = mve.qreg.read(&cpu.fp.bank, @intCast(instr.hw2 >> 1 & 7));
    const mask = mve_beats.mask(cpu);
    cpu.regs.set(rda, mve.reduce.minmax.maxminv(cpu.regs.get(rda), qm, f.size, mask, f.form));
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const vmaxv = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = vmaxv.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

const a: u128 = 0x80000000_7FFFFFFF_00FF7F80_FFFF0001;

test "vmaxv.s8 r1, q0 folds Rda with every byte" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, a);
    cpu.regs.set(1, 0x80);
    try run(&cpu, 0xEEE2, 0x1F00);
    try std.testing.expectEqual(@as(u32, 0x7F), cpu.regs.get(1));
}

test "vminv.u32 r12, q7 reads the Qm and Rda fields" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, a);
    cpu.regs.set(12, 0xFFFF_FFFF);
    try run(&cpu, 0xFEEA, 0xCF8E);
    try std.testing.expectEqual(@as(u32, 0x00FF_7F80), cpu.regs.get(12));
}

test "vmaxav.s8 r1, q0 and vminav.s16 r2, q3 take absolute values" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, a);
    test_qreg.write(&cpu.fp.bank, 3, a);
    try run(&cpu, 0xEEE0, 0x1F00);
    try std.testing.expectEqual(@as(u32, 0x80), cpu.regs.get(1));
    cpu.regs.set(2, 0xFFFF);
    try run(&cpu, 0xEEE4, 0x2F86);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(2));
}

test "inside a VPT block only active elements count and the block advances" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, a);
    cpu.regs.set(1, 0);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x00F0 }, 0b1000);
    try run(&cpu, 0xEEEA, 0x1F00);
    try std.testing.expectEqual(@as(u32, 0x00FF_7F80), cpu.regs.get(1));
    try std.testing.expect(!vpt.inBlock(cpu.fp.vpr));
}

test "the table routes all four here" {
    for ([_][2]u16{
        .{ 0xEEE2, 0x1F00 },
        .{ 0xFEE2, 0x1F00 },
        .{ 0xEEE2, 0x1F80 },
        .{ 0xEEE0, 0x1F00 },
        .{ 0xEEE4, 0x2F86 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_vmaxv", hit.group);
    }
}

test "unclaimed: the FP size, U with abs, Rda of 13 and 15, M set" {
    try std.testing.expect(vmaxv.group.decode(wide(0xEEEE, 0x1F00)) == null);
    try std.testing.expect(vmaxv.group.decode(wide(0xFEE0, 0x1F00)) == null);
    try std.testing.expect(vmaxv.group.decode(wide(0xEEE2, 0xDF00)) == null);
    try std.testing.expect(vmaxv.group.decode(wide(0xEEE2, 0xFF00)) == null);
    try std.testing.expect(vmaxv.group.decode(wide(0xEEE2, 0x1F20)) == null);
}
