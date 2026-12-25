//! MVE integer vector-by-scalar forms (T2), predicated by VPR (RA8EMU-25):
//! VADD, VSUB, VMUL, VQADD, VQSUB, VHADD, VHSUB, VQDMULH and VQRDMULH with
//! Rm as the second operand, its bottom lane-width bits used in every lane.
//! hw1 is 111U 1110 0 D size Qn B and hw2 is Qd T 1 1 1 1/0 N 1 S 0 Rm, per
//! LLVM's assembler; B picks the modulo group (VADD/VSUB/VMUL/VQDMULH) from
//! the saturating/halving one. U is unsigned for the second group, rounding
//! for VQDMULH, ignored by VADD/VSUB, and makes VMUL into VBRSR, whose
//! Rm[7:0] is a bit count rather than a lane value. Rm of SP or PC is CONSTRAINED UNPREDICTABLE and left unclaimed.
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

pub const group: op.Group = .{ .name = "mve_int_scalar", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 under mve_int.encodings.hw1_mask: B set, then B clear.
    const modulo_hw1: u16 = 0xEE01;
    const sat_hw1: u16 = 0xEE00;
    /// hw2 with Qd (15:13) and Rm (3:0) masked out.
    pub const hw2_mask: u16 = 0x1FF0;
    pub const vadd: u16 = 0x0F40;
    pub const vsub: u16 = 0x1F40;
    pub const vmul: u16 = 0x1E60;
    pub const vqdmulh: u16 = 0x0E60;
    pub const vqadd: u16 = 0x0F60;
    pub const vqsub: u16 = 0x1F60;
    pub const vhadd: u16 = 0x0F40;
    pub const vhsub: u16 = 0x1F40;
};

pub const Kind = enum { vadd, vsub, vmul, vbrsr, vqdmulh, vqrdmulh, vqadd, vqsub, vhadd, vhsub };

/// Which instruction an encoding is, or null outside this group.
pub fn kindOf(instr: Instr) ?Kind {
    const e = encodings;
    const u = instr.hw1 >> 12 & 1 == 1;
    const tail = instr.hw2 & e.hw2_mask;
    return switch (instr.hw1 & mve_int.encodings.hw1_mask) {
        e.modulo_hw1 => switch (tail) {
            e.vadd => .vadd,
            e.vsub => .vsub,
            e.vmul => if (u) .vbrsr else .vmul,
            e.vqdmulh => if (u) .vqrdmulh else .vqdmulh,
            else => null,
        },
        e.sat_hw1 => switch (tail) {
            e.vqadd => .vqadd,
            e.vqsub => .vqsub,
            e.vhadd => .vhadd,
            e.vhsub => .vhsub,
            else => null,
        },
        else => null,
    };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    const size = instr.hw1 >> 4 & 3;
    const rm = instr.hw2 & 0xF;
    if (size == 3 or rm == 13 or rm == 15) return null;
    const kind = kindOf(instr) orelse return null;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    return switch (kind) {
        inline else => |k| switch (size) {
            0 => if (unsigned) execFor(k, .byte, true) else execFor(k, .byte, false),
            1 => if (unsigned) execFor(k, .half, true) else execFor(k, .half, false),
            else => if (unsigned) execFor(k, .word, true) else execFor(k, .word, false),
        },
    };
}

/// The scalar in every lane of a vector.
pub fn splat(scalar: u32, size: Size) u128 {
    var out: u128 = 0;
    for (0..mve.qreg.lanes(size)) |k| {
        out = mve.qreg.setElem(out, size, @intCast(k), scalar);
    }
    return out;
}

