//! MVE VAND, VBIC, VORR, VORN and VEOR (vector, T1), predicated by VPR
//! (RA8EMU-630). hw1 is 111U 1111 0 D sz Qn 0 and hw2 is Qd 0 0001 N 1 M 1
//! Qm 0. With U clear, sz picks VAND, VBIC, VORR or VORN; with U set only
//! sz 0 (VEOR) is MVE. D, N and M would name Q8 and above, so they must be
//! zero. `vmov qd, qm` is VORR qd, qm, qm. The semantics are in
//! src/chip/core/cpu/mve/bitwise/bitwise.zig.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_int = @import("int/int.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Op = mve.bitwise.Op;

pub const group: op.Group = .{ .name = "mve_bitwise", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with U (bit 12), sz (5:4) and Qn (3:1) masked out.
    pub const hw1: u16 = 0xEF00;
    pub const hw1_mask: u16 = 0xEFC1;
    /// hw2 with Qd (15:13) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0150;
    pub const hw2_mask: u16 = 0x1FF1;
};

/// The operation an encoding names, or null when it is not an MVE one.
pub fn which(instr: Instr) ?Op {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const sz = instr.hw1 >> 4 & 3;
    if (instr.hw1 >> 12 & 1 == 1) return if (sz == 0) .eor else null;
    return switch (sz) {
        0 => .@"and",
        1 => .bic,
        2 => .orr,
        else => .orn,
    };
}

fn decode(instr: Instr) ?op.Exec {
    return switch (which(instr) orelse return null) {
        inline else => |w| execFor(w),
    };
}

fn execFor(comptime w: Op) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const bank = &cpu.fp.bank;
            const result = mve.bitwise.apply(mve.qreg.read(bank, r[1]), mve.qreg.read(bank, r[2]), w);
            mve_int.writePredicated(cpu, r[0], result);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_bitwise = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

const q1: u128 = 0xFFFF_0000_FF00_FF00_F0F0_F0F0_1234_5678;

const q2: u128 = 0x0F0F_0F0F_FFFF_0000_0000_FFFF_FFFF_0000;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_bitwise.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, q1);
    test_qreg.write(&cpu.fp.bank, 2, q2);
    return cpu;
}

test "vand, vbic, vorr, vorn and veor q0, q1, q2" {
    var cpu = loaded();
    const cases = [_]struct { hw1: u16, want: u128 }{
        .{ .hw1 = 0xEF02, .want = q1 & q2 },
        .{ .hw1 = 0xEF12, .want = q1 & ~q2 },
        .{ .hw1 = 0xEF22, .want = q1 | q2 },
        .{ .hw1 = 0xEF32, .want = q1 | ~q2 },
        .{ .hw1 = 0xFF02, .want = q1 ^ q2 },
    };
    for (cases) |case| {
        try run(&cpu, case.hw1, 0x0154);
        try std.testing.expectEqual(case.want, test_qreg.read(&cpu.fp.bank, 0));
    }
}

test "vmov q4, q1 is vorr q4, q1, q1" {
    var cpu = loaded();
    try run(&cpu, 0xEF22, 0x8152);
    try std.testing.expectEqual(q1, test_qreg.read(&cpu.fp.bank, 4));
}

test "inside vpste the first veor writes P0 lanes and the second the rest" {
    var cpu = loaded();
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0x00FF }, 0b1100);
    try run(&cpu, 0xFF02, 0x0154);
    try std.testing.expectEqual((q1 ^ q2) & 0xFFFF_FFFF_FFFF_FFFF, test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xFF02, 0x0154);
    try std.testing.expectEqual(q1 ^ q2, test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expect(!chip_root.core.cpu.mve.vpt.inBlock(cpu.fp.vpr));
}

test "the table routes the T1 encodings here" {
    for ([_]u16{ 0xEF02, 0xEF12, 0xEF22, 0xEF32, 0xFF02 }) |hw1| {
        const hit = test_decode.decode(wide(hw1, 0x0154)) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_bitwise", hit.group);
    }
}

test "unclaimed: U with sz != 0, D/N/M set, other hw2" {
    for ([_]u16{ 0xFF12, 0xFF22, 0xFF32, 0xEF42 }) |hw1| {
        try std.testing.expect(mve_bitwise.group.decode(wide(hw1, 0x0154)) == null);
    }
    for ([_]u16{ 0x01D4, 0x0174, 0x0155, 0x0144, 0x0140 }) |hw2| {
        try std.testing.expect(mve_bitwise.group.decode(wide(0xEF22, hw2)) == null);
    }
}
