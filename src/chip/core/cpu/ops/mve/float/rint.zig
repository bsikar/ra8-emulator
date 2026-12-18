//! MVE VRINTN, VRINTX, VRINTA, VRINTZ, VRINTM and VRINTP on F16 and F32
//! lanes (T1), predicated by VPR (RA8EMU-23). hw1 is 1111 1111 1 D 11 size
//! 10 and hw2 is Qd 001 op 1 M 0 Qm 0, per QEMU's mve.decode and LLVM's
//! assembler. op is 000 N, 001 X, 010 A, 011 Z, 101 M and 111 P; 100 and
//! 110 are left unclaimed. size 1 is F16 and size 2 is F32; sizes 0 and 3
//! are left unclaimed. D and M would name Q8 and above, so they must be
//! zero. The lane semantics are in src/chip/core/cpu/mve/float/rint/rint.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Kind = mve.float.rint.Kind;

pub const group: op.Group = .{ .name = "mve_float_rint", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with size (3:2) masked out.
    pub const hw1: u16 = 0xFFB2;
    pub const hw1_mask: u16 = 0xFFF3;
    /// hw2 with Qd (15:13), op (9:7) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0440;
    pub const hw2_mask: u16 = 0x1C71;
};

/// The fields one encoding names.
pub const Fields = struct { qd: u3, qm: u3, size: mve.float.Size, kind: Kind };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const size: mve.float.Size = switch (instr.hw1 >> 2 & 3) {
        1 => .half,
        2 => .word,
        else => return null,
    };
    const kind: Kind = switch (instr.hw2 >> 7 & 7) {
        0 => .n,
        1 => .x,
        2 => .a,
        3 => .z,
        5 => .m,
        7 => .p,
        else => return null,
    };
    return .{ .qd = @intCast(instr.hw2 >> 13 & 7), .qm = @intCast(instr.hw2 >> 1 & 7), .size = size, .kind = kind };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const bank = &cpu.fp.bank;
    const old = mve.qreg.read(bank, f.qd);
    const m = mve.qreg.read(bank, f.qm);
    const result = mve.float.rint.rint(old, m, f.size, f.kind, mve_beats.mask(cpu), &cpu.fp.fpscr);
    mve.qreg.write(bank, f.qd, result);
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_rint = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !u128 {
    const instr = wide(hw1, hw2);
    const exec = test_rint.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
    return test_qreg.read(&cpu.fp.bank, 0);
}

// q1 = {2.5, -2.5, 1.5, -0.5} as F32.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0xBF000000_3FC00000_C0200000_40200000);
    return cpu;
}

test "each F32 rounding picks its own direction" {
    const cases = [_]struct { hw2: u16, out: u128 }{
        // N: {2, -2, 2, -0}
        .{ .hw2 = 0x0442, .out = 0x80000000_40000000_C0000000_40000000 },
        // A: {3, -3, 2, -1}
        .{ .hw2 = 0x0542, .out = 0xBF800000_40000000_C0400000_40400000 },
        // Z: {2, -2, 1, -0}
        .{ .hw2 = 0x05C2, .out = 0x80000000_3F800000_C0000000_40000000 },
        // M: {2, -3, 1, -1}
        .{ .hw2 = 0x06C2, .out = 0xBF800000_3F800000_C0400000_40000000 },
        // P: {3, -2, 2, -0}
        .{ .hw2 = 0x07C2, .out = 0x80000000_40000000_C0000000_40400000 },
    };
    for (cases) |c| {
        var cpu = loaded();
        try std.testing.expectEqual(c.out, try test_run(&cpu, 0xFFBA, c.hw2));
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ixc);
    }
}

test "vrintx.f32 rounds to nearest and raises IXC" {
    var cpu = loaded();
    try std.testing.expectEqual(@as(u128, 0x80000000_40000000_C0000000_40000000), try test_run(&cpu, 0xFFBA, 0x04C2));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ixc);
}

test "F16 forms: vrintn.f16 q7, q6 and vrintz.f16 q2, q4" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 6, 0x4100_C100_4100_C100_4100_C100_4100_C100);
    var instr = wide(0xFFB6, 0xE44C);
    try (test_rint.group.decode(instr) orelse return error.NotClaimed)(&cpu, instr);
    try std.testing.expectEqual(@as(u128, 0x4000_C000_4000_C000_4000_C000_4000_C000), test_qreg.read(&cpu.fp.bank, 7));
    test_qreg.write(&cpu.fp.bank, 4, 0x3E00_BE00_3E00_BE00_3E00_BE00_3E00_BE00);
    instr = wide(0xFFB6, 0x45C8);
    try (test_rint.group.decode(instr) orelse return error.NotClaimed)(&cpu, instr);
    try std.testing.expectEqual(@as(u128, 0x3C00_BC00_3C00_BC00_3C00_BC00_3C00_BC00), test_qreg.read(&cpu.fp.bank, 2));
}

test "the table routes every form here" {
    for ([_][2]u16{
        .{ 0xFFBA, 0x0442 }, .{ 0xFFBA, 0x04C2 }, .{ 0xFFBA, 0x0542 }, .{ 0xFFBA, 0x05C2 },
        .{ 0xFFBA, 0x06C2 }, .{ 0xFFBA, 0x07C2 }, .{ 0xFFB6, 0xE44C }, .{ 0xFFB6, 0x45C8 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_rint", hit.group);
    }
}

test "unclaimed: op 100 or 110, size 0 or 3, D or M set" {
    try std.testing.expect(test_rint.fields(wide(0xFFBA, 0x0642)) == null);
    try std.testing.expect(test_rint.fields(wide(0xFFBA, 0x0742)) == null);
    try std.testing.expect(test_rint.fields(wide(0xFFB2, 0x0442)) == null);
    try std.testing.expect(test_rint.fields(wide(0xFFBE, 0x0442)) == null);
    try std.testing.expect(test_rint.fields(wide(0xFFFA, 0x0442)) == null);
    try std.testing.expect(test_rint.fields(wide(0xFFBA, 0x0462)) == null);
}
