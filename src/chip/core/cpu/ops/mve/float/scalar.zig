//! MVE VADD, VSUB, VMUL, VFMA and VFMAS on F16 and F32 lanes with Rm as
//! the second operand (by scalar), predicated by VPR (RA8EMU-23). hw1 is
//! 111s 1110 0 D 11 Qn B and hw2 is Qd T 111C N 1S0 Rm, per QEMU's
//! mve.decode and LLVM's assembler: s=1 is F16, and size 0b11 is what
//! keeps these apart from the integer by-scalar forms, which reject it.
//! B clear is VADD (T=0) and VSUB (T=1) with C=1; B set with C=0 is VMUL
//! (S=1), VFMA (T=0) and VFMAS (T=1). Rm of SP or PC is CONSTRAINED
//! UNPREDICTABLE and left unclaimed. The semantics are in
//! src/chip/core/cpu/mve/float/scalar/scalar.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.float.Size;

pub const group: op.Group = .{ .name = "mve_float_scalar", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with s (bit 12) and Qn (3:1) masked out: B clear, then B set.
    pub const hw1_mask: u16 = 0xEFF1;
    pub const add_sub_hw1: u16 = 0xEE30;
    pub const mul_fma_hw1: u16 = 0xEE31;
    /// hw2 with Qd (15:13) and Rm (3:0) masked out.
    pub const hw2_mask: u16 = 0x1FF0;
    pub const vadd: u16 = 0x0F40;
    pub const vsub: u16 = 0x1F40;
    pub const vmul: u16 = 0x0E60;
    pub const vfma: u16 = 0x0E40;
    pub const vfmas: u16 = 0x1E40;
};

pub const Kind = enum { vadd, vsub, vmul, vfma, vfmas };

/// Which instruction an encoding is, or null outside this group.
pub fn kindOf(instr: Instr) ?Kind {
    if (instr.size != 4) return null;
    const rm = instr.hw2 & 0xF;
    if (rm == 13 or rm == 15) return null;
    const e = encodings;
    const tail = instr.hw2 & e.hw2_mask;
    return switch (instr.hw1 & e.hw1_mask) {
        e.add_sub_hw1 => switch (tail) {
            e.vadd => .vadd,
            e.vsub => .vsub,
            else => null,
        },
        e.mul_fma_hw1 => switch (tail) {
            e.vmul => .vmul,
            e.vfma => .vfma,
            e.vfmas => .vfmas,
            else => null,
        },
        else => null,
    };
}

fn decode(instr: Instr) ?op.Exec {
    const kind = kindOf(instr) orelse return null;
    const half = instr.hw1 >> 12 & 1 == 1;
    return switch (kind) {
        inline else => |k| if (half) execFor(k, .half) else execFor(k, .word),
    };
}

fn execFor(comptime kind: Kind, comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const bank = &cpu.fp.bank;
            const qd: u3 = @intCast(instr.hw2 >> 13);
            const old = mve.qreg.read(bank, qd);
            const n = mve.qreg.read(bank, @intCast(instr.hw1 >> 1 & 7));
            const rm = cpu.regs.get(@intCast(instr.hw2 & 0xF));
            const mask = mve_beats.mask(cpu);
            const fpscr = &cpu.fp.fpscr;
            const result = switch (kind) {
                .vadd => mve.float.scalar.binary(old, n, rm, size, .add, mask, fpscr),
                .vsub => mve.float.scalar.binary(old, n, rm, size, .sub, mask, fpscr),
                .vmul => mve.float.scalar.binary(old, n, rm, size, .mul, mask, fpscr),
                .vfma => mve.float.scalar.fused(old, n, rm, size, .fma, mask, fpscr),
                .vfmas => mve.float.scalar.fused(old, n, rm, size, .fmas, mask, fpscr),
            };
            mve.qreg.write(bank, qd, result);
            mve_beats.finish(cpu);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_float_scalar = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_float_scalar.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

const ones: u128 = 0x3F800000_3F800000_3F800000_3F800000;

// q1 = {1, 2, 3, 4} as F32, low lane first, and r2 = 2.0.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x40800000_40400000_40000000_3F800000);
    cpu.regs.set(2, 0x40000000);
    return cpu;
}

test "vadd, vsub and vmul .f32 q0, q1, r2" {
    var cpu = loaded();
    try run(&cpu, 0xEE32, 0x0F42);
    try std.testing.expectEqual(@as(u128, 0x40C00000_40A00000_40800000_40400000), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xEE32, 0x1F42);
    try std.testing.expectEqual(@as(u128, 0x40000000_3F800000_00000000_BF800000), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xEE33, 0x0E62);
    try std.testing.expectEqual(@as(u128, 0x41000000_40C00000_40800000_40000000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vfma is d + n*r2 and vfmas is d*n + r2" {
    var cpu = loaded();
    test_qreg.write(&cpu.fp.bank, 0, ones);
    try run(&cpu, 0xEE33, 0x0E42);
    try std.testing.expectEqual(@as(u128, 0x41100000_40E00000_40A00000_40400000), test_qreg.read(&cpu.fp.bank, 0));
    test_qreg.write(&cpu.fp.bank, 0, ones);
    try run(&cpu, 0xEE33, 0x1E42);
    try std.testing.expectEqual(@as(u128, 0x40C00000_40A00000_40800000_40400000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vmul.f16 q7, q1, r12 uses only the low half of r12" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x4400_4200_4000_3C00_4400_4200_4000_3C00);
    cpu.regs.set(12, 0xABCD4000);
    try run(&cpu, 0xFE33, 0xEE6C);
    try std.testing.expectEqual(@as(u128, 0x4800_4600_4400_4000_4800_4600_4400_4000), test_qreg.read(&cpu.fp.bank, 7));
}

test "inside vpst only the P0 lanes are written" {
    var cpu = loaded();
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0xFF00 }, 0b1000);
    try run(&cpu, 0xEE32, 0x0F42);
    try std.testing.expectEqual(@as(u128, 0x40C00000_40A00000_00000000_00000000), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expect(!chip_root.core.cpu.mve.vpt.inBlock(cpu.fp.vpr));
}

test "the table routes the by-scalar float encodings here" {
    for ([_][2]u16{
        .{ 0xEE32, 0x0F42 },
        .{ 0xEE32, 0x1F42 },
        .{ 0xEE33, 0x0E62 },
        .{ 0xEE33, 0x0E42 },
        .{ 0xEE33, 0x1E42 },
        .{ 0xFE32, 0x0F42 },
        .{ 0xFE33, 0x1E42 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_scalar", hit.group);
    }
}

test "the integer by-scalar forms still route to their group" {
    for ([_][2]u16{ .{ 0xEE23, 0x0F42 }, .{ 0xEE22, 0x0F42 }, .{ 0xEE23, 0x0E42 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expect(!std.mem.eql(u8, "mve_float_scalar", hit.group));
    }
}

test "unclaimed: SP or PC as Rm, D or N set, other tails" {
    try std.testing.expect(mve_float_scalar.group.decode(wide(0xEE32, 0x0F4D)) == null);
    try std.testing.expect(mve_float_scalar.group.decode(wide(0xEE32, 0x0F4F)) == null);
    try std.testing.expect(mve_float_scalar.group.decode(wide(0xEE72, 0x0F42)) == null);
    try std.testing.expect(mve_float_scalar.group.decode(wide(0xEE32, 0x0FC2)) == null);
    try std.testing.expect(mve_float_scalar.group.decode(wide(0xEE32, 0x0E62)) == null);
    try std.testing.expect(mve_float_scalar.group.decode(wide(0xEE33, 0x0F42)) == null);
}
