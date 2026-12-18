//! MVE VCMP and VPT, integer forms T1-T6 (RA8EMU-25). hw1 is 1111 1110 0
//! M size Qn 1 and hw2 is mask[2:0] S 1111 fc1 R x 0 Qm:fc0 (vector, R=0,
//! x=0) or Rm (scalar, R=1, x=fc0), per LLVM's assembler. A zero block
//! mask is VCMP; any other is VPT, which opens a block with that mask once
//! the compare has written P0. As QEMU's do_vcmp reads the pseudocode, P0
//! takes the compare ANDed with the current element mask, then the block
//! advances. Size 3 is VPNOT, VPSEL and VPST, and the FP compares have
//! hw1 0xEE31 or 0xFE31, so neither is claimed. Rm of SP or PC is left
//! unclaimed. Lane semantics are in src/chip/core/cpu/mve/compare/compare.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;

const chip_root = @import("../../../../../root.zig");

pub const fp = @import("fp.zig");
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");
const scalar_ops = @import("../int/scalar.zig");
const vpst = @import("../vpst.zig");

const Size = mve.qreg.Size;

pub const group: op.Group = .{ .name = "mve_vcmp", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with M (6), size (5:4) and Qn (3:1) masked out.
    pub const hw1_mask: u16 = 0xFF81;
    pub const hw1: u16 = 0xFE01;
    /// hw2's fixed bits 11:8 and 4.
    pub const hw2_mask: u16 = 0x0F10;
    pub const hw2: u16 = 0x0F00;
    pub const scalar_bit: u16 = 0x0040;
};

/// The fields one VCMP or VPT encoding names.
pub const Fields = struct { qn: u3, qm: u3, rm: u4, scalar: bool, size: Size, cond: mve.compare.Cond, mask: u4 };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const scalar = instr.hw2 & encodings.scalar_bit != 0;
    const rm: u4 = @intCast(instr.hw2 & 0xF);
    if (scalar and (rm == 13 or rm == 15)) return null;
    if (!scalar and instr.hw2 & 0x0020 != 0) return null;
    const fc0 = if (scalar) instr.hw2 & 0x0020 != 0 else instr.hw2 & 1 != 0;
    return .{
        .qn = @intCast(instr.hw1 >> 1 & 7),
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .rm = rm,
        .scalar = scalar,
        .size = @fromBackingInt(@intCast(size)),
        .cond = mve.compare.condOf(instr.hw2 & 0x1000 != 0, fc0, instr.hw2 & 0x0080 != 0),
        .mask = vpst.mask(instr),
    };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const a = mve.qreg.read(&cpu.fp.bank, f.qn);
    const b = if (f.scalar) scalar_ops.splat(cpu.regs.get(f.rm), f.size) else mve.qreg.read(&cpu.fp.bank, f.qm);
    const pending = mve_beats.pending(cpu);
    const done = ~pending;
    cpu.fp.vpr.p0 = (cpu.fp.vpr.p0 & done) | (mve.compare.compare(a, b, f.size, f.cond) & mve_beats.mask(cpu));
    mve_beats.finish(cpu);
    if (f.mask != 0) cpu.fp.vpr = mve.vpt.openBeats(cpu.fp.vpr, f.mask, pending);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const vcmp = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = vcmp.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "vcmp.i8 eq, q0, q1 writes P0 and leaves no block open" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x0102);
    test_qreg.write(&cpu.fp.bank, 1, 0x0302);
    try test_run(&cpu, 0xFE01, 0x0F02);
    try std.testing.expectEqual(@as(u16, 0xFFFD), cpu.fp.vpr.p0);
    try std.testing.expect(!chip_root.core.cpu.mve.vpt.inBlock(cpu.fp.vpr));
}

test "vcmp.s32 gt, q7, r12 compares Qn against Rm signed" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, 0xFFFFFFFF_00000005);
    cpu.regs.set(12, 1);
    try test_run(&cpu, 0xFE2F, 0x1F6C);
    try std.testing.expectEqual(@as(u16, 0x000F), cpu.fp.vpr.p0);
}

test "vpt.u8 hi opens a one-instruction block" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x80);
    test_qreg.write(&cpu.fp.bank, 1, 0x7F);
    try test_run(&cpu, 0xFE41, 0x0F83);
    try std.testing.expectEqual(@as(u16, 0x0001), cpu.fp.vpr.p0);
    try std.testing.expectEqual(@as(u4, 0b1000), cpu.fp.vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0b1000), cpu.fp.vpr.mask23);
}

test "inside a block, VCMP clears the bytes the block masks off" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0x00FF }, 0b1000);
    try test_run(&cpu, 0xFE01, 0x0F02);
    try std.testing.expectEqual(@as(u16, 0x00FF), cpu.fp.vpr.p0);
    try std.testing.expect(!chip_root.core.cpu.mve.vpt.inBlock(cpu.fp.vpr));
}

test "VPT resumed after A0 retains completed P0 and opens the remaining mask" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x80);
    test_qreg.write(&cpu.fp.bank, 1, 0x7F);
    cpu.fp.vpr.p0 = 0xA55A;
    cpu.regs.xpsr = chip_root.core.cpu.it_state.put(cpu.regs.xpsr, 0x10);
    try test_run(&cpu, 0xFE41, 0x0F83);
    try std.testing.expectEqual(@as(u4, 0b1000), cpu.fp.vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0b1000), cpu.fp.vpr.mask23);
    try std.testing.expectEqual(@as(u16, 0x000A), cpu.fp.vpr.p0);
    try std.testing.expectEqual(@as(u8, 0), chip_root.core.cpu.it_state.get(cpu.regs.xpsr));
}

test "the table routes VCMP and VPT here" {
    for ([_][2]u16{
        .{ 0xFE11, 0x0F82 },
        .{ 0xFE21, 0x1F62 },
        .{ 0xFE61, 0x0F02 },
        .{ 0xFE61, 0xEF02 },
        .{ 0xFE51, 0x1F62 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_vcmp", hit.group);
    }
}

test "unclaimed: VPNOT, VPSEL, VPST, the FP compares, Rm SP, Qm 8+" {
    try std.testing.expect(vcmp.group.decode(wide(0xFE31, 0x0F4D)) == null);
    try std.testing.expect(vcmp.group.decode(wide(0xFE33, 0x0F05)) == null);
    try std.testing.expect(vcmp.group.decode(wide(0xFE71, 0x0F4D)) == null);
    try std.testing.expect(vcmp.group.decode(wide(0xEE31, 0x0F02)) == null);
    try std.testing.expect(vcmp.group.decode(wide(0xFE01, 0x0F4D)) == null);
    try std.testing.expect(vcmp.group.decode(wide(0xFE01, 0x0F22)) == null);
}
