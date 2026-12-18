//! MVE VQADD and VQSUB (vector) and the pairwise group VHADD, VRHADD,
//! VHSUB, VMAX, VMIN and VABD (vector), all T1, predicated by VPR
//! (RA8EMU-25). hw1 is 111U 1111 0 D size Qn 0, U selecting unsigned, and
//! hw2 is Qd 0 opc N 1 M x Qm 0. The opc:x pairs from LLVM's assembler are
//! below. VQADD and VQSUB set FPSCR.QC when an active lane saturates;
//! lanes the VPT block masks off neither change nor raise QC. The lane
//! semantics are in src/chip/core/cpu/mve/int/int.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const mve_int = @import("int.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.qreg.Size;
const Pairwise = mve.int.Pairwise;

pub const group: op.Group = .{ .name = "mve_int_pair", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw2 with Qd (15:13) and Qm (3:1) masked out, as mve_int.encodings.
    pub const vqadd: u16 = 0x0050;
    pub const vqsub: u16 = 0x0250;
    pub const vhadd: u16 = 0x0040;
    pub const vrhadd: u16 = 0x0140;
    pub const vhsub: u16 = 0x0240;
    pub const vmax: u16 = 0x0640;
    pub const vmin: u16 = 0x0650;
    pub const vabd: u16 = 0x0740;
};

const Kind = enum { vqadd, vqsub, vhadd, vrhadd, vhsub, vmax, vmin, vabd };

fn kindOf(tail: u16) ?Kind {
    const info = @typeInfo(Kind).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (tail == @field(encodings, name)) return @fromBackingInt(@intCast(value));
    }
    return null;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & mve_int.encodings.hw1_mask != mve_int.encodings.hw1) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const kind = kindOf(instr.hw2 & mve_int.encodings.hw2_mask) orelse return null;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    return switch (kind) {
        inline else => |k| switch (size) {
            0 => if (unsigned) execFor(k, .byte, true) else execFor(k, .byte, false),
            1 => if (unsigned) execFor(k, .half, true) else execFor(k, .half, false),
            else => if (unsigned) execFor(k, .word, true) else execFor(k, .word, false),
        },
    };
}

fn pairOf(comptime kind: Kind) Pairwise {
    return switch (kind) {
        .vhadd => .hadd,
        .vrhadd => .rhadd,
        .vhsub => .hsub,
        .vmax => .max,
        .vmin => .min,
        .vabd => .abd,
        else => unreachable,
    };
}

fn execFor(comptime kind: Kind, comptime size: Size, comptime unsigned: bool) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const a = mve.qreg.read(&cpu.fp.bank, r[1]);
            const b = mve.qreg.read(&cpu.fp.bank, r[2]);
            const result = switch (kind) {
                .vqadd, .vqsub => saturate(cpu, a, b, size, unsigned, kind == .vqsub),
                else => mve.int.pairwise(a, b, size, unsigned, comptime pairOf(kind)),
            };
            mve_int.writePredicated(cpu, r[0], result);
        }
    }.exec;
}

/// VQADD or VQSUB; QC is raised only by a lane the VPT block leaves active.
fn saturate(cpu: *Cpu, a: u128, b: u128, size: Size, unsigned: bool, sub: bool) u128 {
    const live = activeLanes(mve_beats.mask(cpu), size);
    if (mve.int.saturating(a & live, b & live, size, unsigned, sub).saturated) cpu.fp.fpscr.qc = 1;
    return mve.int.saturating(a, b, size, unsigned, sub).value;
}

/// All ones over each element whose lowest byte the mask enables.
pub fn activeLanes(mask: u16, size: Size) u128 {
    var out: u128 = 0;
    for (0..mve.qreg.lanes(size)) |k| {
        const e: u8 = @intCast(k);
        if (mve.predicate.active(mask, size, e)) out = mve.qreg.setElem(out, size, e, 0xFFFF_FFFF);
    }
    return out;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const pair = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = pair.group.decode(instr) orelse return error.NotClaimed;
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

test "vqadd.s8 clamps and raises QC; vqadd.u32 does not wrap" {
    var cpu = loaded(0x7F, 0x01);
    try run(&cpu, 0xEF02, 0x0054);
    try std.testing.expectEqual(@as(u128, 0x7F), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
    cpu = loaded(0xFFFF_FFF0, 0x20);
    try run(&cpu, 0xFF22, 0x0054);
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFFF), q0(&cpu) & 0xFFFF_FFFF);
}

test "vqsub.u8 floors at zero and vqsub.s16 without overflow leaves QC clear" {
    var cpu = loaded(0x05, 0x09);
    try run(&cpu, 0xFF02, 0x0254);
    try std.testing.expectEqual(@as(u128, 0), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
    cpu = loaded(0x0010, 0x0001);
    try run(&cpu, 0xEF12, 0x0254);
    try std.testing.expectEqual(@as(u128, 0x000F), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "a masked-off lane that would saturate leaves QC clear" {
    var cpu = loaded(0x7F00, 0x0100);
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0xFFFD }, 0b1000);
    try run(&cpu, 0xEF02, 0x0054);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
    try std.testing.expectEqual(@as(u128, 0), q0(&cpu) & 0xFF00);
}

test "the pairwise group: vhadd, vrhadd, vhsub, vmax, vmin, vabd" {
    const cases = [_]struct { hw1: u16, hw2: u16, expect: u128 }{
        .{ .hw1 = 0xFF02, .hw2 = 0x0044, .expect = 0x80 }, // vhadd.u8 0xFF+0x01 >> 1
        .{ .hw1 = 0xFF02, .hw2 = 0x0144, .expect = 0x80 }, // vrhadd.u8
        .{ .hw1 = 0xEF02, .hw2 = 0x0244, .expect = 0xFF }, // vhsub.s8 (-1 - 1) >> 1
        .{ .hw1 = 0xEF02, .hw2 = 0x0644, .expect = 0x01 }, // vmax.s8
        .{ .hw1 = 0xFF02, .hw2 = 0x0654, .expect = 0x01 }, // vmin.u8
        .{ .hw1 = 0xEF02, .hw2 = 0x0744, .expect = 0x02 }, // vabd.s8 |-1 - 1|
    };
    for (cases) |c| {
        var cpu = loaded(0xFF, 0x01);
        try run(&cpu, c.hw1, c.hw2);
        try std.testing.expectEqual(c.expect, q0(&cpu) & 0xFF);
    }
}

test "activeLanes follows each element's lowest byte" {
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFFF), pair.activeLanes(0x0001, .word));
    try std.testing.expectEqual(@as(u128, 0xFFFF_0000), pair.activeLanes(0x0004, .half));
}

test "the table routes the T1 encodings here" {
    for ([_][2]u16{ .{ 0xEF12, 0x0054 }, .{ 0xFF22, 0x0254 }, .{ 0xEF02, 0x0744 }, .{ 0xFF22, 0x0144 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int_pair", hit.group);
    }
}

test "unclaimed: size 3, Q8+, other opcodes" {
    try std.testing.expect(pair.group.decode(wide(0xEF32, 0x0054)) == null);
    try std.testing.expect(pair.group.decode(wide(0xEF42, 0x0054)) == null);
    try std.testing.expect(pair.group.decode(wide(0xEF02, 0x0754)) == null);
    try std.testing.expect(pair.group.decode(wide(0xEF02, 0x0844)) == null);
}