fn execFor(comptime kind: Kind, comptime size: Size, comptime unsigned: bool) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const qd: u3 = @intCast(instr.hw2 >> 13);
            const a = mve.qreg.read(&cpu.fp.bank, @intCast(instr.hw1 >> 1 & 7));
            const b = splat(cpu.regs.get(@intCast(instr.hw2 & 0xF)), size);
            const live = pair.activeLanes(mve_beats.mask(cpu), size);
            const result = switch (kind) {
                .vadd => mve.int.lanewise(a, b, size, .add),
                .vsub => mve.int.lanewise(a, b, size, .sub),
                .vmul => mve.int.lanewise(a, b, size, .mul),
                .vbrsr => mve.bit.reverse.reverseShift(a, cpu.regs.get(@intCast(instr.hw2 & 0xF)), size),
                .vhadd => mve.int.pairwise(a, b, size, unsigned, .hadd),
                .vhsub => mve.int.pairwise(a, b, size, unsigned, .hsub),
                .vqadd, .vqsub => blk: {
                    const sub = kind == .vqsub;
                    if (mve.int.saturating(a & live, b & live, size, unsigned, sub).saturated) cpu.fp.fpscr.qc = 1;
                    break :blk mve.int.saturating(a, b, size, unsigned, sub).value;
                },
                .vqdmulh, .vqrdmulh => blk: {
                    const h: mve.int.mul.High = .{ .double = true, .round = kind == .vqrdmulh };
                    if (mve.int.mul.multiplyHigh(a & live, b, size, h).saturated) cpu.fp.fpscr.qc = 1;
                    break :blk mve.int.mul.multiplyHigh(a, b, size, h).value;
                },
            };
            mve_int.writePredicated(cpu, qd, result);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_scalar = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs `hw1 hw2` with Q1 = `n` and R2 = `rm`, returning Q0.
fn run(cpu: *test_Cpu, hw1: u16, hw2: u16, n: u128, rm: u32) !u128 {
    test_qreg.write(&cpu.fp.bank, 1, n);
    cpu.regs.set(2, rm);
    const instr = wide(hw1, hw2);
    const exec = test_scalar.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
    return test_qreg.read(&cpu.fp.bank, 0);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined };
}

test "vadd, vsub and vmul use Rm in every lane" {
    var cpu = fresh();
    try std.testing.expectEqual(@as(u128, 0x02_03_01), try run(&cpu, 0xEE03, 0x0F42, 0x01_FF, 0x1_02) & 0xFF_FFFF);
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFFE), try run(&cpu, 0xEE23, 0x1F42, 5, 7) & 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u128, 0x0F), try run(&cpu, 0xEE03, 0x1E62, 0x03, 0x05) & 0xFF);
}

test "vqadd.s8 and vqsub.u16 saturate and raise QC" {
    var cpu = fresh();
    try std.testing.expectEqual(@as(u128, 0x7F), try run(&cpu, 0xEE02, 0x0F62, 0x7F, 1) & 0xFF);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
    cpu = fresh();
    try std.testing.expectEqual(@as(u128, 0), try run(&cpu, 0xFE12, 0x1F62, 0x0001, 2) & 0xFFFF);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
}

test "vhadd.u8 and vhsub.s16 halve without overflow" {
    var cpu = fresh();
    try std.testing.expectEqual(@as(u128, 0x80), try run(&cpu, 0xFE02, 0x0F42, 0xFF, 0x01) & 0xFF);
    try std.testing.expectEqual(@as(u128, 0xFFFE), try run(&cpu, 0xEE12, 0x1F42, 0, 3) & 0xFFFF);
}

test "vqdmulh.s16 saturates and vqrdmulh.s16 rounds" {
    var cpu = fresh();
    try std.testing.expectEqual(@as(u128, 0x7FFF), try run(&cpu, 0xEE13, 0x0E62, 0x8000, 0x8000) & 0xFFFF);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
    cpu = fresh();
    try std.testing.expectEqual(@as(u128, 1), try run(&cpu, 0xFE13, 0x0E62, 0x4000, 1) & 0xFFFF);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "a masked-off lane that would saturate leaves QC clear" {
    var cpu = fresh();
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0x0001 }, 0b1000);
    _ = try run(&cpu, 0xEE02, 0x0F62, 0x7F_00, 1);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "vadd.i32 q0, q7, r12 takes Qn from hw1 and Rm from hw2" {
    var cpu = fresh();
    test_qreg.write(&cpu.fp.bank, 7, 0x10);
    cpu.regs.set(12, 0x20);
    const instr = wide(0xEE2F, 0x0F4C);
    try (test_scalar.group.decode(instr) orelse return error.NotClaimed)(&cpu, instr);
    try std.testing.expectEqual(@as(u128, 0x30), test_qreg.read(&cpu.fp.bank, 0) & 0xFFFF_FFFF);
}

