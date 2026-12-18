//! MVE VMAXNMA and VMINNMA on F16 and F32 lanes (T1), predicated by VPR
//! (RA8EMU-23): Qd = maxnum(|Qd|, |Qm|) or minnum. hw1 is 111 sz 1110 0 D
//! 11 1111 and hw2 is Qd op 1110 1 0 M 0 Qm 1, per QEMU's mve.decode and
//! LLVM's assembler: sz=1 is F16 and op=1 is VMINNMA. D and M would name
//! Q8 and above, so they must be zero. hw2 bit 7 clear is VCVTB/VCVTT
//! (mve_float_cvt_half.zig). The lane semantics are in
//! src/chip/core/cpu/mve/float/minmax/minmax.zig.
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

pub const group: op.Group = .{ .name = "mve_float_maxnma", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with sz (bit 12) masked out.
    pub const hw1: u16 = 0xEE3F;
    pub const hw1_mask: u16 = 0xEFFF;
    /// hw2 with Qd (15:13), op (12) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0E81;
    pub const hw2_mask: u16 = 0x0FF1;
};

/// Max or min, or null when the encoding names another op.
pub fn which(instr: Instr) ?Which {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    return if (instr.hw2 >> 12 & 1 == 1) .min else .max;
}

fn decode(instr: Instr) ?op.Exec {
    const w = which(instr) orelse return null;
    const half = instr.hw1 >> 12 & 1 == 1;
    return switch (w) {
        inline else => |c| if (half) execFor(c, .half) else execFor(c, .word),
    };
}

fn execFor(comptime w: Which, comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
            const qm: u3 = @intCast(instr.hw2 >> 1 & 7);
            const bank = &cpu.fp.bank;
            const old = mve.qreg.read(bank, qd);
            const m = mve.qreg.read(bank, qm);
            const result = mve.float.minmax.lanes(old, old, m, size, w, true, mve_beats.mask(cpu), &cpu.fp.fpscr);
            mve.qreg.write(bank, qd, result);
            mve_beats.finish(cpu);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const maxnma = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = maxnma.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q0 = {-3, 1, 2, -0} and q1 = {2, -4, -1, 0.5} as F32.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x80000000_40000000_3F800000_C0400000);
    test_qreg.write(&cpu.fp.bank, 1, 0x3F000000_BF800000_C0800000_40000000);
    return cpu;
}

test "vmaxnma.f32 q0, q1 takes the larger magnitude, sign cleared" {
    var cpu = loaded();
    try run(&cpu, 0xEE3F, 0x0E83);
    try std.testing.expectEqual(@as(u128, 0x3F000000_40000000_40800000_40400000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vminnma.f32 q0, q1 takes the smaller magnitude, so |-0| is +0" {
    var cpu = loaded();
    try run(&cpu, 0xEE3F, 0x1E83);
    try std.testing.expectEqual(@as(u128, 0x00000000_3F800000_3F800000_40000000), test_qreg.read(&cpu.fp.bank, 0));
}

test "F16 forms: vmaxnma.f16 q7, q6 and vminnma.f16 q3, q5" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, 0xC000_C000_C000_C000_C000_C000_C000_C000);
    test_qreg.write(&cpu.fp.bank, 6, 0x3C00_3C00_3C00_3C00_3C00_3C00_3C00_3C00);
    try run(&cpu, 0xFE3F, 0xEE8D);
    try std.testing.expectEqual(@as(u128, 0x4000_4000_4000_4000_4000_4000_4000_4000), test_qreg.read(&cpu.fp.bank, 7));
    test_qreg.write(&cpu.fp.bank, 3, 0xC000_C000_C000_C000_C000_C000_C000_C000);
    test_qreg.write(&cpu.fp.bank, 5, 0xBC00_BC00_BC00_BC00_BC00_BC00_BC00_BC00);
    try run(&cpu, 0xFE3F, 0x7E8B);
    try std.testing.expectEqual(@as(u128, 0x3C00_3C00_3C00_3C00_3C00_3C00_3C00_3C00), test_qreg.read(&cpu.fp.bank, 3));
}

test "the table routes all four forms here, and VCVTB still goes elsewhere" {
    for ([_][2]u16{ .{ 0xEE3F, 0x0E83 }, .{ 0xEE3F, 0x1E83 }, .{ 0xFE3F, 0xEE8D }, .{ 0xFE3F, 0x7E8B } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_maxnma", hit.group);
    }
    const cvt = test_decode.decode(wide(0xEE3F, 0x0E03)) orelse return error.NotClaimed;
    try std.testing.expectEqualStrings("mve_float_cvt_half", cvt.group);
}

test "unclaimed: D or M set, bit 7 clear" {
    try std.testing.expect(maxnma.which(wide(0xEE7F, 0x0E83)) == null);
    try std.testing.expect(maxnma.which(wide(0xEE3F, 0x0EA3)) == null);
    try std.testing.expect(maxnma.which(wide(0xEE3F, 0x0E03)) == null);
}
