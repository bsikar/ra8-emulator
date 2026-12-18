//! MVE VFMA and VFMS on F16 and F32 lanes (vector, T1), predicated by VPR
//! (RA8EMU-23). hw1 is 1110 1111 0 D op sz Qn 0 and hw2 is Qd 0 1100 N 1 M
//! 1 Qm 0, per QEMU's mve.decode and LLVM's assembler: op=0 is VFMA
//! (d + n*m), op=1 is VFMS (d - n*m) and sz=1 is F16. D, N and M would name
//! Q8 and above, so they must be zero. The by-scalar VFMA and VFMAS are in
//! mve_float_scalar.zig; the lane semantics are in src/chip/core/cpu/mve/float/float.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const mve_int = @import("../int/int.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.float.Size;
const Fused = mve.float.Fused;

pub const group: op.Group = .{ .name = "mve_float_fma", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with op (bit 5), sz (4) and Qn (3:1) masked out.
    pub const hw1: u16 = 0xEF00;
    pub const hw1_mask: u16 = 0xFFC1;
    /// hw2 with Qd (15:13) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0C50;
    pub const hw2_mask: u16 = 0x1FF1;
};

/// The operation an encoding names, or null when it names another one.
pub fn which(instr: Instr) ?Fused {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    return if (instr.hw1 >> 5 & 1 == 1) .fms else .fma;
}

fn decode(instr: Instr) ?op.Exec {
    const w = which(instr) orelse return null;
    const half = instr.hw1 >> 4 & 1 == 1;
    return switch (w) {
        .fma => if (half) execFor(.fma, .half) else execFor(.fma, .word),
        .fms => if (half) execFor(.fms, .half) else execFor(.fms, .word),
        .fmas => null,
    };
}

fn execFor(comptime w: Fused, comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const bank = &cpu.fp.bank;
            const old = mve.qreg.read(bank, r[0]);
            const n = mve.qreg.read(bank, r[1]);
            const m = mve.qreg.read(bank, r[2]);
            const result = mve.float.fused(old, n, m, size, w, mve_beats.mask(cpu), &cpu.fp.fpscr);
            mve.qreg.write(bank, r[0], result);
            mve_beats.finish(cpu);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_float_fma = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_float_fma.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q0 = 1.0, q1 = {1, 2, 3, 4} and q2 = 2.0 in every F32 lane.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x3F800000_3F800000_3F800000_3F800000);
    test_qreg.write(&cpu.fp.bank, 1, 0x40800000_40400000_40000000_3F800000);
    test_qreg.write(&cpu.fp.bank, 2, 0x40000000_40000000_40000000_40000000);
    return cpu;
}

test "vfma.f32 q0, q1, q2 adds n*m to d" {
    var cpu = loaded();
    try run(&cpu, 0xEF02, 0x0C54);
    // {3, 5, 7, 9}
    try std.testing.expectEqual(@as(u128, 0x41100000_40E00000_40A00000_40400000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vfms.f32 q0, q1, q2 subtracts n*m from d" {
    var cpu = loaded();
    try run(&cpu, 0xEF22, 0x0C54);
    // {-1, -3, -5, -7}
    try std.testing.expectEqual(@as(u128, 0xC0E00000_C0A00000_C0400000_BF800000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vfms.f16 q3, q4, q1 runs every half lane" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 3, 0x3C00_3C00_3C00_3C00_3C00_3C00_3C00_3C00);
    test_qreg.write(&cpu.fp.bank, 4, 0x4000_4000_4000_4000_4000_4000_4000_4000);
    test_qreg.write(&cpu.fp.bank, 1, 0x3C00_3C00_3C00_3C00_3C00_3C00_3C00_3C00);
    try run(&cpu, 0xEF38, 0x6C52);
    // 1 - 2*1 = -1 in every lane.
    try std.testing.expectEqual(@as(u128, 0xBC00_BC00_BC00_BC00_BC00_BC00_BC00_BC00), test_qreg.read(&cpu.fp.bank, 3));
}

test "the table routes VFMA and VFMS here" {
    for ([_][2]u16{ .{ 0xEF02, 0x0C54 }, .{ 0xEF22, 0x0C54 }, .{ 0xEF1C, 0xEC5A }, .{ 0xEF38, 0x6C52 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_fma", hit.group);
    }
}

test "unclaimed: U set, a Q8+ register bit, or another tail" {
    try std.testing.expect(mve_float_fma.which(wide(0xFF02, 0x0C54)) == null);
    try std.testing.expect(mve_float_fma.which(wide(0xEF42, 0x0C54)) == null);
    try std.testing.expect(mve_float_fma.which(wide(0xEF02, 0x0C74)) == null);
    try std.testing.expect(mve_float_fma.which(wide(0xEF02, 0x0D44)) == null);
}