test "the table routes the T2 encodings here" {
    const cases = [_][2]u16{
        .{ 0xEE13, 0x0F42 }, .{ 0xEE23, 0x1F42 }, .{ 0xEE23, 0x1E62 }, .{ 0xFE22, 0x0F62 },
        .{ 0xEE02, 0x1F62 }, .{ 0xEE02, 0x0F42 }, .{ 0xFE22, 0x1F42 }, .{ 0xEE13, 0x0E62 },
    };
    for (cases) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int_scalar", hit.group);
    }
}

test "unclaimed: Rm SP or PC, size 3, Q8+" {
    try std.testing.expect(test_scalar.group.decode(wide(0xEE03, 0x0F4D)) == null);
    try std.testing.expect(test_scalar.group.decode(wide(0xEE03, 0x0F4F)) == null);
    try std.testing.expect(test_scalar.group.decode(wide(0xEE33, 0x0F42)) == null);
    try std.testing.expect(test_scalar.group.decode(wide(0xEE43, 0x0F42)) == null);
}

test "vbrsr reverses each lane and keeps Rm's bottom byte of bits" {
    var cpu = fresh();
    try std.testing.expectEqual(@as(u128, 0x80_01), try run(&cpu, 0xFE03, 0x1E62, 0x01_80, 8) & 0xFFFF);
    try std.testing.expectEqual(@as(u128, 0b011), try run(&cpu, 0xFE13, 0x1E62, 0b0110, 0x103) & 0xFFFF);
    try std.testing.expectEqual(@as(u128, 0), try run(&cpu, 0xFE23, 0x1E62, 0xFFFF_FFFF, 0x100) & 0xFFFF_FFFF);
}

test "vbrsr writes only the lanes VPR leaves live" {
    var cpu = fresh();
    test_qreg.write(&cpu.fp.bank, 0, 0xAAAA_0000);
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0x0003 }, 0b1000);
    try std.testing.expectEqual(@as(u128, 0xAAAA_8000), try run(&cpu, 0xFE13, 0x1E62, 0x0001_0001, 16) & 0xFFFF_FFFF);
}

test "predicated vqsub.u32 and vqsub.s8 by scalar do not set QC from inactive lanes" {
    const vpt = chip_root.core.cpu.mve.vpt;
    // vqsub.u32 q0, q1, r2: U=1, size=2, Qn=1, B=0 -> 0xFE22; Qd=0, T=1, 0x1F60 | r2 -> 0x1F62.
    var u_cpu = fresh();
    u_cpu.fp.vpr = vpt.open(.{ .p0 = 0x000F }, 0b1000); // only lane 0 active
    _ = try run(&u_cpu, 0xFE22, 0x1F62, 0x0000_0000_0000_0000_0000_0000_0000_0010, 5);
    try std.testing.expectEqual(@as(u1, 0), u_cpu.fp.fpscr.qc);

    // vqsub.s8 q0, q1, r2 with Rm = -128 (0x80): 0 - (-128) would saturate inactive lanes if b is unmasked.
    var s_cpu = fresh();
    s_cpu.fp.vpr = vpt.open(.{ .p0 = 0x0001 }, 0b1000); // only byte 0 active
    _ = try run(&s_cpu, 0xEE02, 0x1F62, 0x0000_0000_0000_0000_0000_0000_0000_0080, 0x80);
    try std.testing.expectEqual(@as(u1, 0), s_cpu.fp.fpscr.qc);
}
