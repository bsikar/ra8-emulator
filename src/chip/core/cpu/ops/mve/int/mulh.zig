//! MVE VMULH, VRMULH, VQDMULH and VQRDMULH (vector, T1), predicated by
//! VPR (RA8EMU-25). Encodings per LLVM's assembler:
//! VMULH/VRMULH: hw1 111U 1110 0 D size Qn 1, hw2 Qd R 1 1 1 0 N 0 M 0 Qm 1.
//! VQDMULH/VQRDMULH: hw1 111R 1111 0 D size Qn 0, hw2 Qd 0 1 0 1 1 N 1 M 0
//! Qm 0, where hw1's U position selects rounding. The doubling forms raise
//! FPSCR.QC only from lanes the VPT block leaves active. Lane semantics are
//! in src/chip/core/cpu/mve/int/mul/mul.zig.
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
const High = mve.int.mul.High;

pub const group: op.Group = .{ .name = "mve_int_mulh", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 of VMULH and VRMULH under mve_int.encodings.hw1_mask.
    pub const mulh_hw1: u16 = 0xEE01;
    /// hw2 under mve_int.encodings.hw2_mask.
    pub const vmulh: u16 = 0x0E01;
    pub const vrmulh: u16 = 0x1E01;
    /// VQDMULH and VQRDMULH share mve_int.encodings.hw1.
    pub const vqdmulh: u16 = 0x0B40;
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const u = instr.hw1 >> 12 & 1 == 1;
    const masked = instr.hw1 & mve_int.encodings.hw1_mask;
    const tail = instr.hw2 & mve_int.encodings.hw2_mask;
    const key: u2 = if (masked == encodings.mulh_hw1 and tail == encodings.vmulh)
        (if (u) 1 else 0)
    else if (masked == encodings.mulh_hw1 and tail == encodings.vrmulh)
        (if (u) 3 else 2)
    else if (masked == mve_int.encodings.hw1 and tail == encodings.vqdmulh)
        return if (u) pick(size, .{ .round = true, .double = true }) else pick(size, .{ .double = true })
    else
        return null;
    return switch (key) {
        0 => pick(size, .{}),
        1 => pick(size, .{ .unsigned = true }),
        2 => pick(size, .{ .round = true }),
        3 => pick(size, .{ .unsigned = true, .round = true }),
    };
}

fn pick(size: u16, comptime h: High) op.Exec {
    return switch (size) {
        0 => execFor(.byte, h),
        1 => execFor(.half, h),
        else => execFor(.word, h),
    };
}

fn execFor(comptime size: Size, comptime h: High) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const a = mve.qreg.read(&cpu.fp.bank, r[1]);
            const b = mve.qreg.read(&cpu.fp.bank, r[2]);
            const result = mve.int.mul.multiplyHigh(a, b, size, h);
            if (h.double) {
                const live = pair.activeLanes(mve_beats.mask(cpu), size);
                if (mve.int.mul.multiplyHigh(a & live, b, size, h).saturated) cpu.fp.fpscr.qc = 1;
            }
            mve_int.writePredicated(cpu, r[0], result.value);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mulh = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mulh.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn loaded(a: u128, b: u128) test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, a);
    test_qreg.write(&cpu.fp.bank, 2, b);
    return cpu;
}

fn q0(cpu: *const test_Cpu) u128 {
    return test_qreg.read(&cpu.fp.bank, 0);
}

test "vmulh.s8 and vmulh.u8 keep the high byte of each product" {
    var cpu = loaded(0xFF_40, 0xFF_40);
    try run(&cpu, 0xEE03, 0x0E05);
    try std.testing.expectEqual(@as(u128, 0x00_10), q0(&cpu));
    cpu = loaded(0xFF_40, 0xFF_40);
    try run(&cpu, 0xFE03, 0x0E05);
    try std.testing.expectEqual(@as(u128, 0xFE_10), q0(&cpu));
}

test "vrmulh.u8 rounds the high byte" {
    var cpu = loaded(0x80, 0x81);
    try run(&cpu, 0xFE03, 0x1E05);
    try std.testing.expectEqual(@as(u128, 0x41), q0(&cpu));
    cpu = loaded(0x80, 0x81);
    try run(&cpu, 0xFE03, 0x0E05);
    try std.testing.expectEqual(@as(u128, 0x40), q0(&cpu));
}

test "vqdmulh.s16 saturates min*min and raises QC" {
    var cpu = loaded(0x8000, 0x8000);
    try run(&cpu, 0xEF12, 0x0B44);
    try std.testing.expectEqual(@as(u128, 0x7FFF), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
}

test "vqrdmulh.s16 rounds where vqdmulh truncates" {
    var cpu = loaded(0x4000, 0x0001);
    try run(&cpu, 0xEF12, 0x0B44);
    try std.testing.expectEqual(@as(u128, 0), q0(&cpu));
    cpu = loaded(0x4000, 0x0001);
    try run(&cpu, 0xFF12, 0x0B44);
    try std.testing.expectEqual(@as(u128, 1), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "a masked-off lane that would saturate leaves QC clear" {
    var cpu = loaded(0x8000_0000, 0x8000_0000);
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0xFFF3 }, 0b1000);
    try run(&cpu, 0xEF12, 0x0B44);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "the table routes the T1 encodings here" {
    for ([_][2]u16{ .{ 0xEE13, 0x0E05 }, .{ 0xFE23, 0x1E05 }, .{ 0xEF22, 0x0B44 }, .{ 0xFF02, 0x0B44 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int_mulh", hit.group);
    }
}

test "unclaimed: size 3, Q8+, a neighbouring tail" {
    try std.testing.expect(mulh.group.decode(wide(0xEE33, 0x0E05)) == null);
    try std.testing.expect(mulh.group.decode(wide(0xEE43, 0x0E05)) == null);
    try std.testing.expect(mulh.group.decode(wide(0xEF32, 0x0B44)) == null);
    try std.testing.expect(mulh.group.decode(wide(0xEF12, 0x0B54)) == null);
}
