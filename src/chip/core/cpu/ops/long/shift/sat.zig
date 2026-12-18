//! Armv8.1-M single-register saturating and rounding shifts (T1): UQSHL,
//! URSHR, SRSHR and SQSHL by an immediate, UQRSHL and SQRSHR by a register.
//!
//! They sit in the RdaHi = 0b1111 corner of the long-shift space, with the
//! one register Rda in hw1[3:0]:
//!   imm: hw1 = 1110 1010 0101 Rda   hw2 = 0 imm3 1111 imm2 type 1111
//!        type 00 UQSHL, 01 URSHR, 10 SRSHR, 11 SQSHL; imm3:imm2 of 0 is 32
//!   reg: hw1 = 1110 1010 0101 Rda   hw2 = Rm 1111 00 type 1101
//!        type 00 UQRSHL, 10 SQRSHR; the amount is the signed Rm[7:0]
//! UQRSHL shifts left, rounding when the amount is negative; SQRSHR shifts
//! right with rounding, and left with saturation when the amount is
//! negative. A saturating clamp sets APSR.Q; no other flag changes.
//!
//! An Armv8.0-M core reads these as ORRS with PC as Rd; this core claims
//! them first, like the other long shifts (RA8EMU-138). Left unclaimed: Rda of SP or PC, Rm of SP, PC or Rda,
//! hw2 bit 15 set in the immediate form, hw2 bits 7:6 set or type 01 and 11
//! in the register form.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");
const xpsr_bits = @import("../../../regs.zig").xpsr_bits;

const chip_root = @import("../../../../../root.zig");

pub const Kind = enum { uqshl, urshr, srshr, sqshl, uqrshl, sqrshr };

pub const Fields = struct {
    rda: u4,
    kind: Kind,
    /// The immediate, 1 to 32; zero for the register forms.
    amount: u6 = 0,
    /// The amount register of the register forms.
    rm: ?u4 = null,
};

pub const Result = struct { value: u32, saturated: bool = false };

pub const group: op.Group = .{ .name = "long_shift_sat", .decode = decode, .oracle = true };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4) return null;
    if (instr.hw1 & 0xFFF0 != 0xEA50) return null;
    if (instr.hw2 & 0x0F00 != 0x0F00) return null;
    const rda: u4 = @intCast(instr.hw1 & 0xF);
    if (rda == 13 or rda == 15) return null;
    const kind_bits = (instr.hw2 >> 4) & 0x3;
    if (instr.hw2 & 0x000F == 0xF) {
        if (instr.hw2 & 0x8000 != 0) return null;
        const imm: u6 = @intCast((((instr.hw2 >> 12) & 0x7) << 2) | ((instr.hw2 >> 6) & 0x3));
        const kinds = [_]Kind{ .uqshl, .urshr, .srshr, .sqshl };
        return .{ .rda = rda, .kind = kinds[kind_bits], .amount = if (imm == 0) 32 else imm };
    }
    if (instr.hw2 & 0x00CF != 0x000D) return null;
    const kind: Kind = switch (kind_bits) {
        0b00 => .uqrshl,
        0b10 => .sqrshr,
        else => return null,
    };
    const rm: u4 = @intCast(instr.hw2 >> 12);
    if (rm == 13 or rm == 15 or rm == rda) return null;
    return .{ .rda = rda, .kind = kind, .rm = rm };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

/// `src` shifted left by `shift` as an unsigned value, saturating to 32
/// bits; a negative `shift` goes right, rounding when `round` is set.
pub fn unsignedShift(src: u32, shift: i16, round: bool) Result {
    if (shift <= -32 - @as(i16, @intFromBool(round))) return .{ .value = 0 };
    if (shift < 0) {
        if (!round) return .{ .value = src >> @as(u5, @intCast(-shift)) };
        const s = src >> @as(u5, @intCast(-shift - 1));
        return .{ .value = (s >> 1) + (s & 1) };
    }
    if (shift < 32) {
        const n: u5 = @intCast(shift);
        const val = src << n;
        if (val >> n == src) return .{ .value = val };
    } else if (src == 0) return .{ .value = 0 };
    return .{ .value = 0xFFFF_FFFF, .saturated = true };
}

/// The signed counterpart of unsignedShift: saturates to the 32-bit signed
/// range, and a rounded shift of 32 or more is zero.
pub fn signedShift(src: i32, shift: i16, round: bool) Result {
    if (shift <= -32) return .{ .value = if (round) 0 else @bitCast(src >> 31) };
    if (shift < 0) {
        if (!round) return .{ .value = @bitCast(src >> @as(u5, @intCast(-shift))) };
        const s = src >> @as(u5, @intCast(-shift - 1));
        return .{ .value = @bitCast((s >> 1) + (s & 1)) };
    }
    if (shift < 32) {
        const n: u5 = @intCast(shift);
        const val: i32 = @bitCast(@as(u32, @bitCast(src)) << n);
        if (val >> n == src) return .{ .value = @bitCast(val) };
    } else if (src == 0) return .{ .value = 0 };
    return .{ .value = if (src >= 0) 0x7FFF_FFFF else 0x8000_0000, .saturated = true };
}

