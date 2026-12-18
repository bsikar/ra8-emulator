//! MVE VMAXNM and VMINNM on F16 and F32 lanes (vector, T1), predicated by
//! VPR (RA8EMU-23). hw1 is 1111 1111 0 D op sz Qn 0 and hw2 is Qd 0 1111 N
//! 1 M 1 Qm 0, per QEMU's mve.decode and LLVM's assembler: op=0 is VMAXNM,
//! op=1 is VMINNM and sz=1 is F16. D, N and M would name Q8 and above, so
//! they must be zero. The lane semantics are in
//! src/chip/core/cpu/mve/float/minmax/minmax.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const fpu = @import("../../../fpu/all.zig");
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const mve_int = @import("../int/int.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.float.Size;
const Which = fpu.minmax.Which;

pub const group: op.Group = .{ .name = "mve_float_maxnm", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with op (bit 5), sz (4) and Qn (3:1) masked out.
    pub const hw1: u16 = 0xFF00;
    pub const hw1_mask: u16 = 0xFFC1;
    /// hw2 with Qd (15:13) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0F50;
    pub const hw2_mask: u16 = 0x1FF1;
};

/// Max or min, or null when the encoding names another op.
pub fn which(instr: Instr) ?Which {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    return if (instr.hw1 >> 5 & 1 == 1) .min else .max;
}

fn decode(instr: Instr) ?op.Exec {
    const w = which(instr) orelse return null;
    const half = instr.hw1 >> 4 & 1 == 1;
    return switch (w) {
        inline else => |c| if (half) execFor(c, .half) else execFor(c, .word),
    };
}

fn execFor(comptime w: Which, comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const bank = &cpu.fp.bank;
            const old = mve.qreg.read(bank, r[0]);
            const n = mve.qreg.read(bank, r[1]);
            const m = mve.qreg.read(bank, r[2]);
            const result = mve.float.minmax.lanes(old, n, m, size, w, false, mve_beats.mask(cpu), &cpu.fp.fpscr);
            mve.qreg.write(bank, r[0], result);
            mve_beats.finish(cpu);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const maxnm = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = maxnm.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q1 = {1, -0, quiet NaN, 5} and q2 = {2, +0, 3, -1} as F32.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x40A00000_7FC00000_80000000_3F800000);
    test_qreg.write(&cpu.fp.bank, 2, 0xBF800000_40400000_00000000_40000000);
    return cpu;
}

test "vmaxnm.f32 q0, q1, q2 picks the number over a quiet NaN and +0 over -0" {
    var cpu = loaded();
    try run(&cpu, 0xFF02, 0x0F54);
    try std.testing.expectEqual(@as(u128, 0x40A00000_40400000_00000000_40000000), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ioc);
}

test "vminnm.f32 q0, q1, q2 picks -0 over +0" {
    var cpu = loaded();
    try run(&cpu, 0xFF22, 0x0F54);
    try std.testing.expectEqual(@as(u128, 0xBF800000_40400000_80000000_3F800000), test_qreg.read(&cpu.fp.bank, 0));
}

test "F16 forms: vmaxnm.f16 q7, q6, q5 and vminnm.f16 q3, q4, q1" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 6, 0x3C00_C000_3C00_C000_3C00_C000_3C00_C000);
    test_qreg.write(&cpu.fp.bank, 5, 0x4000_BC00_4000_BC00_4000_BC00_4000_BC00);
    try run(&cpu, 0xFF1C, 0xEF5A);
    try std.testing.expectEqual(@as(u128, 0x4000_BC00_4000_BC00_4000_BC00_4000_BC00), test_qreg.read(&cpu.fp.bank, 7));
    test_qreg.write(&cpu.fp.bank, 4, 0x3C00_C000_3C00_C000_3C00_C000_3C00_C000);
    test_qreg.write(&cpu.fp.bank, 1, 0x4000_BC00_4000_BC00_4000_BC00_4000_BC00);
    try run(&cpu, 0xFF38, 0x6F52);
    try std.testing.expectEqual(@as(u128, 0x3C00_C000_3C00_C000_3C00_C000_3C00_C000), test_qreg.read(&cpu.fp.bank, 3));
}

test "the table routes all four forms here" {
    for ([_][2]u16{ .{ 0xFF02, 0x0F54 }, .{ 0xFF22, 0x0F54 }, .{ 0xFF1C, 0xEF5A }, .{ 0xFF38, 0x6F52 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_maxnm", hit.group);
    }
}

test "unclaimed: U clear, D, N or M set" {
    try std.testing.expect(maxnm.which(wide(0xEF02, 0x0F54)) == null);
    try std.testing.expect(maxnm.which(wide(0xFF42, 0x0F54)) == null);
    try std.testing.expect(maxnm.which(wide(0xFF02, 0x0FD4)) == null);
    try std.testing.expect(maxnm.which(wide(0xFF02, 0x0F74)) == null);
}
