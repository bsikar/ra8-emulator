//! MVE VMAXNMV, VMINNMV, VMAXNMAV and VMINNMAV (T1) on F16 and F32 lanes
//! (RA8EMU-23): fold the predicated lanes of Qm into the scalar in Rda.
//! hw1 is 111 sz 1110 1110 11 nma 0 and hw2 is Rda 1111 op 0 M 0 Qm 0, per
//! QEMU's mve.decode and LLVM's assembler: sz=1 is F16, bit 1 clear is the
//! absolute-value (A) form and op=1 is min. These sit at size 11 of the
//! integer VMAXV encoding, which mve_vmaxv.zig leaves alone. M set and Rda
//! of 13 or 15 (UNPREDICTABLE) stay unclaimed. The fold is in
//! src/chip/core/cpu/mve/float/minmax/minmax.zig; an F16 result is zero-extended.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const fpu = @import("../../../fpu/all.zig");
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.float.Size;
const Which = fpu.minmax.Which;

pub const group: op.Group = .{ .name = "mve_float_maxnmv", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with sz (bit 12) and the non-A bit (1) masked out.
    pub const hw1: u16 = 0xEEEC;
    pub const hw1_mask: u16 = 0xEFFD;
    /// hw2 with Rda (15:12), op (7) and Qm (3:1) masked out; M must be clear.
    pub const hw2: u16 = 0x0F00;
    pub const hw2_mask: u16 = 0x0F71;
};

/// The fields one encoding names.
pub const Fields = struct { rda: u4, qm: u3, size: Size, which: Which, abs: bool };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const rda: u4 = @intCast(instr.hw2 >> 12);
    if (rda == 13 or rda == 15) return null;
    return .{
        .rda = rda,
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .size = if (instr.hw1 >> 12 & 1 == 1) .half else .word,
        .which = if (instr.hw2 >> 7 & 1 == 1) .min else .max,
        .abs = instr.hw1 >> 1 & 1 == 0,
    };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const m = mve.qreg.read(&cpu.fp.bank, f.qm);
    const mask = mve_beats.mask(cpu);
    const r = mve.float.minmax.reduce(cpu.regs.get(f.rda), m, f.size, f.which, f.abs, mask, &cpu.fp.fpscr);
    cpu.regs.set(f.rda, r);
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const maxnmv = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = maxnmv.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

// q1 = {1, -5, 3, quiet NaN} as F32.
fn loaded(r0: u32) test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x7FC00000_40400000_C0A00000_3F800000);
    cpu.regs.set(0, r0);
    return cpu;
}

test "F32 folds from r0 = 2.0, a quiet NaN lane losing to the number" {
    const cases = [_]struct { hw1: u16, hw2: u16, out: u32 }{
        .{ .hw1 = 0xEEEE, .hw2 = 0x0F02, .out = 0x40400000 }, // vmaxnmv: 3
        .{ .hw1 = 0xEEEE, .hw2 = 0x0F82, .out = 0xC0A00000 }, // vminnmv: -5
        .{ .hw1 = 0xEEEC, .hw2 = 0x0F02, .out = 0x40A00000 }, // vmaxnmav: 5
        .{ .hw1 = 0xEEEC, .hw2 = 0x0F82, .out = 0x3F800000 }, // vminnmav: 1
    };
    for (cases) |c| {
        var cpu = loaded(0x40000000);
        try run(&cpu, c.hw1, c.hw2);
        try std.testing.expectEqual(c.out, cpu.regs.get(0));
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ioc);
    }
}

test "vminnmav.f32 keeps the scalar's sign: r0 = -7.0 stays" {
    var cpu = loaded(0xC0E00000);
    try run(&cpu, 0xEEEC, 0x0F82);
    try std.testing.expectEqual(@as(u32, 0xC0E00000), cpu.regs.get(0));
}

test "F16: vmaxnmv.f16 r12, q7 zero-extends; vminnmav.f16 lr, q3" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, 0x3C00_3C00_3C00_4400_3C00_3C00_3C00_3C00);
    cpu.regs.set(12, 0xFFFF_4000);
    try run(&cpu, 0xFEEE, 0xCF0E);
    try std.testing.expectEqual(@as(u32, 0x4400), cpu.regs.get(12));
    test_qreg.write(&cpu.fp.bank, 3, 0xC000_C000_C000_C000_C000_C000_C000_C000);
    cpu.regs.set(14, 0x3C00);
    try run(&cpu, 0xFEEC, 0xEF86);
    try std.testing.expectEqual(@as(u32, 0x3C00), cpu.regs.get(14));
}

test "the table routes every form here, not to the integer VMAXV" {
    for ([_][2]u16{
        .{ 0xEEEE, 0x0F02 }, .{ 0xEEEE, 0x0F82 }, .{ 0xEEEC, 0x0F02 },
        .{ 0xEEEC, 0x0F82 }, .{ 0xFEEE, 0xCF0E }, .{ 0xFEEC, 0xEF86 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_maxnmv", hit.group);
    }
}

test "unclaimed: M set, Rda 13 or 15, bit 0 of hw1 set" {
    try std.testing.expect(maxnmv.fields(wide(0xEEEE, 0x0F22)) == null);
    try std.testing.expect(maxnmv.fields(wide(0xEEEE, 0xDF02)) == null);
    try std.testing.expect(maxnmv.fields(wide(0xEEEE, 0xFF02)) == null);
    try std.testing.expect(maxnmv.fields(wide(0xEEEF, 0x0F02)) == null);
}