/// What the instruction leaves in Rda, given Rda and, for the register
/// forms, the value of Rm.
pub fn compute(f: Fields, src: u32, rm_value: u32) Result {
    const amount: i16 = f.amount;
    const by: i16 = @as(i8, @bitCast(@as(u8, @truncate(rm_value))));
    const signed: i32 = @bitCast(src);
    return switch (f.kind) {
        .uqshl => unsignedShift(src, amount, false),
        .urshr => unsignedShift(src, -amount, true),
        .srshr => signedShift(signed, -amount, true),
        .sqshl => signedShift(signed, amount, false),
        .uqrshl => unsignedShift(src, by, true),
        .sqrshr => signedShift(signed, -by, true),
    };
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const rm_value = if (f.rm) |m| cpu.regs.get(m) else 0;
    const r = compute(f, cpu.regs.get(f.rda), rm_value);
    cpu.regs.set(f.rda, r.value);
    if (r.saturated) cpu.regs.xpsr |= xpsr_bits.q;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const sat = @This();

const table = chip_root.core.cpu.ops.table;

const q_bit: u32 = 1 << 27;

const uqshl5: u16 = 0x1F4F;

// uqshl r2, #5
const urshr5: u16 = 0x1F5F;

// urshr r2, #5
const srshr5: u16 = 0x1F6F;

// srshr r2, #5
const sqshl5: u16 = 0x1F7F;

// sqshl r2, #5
const test_uqrshl: u16 = 0x4F0D;

// uqrshl r2, r4
const test_sqrshr: u16 = 0x4F2D;

// sqrshr r2, r4

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

const Out = struct { value: u32, q: bool };

/// Runs the op on Rda = r2 (r12 for hw1 0xEA5C) with r4 = `amount`, from
/// a clear Q; checks r4 and the other xPSR bits are untouched.
fn run(hw1: u16, hw2: u16, value: u32, amount: u32) !Out {
    var cpu: test_Cpu = .{ .bus = undefined };
    const rda: u4 = @intCast(hw1 & 0xF);
    cpu.regs.set(rda, value);
    cpu.regs.set(4, amount);
    cpu.regs.xpsr = 0xF100_0000;
    const instr = wide(hw1, hw2);
    const t_exec = sat.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0xF100_0000), cpu.regs.xpsr & ~q_bit);
    if (rda != 4) try std.testing.expectEqual(amount, cpu.regs.get(4));
    return .{ .value = cpu.regs.get(rda), .q = cpu.regs.xpsr & q_bit != 0 };
}

fn expectRun(hw2: u16, value: u32, amount: u32, want: u32, want_q: bool) !void {
    const got = try run(0xEA52, hw2, value, amount);
    try std.testing.expectEqual(want, got.value);
    try std.testing.expectEqual(want_q, got.q);
}

test "the immediate forms decode Rda, the kind and the amount" {
    const f = sat.fields(wide(0xEA52, uqshl5)).?;
    try std.testing.expectEqual(@as(u4, 2), f.rda);
    try std.testing.expectEqual(sat.Kind.uqshl, f.kind);
    try std.testing.expectEqual(@as(u6, 5), f.amount);
    try std.testing.expectEqual(sat.Kind.urshr, sat.fields(wide(0xEA52, urshr5)).?.kind);
    try std.testing.expectEqual(sat.Kind.srshr, sat.fields(wide(0xEA52, srshr5)).?.kind);
    try std.testing.expectEqual(sat.Kind.sqshl, sat.fields(wide(0xEA52, sqshl5)).?.kind);
    try std.testing.expectEqual(@as(u6, 1), sat.fields(wide(0xEA52, 0x0F4F)).?.amount);
    try std.testing.expectEqual(@as(u6, 32), sat.fields(wide(0xEA52, 0x0F1F)).?.amount);
    try std.testing.expectEqual(@as(u6, 31), sat.fields(wide(0xEA5C, 0x7FFF)).?.amount);
}

test "the register forms decode Rda and Rm" {
    const f = sat.fields(wide(0xEA52, test_uqrshl)).?;
    try std.testing.expectEqual(sat.Kind.uqrshl, f.kind);
    try std.testing.expectEqual(@as(?u4, 4), f.rm);
    try std.testing.expectEqual(sat.Kind.sqrshr, sat.fields(wide(0xEA52, test_sqrshr)).?.kind);
}

test "uqshl saturates to all ones and sets Q" {
    try expectRun(uqshl5, 0x0100_0000, 0, 0x2000_0000, false);
    try expectRun(uqshl5, 0x0800_0000, 0, 0xFFFF_FFFF, true);
    try expectRun(0x0F4F, 0x8000_0000, 0, 0xFFFF_FFFF, true);
}

test "sqshl saturates toward the sign it started with" {
    try expectRun(sqshl5, 0x0100_0000, 0, 0x2000_0000, false);
    try expectRun(sqshl5, 0xFFFF_FFFF, 0, 0xFFFF_FFE0, false);
    try expectRun(sqshl5, 0x0400_0000, 0, 0x7FFF_FFFF, true);
    try expectRun(sqshl5, 0xF800_0000, 0, 0x8000_0000, true);
    const r12 = try run(0xEA5C, 0x7FFF, 1, 0);
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), r12.value);
    try std.testing.expect(r12.q);
}

