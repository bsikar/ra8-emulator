//! MVE VQDMLAH, VQRDMLAH, VQDMLASH and VQRDMLASH (vector by scalar, T1),
//! predicated by VPR (RA8EMU-25). Per LLVM's assembler and QEMU's
//! mve.decode: hw1 1110 1110 0 D size Qn 0 and hw2 Qda S 1110 N 1 R' 0 Rm,
//! S selecting the ASH (scalar addend) forms and bits 6:4 100 for the
//! rounding forms, 110 for the plain ones. Qda is read and written, and
//! FPSCR.QC is set only from lanes the VPT block leaves active. Size 11, D
//! or N set (Q8+), and Rm of SP or PC stay unclaimed. Lane semantics are in
//! src/chip/core/cpu/mve/int/mul/mul.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const mve_int = @import("int.zig");
const op = @import("../../../op.zig");
const pair = @import("pair.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.qreg.Size;
const DoublingForm = mve.int.mul.DoublingForm;

pub const group: op.Group = .{ .name = "mve_int_vqdmlah", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with size (5:4) and Qn (3:1) masked out; U, D and bit 0 clear.
    pub const hw1_mask: u16 = 0xFFC1;
    pub const hw1: u16 = 0xEE00;
    /// hw2 with Qda (15:13) and Rm (3:0) masked out.
    pub const hw2_mask: u16 = 0x1FF0;
    pub const vqrdmlah: u16 = 0x0E40;
    pub const vqrdmlash: u16 = 0x1E40;
    pub const vqdmlah: u16 = 0x0E60;
    pub const vqdmlash: u16 = 0x1E60;
};

/// The form an encoding names, or null when this group does not claim it.
pub fn formOf(instr: Instr) ?DoublingForm {
    const e = encodings;
    return switch (instr.hw2 & e.hw2_mask) {
        e.vqrdmlah => .{ .round = true },
        e.vqrdmlash => .{ .scalar_addend = true, .round = true },
        e.vqdmlah => .{},
        e.vqdmlash => .{ .scalar_addend = true },
        else => null,
    };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const rm = instr.hw2 & 0xF;
    if (rm == 13 or rm == 15) return null;
    _ = formOf(instr) orelse return null;
    return switch (size) {
        0 => execFor(.byte),
        1 => execFor(.half),
        else => execFor(.word),
    };
}

fn execFor(comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const form = formOf(instr).?;
            const qda: u3 = @intCast(instr.hw2 >> 13);
            const qn: u3 = @intCast(instr.hw1 >> 1 & 7);
            const scalar = cpu.regs.get(@intCast(instr.hw2 & 0xF));
            const da = mve.qreg.read(&cpu.fp.bank, qda);
            const n = mve.qreg.read(&cpu.fp.bank, qn);
            const result = mve.int.mul.doublingMultiplyAccumulateHigh(da, n, scalar, size, form);
            const live = pair.activeLanes(mve_beats.mask(cpu), size);
            if (mve.int.mul.doublingMultiplyAccumulateHigh(
                da & live,
                n & live,
                scalar,
                size,
                form,
            ).saturated) cpu.fp.fpscr.qc = 1;
            mve_int.writePredicated(cpu, qda, result.value);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_vqdmlah = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = test_vqdmlah.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "vqdmlah.s8 q0, q1, r2 adds the doubled product's top half to Qda" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x05);
    test_qreg.write(&cpu.fp.bank, 1, 0x40);
    cpu.regs.set(2, 0x02);
    try run(&cpu, 0xEE02, 0x0E62);
    try std.testing.expectEqual(@as(u128, 0x06), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "vqdmlah.s8 saturates and sets QC" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x7F);
    test_qreg.write(&cpu.fp.bank, 1, 0x80);
    cpu.regs.set(2, 0x80);
    try run(&cpu, 0xEE02, 0x0E62);
    try std.testing.expectEqual(@as(u32, 0x7F), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 0), .byte, 0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
}

test "vqdmlash.s32 q0, q1, r2 multiplies by Qda and adds the scalar" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x4000_0000);
    test_qreg.write(&cpu.fp.bank, 1, 0x4000_0000);
    cpu.regs.set(2, 3);
    try run(&cpu, 0xEE22, 0x1E62);
    try std.testing.expectEqual(@as(u32, 0x2000_0003), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 0), .word, 0));
}

test "vqrdmlash.s8 q7, q6, r12 reads every register field and rounds" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, 0x01);
    test_qreg.write(&cpu.fp.bank, 6, 0x40);
    cpu.regs.set(12, 0);
    try run(&cpu, 0xEE0C, 0xFE4C);
    try std.testing.expectEqual(@as(u32, 1), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 7), .byte, 0));
}

test "a masked-off lane neither changes nor sets QC" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x7F);
    test_qreg.write(&cpu.fp.bank, 1, 0x80);
    cpu.regs.set(2, 0x80);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0xFFFE }, 0b1000);
    try run(&cpu, 0xEE02, 0x0E62);
    try std.testing.expectEqual(@as(u32, 0x7F), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 0), .byte, 0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
    try std.testing.expect(!vpt.inBlock(cpu.fp.vpr));
}

test "the table routes all four here" {
    for ([_][2]u16{
        .{ 0xEE02, 0x0E62 },
        .{ 0xEE12, 0x0E42 },
        .{ 0xEE22, 0x1E62 },
        .{ 0xEE0C, 0xFE4C },
        .{ 0xEE2A, 0x6E69 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int_vqdmlah", hit.group);
    }
}

test "unclaimed: size 11, D or N set, Rm of SP or PC, VMLA's bit 0" {
    try std.testing.expect(test_vqdmlah.group.decode(wide(0xEE32, 0x0E62)) == null);
    try std.testing.expect(test_vqdmlah.group.decode(wide(0xEE42, 0x0E62)) == null);
    try std.testing.expect(test_vqdmlah.group.decode(wide(0xEE02, 0x0EE2)) == null);
    try std.testing.expect(test_vqdmlah.group.decode(wide(0xEE02, 0x0E6D)) == null);
    try std.testing.expect(test_vqdmlah.group.decode(wide(0xEE02, 0x0E6F)) == null);
    try std.testing.expect(test_vqdmlah.group.decode(wide(0xEE03, 0x0E62)) == null);
}