test "urshr and srshr round half up and never saturate" {
    try expectRun(urshr5, 0x30, 0, 2, false);
    try expectRun(urshr5, 0x2F, 0, 1, false);
    try expectRun(0x0F1F, 0x8000_0000, 0, 1, false);
    try expectRun(0x0F1F, 0x7FFF_FFFF, 0, 0, false);
    try expectRun(0x0F5F, 0xFFFF_FFFF, 0, 0x8000_0000, false); // urshr #1
    try expectRun(srshr5, 0xFFFF_FFD0, 0, 0xFFFF_FFFF, false); // -1.5 to -1
    try expectRun(srshr5, 0x30, 0, 2, false);
    try expectRun(0x0F2F, 0x8000_0000, 0, 0, false); // srshr #32
    try expectRun(0x0F2F, 0x7FFF_FFFF, 0, 0, false);
}

test "uqrshl goes left saturating and right rounding by the signed byte" {
    try expectRun(test_uqrshl, 0x1000_0000, 3, 0x8000_0000, false);
    try expectRun(test_uqrshl, 0x1000_0000, 4, 0xFFFF_FFFF, true);
    try expectRun(test_uqrshl, 0x0100_0000, 0x0104, 0x1000_0000, false);
    try expectRun(test_uqrshl, 0x18, 0xFFFF_FFFC, 2, false); // 1.5 to 2
    try expectRun(test_uqrshl, 0x8000_0000, 0xFFFF_FFE0, 1, false); // -32
    try expectRun(test_uqrshl, 0xFFFF_FFFF, 0xFFFF_FFDF, 0, false); // -33
    try expectRun(test_uqrshl, 0, 32, 0, false);
    try expectRun(test_uqrshl, 1, 32, 0xFFFF_FFFF, true);
}

test "sqrshr goes right rounding and left saturating by the signed byte" {
    try expectRun(test_sqrshr, 0xFFFF_FFE8, 4, 0xFFFF_FFFF, false); // -1.5 to -1
    try expectRun(test_sqrshr, 0x8000_0000, 31, 0xFFFF_FFFF, false);
    try expectRun(test_sqrshr, 0x8000_0000, 32, 0, false);
    try expectRun(test_sqrshr, 0x0800_0000, 0xFFFF_FFFC, 0x7FFF_FFFF, true);
    try expectRun(test_sqrshr, 0xFFFF_FFFB, 0x80, 0x8000_0000, true); // -128: left 128
    try expectRun(test_sqrshr, 0, 0x80, 0, false);
}

test "a result that does not saturate leaves Q as it was" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(2, 1);
    cpu.regs.xpsr = q_bit;
    const instr = wide(0xEA52, uqshl5);
    try sat.group.decode(instr).?(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 32), cpu.regs.get(2));
    try std.testing.expectEqual(q_bit, cpu.regs.xpsr);
}

test "the forms this group leaves alone" {
    const left = [_][2]u16{
        .{ 0xEA5D, uqshl5 }, // Rda = SP
        .{ 0xEA5F, uqshl5 }, // Rda = PC
        .{ 0xEA52, 0x9F4F }, // hw2 bit 15 set
        .{ 0xEA52, 0x4F1D }, // register type 01
        .{ 0xEA52, 0x4F3D }, // register type 11
        .{ 0xEA52, 0x4F4D }, // register hw2 bit 6 set
        .{ 0xEA52, 0xDF0D }, // Rm = SP
        .{ 0xEA52, 0xFF0D }, // Rm = PC
        .{ 0xEA52, 0x2F0D }, // Rm = Rda
        .{ 0xEA52, 0x134F }, // lsll r2, r3, #5
        .{ 0xEA52, 0x430D }, // lsll r2, r3, r4
    };
    for (left) |pair| {
        try std.testing.expect(sat.group.decode(wide(pair[0], pair[1])) == null);
    }
}

test "no earlier group claims these encodings" {
    const mine = [_][2]u16{
        .{ 0xEA52, uqshl5 }, .{ 0xEA52, urshr5 },      .{ 0xEA52, srshr5 },
        .{ 0xEA52, sqshl5 }, .{ 0xEA52, test_uqrshl }, .{ 0xEA52, test_sqrshr },
        .{ 0xEA5C, 0x7FFF }, .{ 0xEA53, uqshl5 },
    };
    for (mine) |pair| {
        for (table.groups) |g| {
            if (g.decode(wide(pair[0], pair[1])) == null) continue;
            try std.testing.expectEqualStrings("long_shift_sat", g.name);
            break;
        }
    }
}

test "the group has a lockstep oracle" {
    try std.testing.expect(sat.group.oracle);
}

test "seam port: uqshl r2, #5 clamps to all ones and sets Q" {
    try expectRun(uqshl5, 0x0800_0000, 0, 0xFFFF_FFFF, true);
}
