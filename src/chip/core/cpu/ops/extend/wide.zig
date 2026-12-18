//! The 32-bit extends with a rotation (T2) and their accumulating forms (T1):
//! SXTH/SXTAH, UXTH/UXTAH, SXTB/SXTAB and UXTB/UXTAB. Rm is rotated right by
//! 0, 8, 16 or 24, the low halfword or byte is sign- or zero-extended, and the
//! A forms add Rn. Rn = PC is the plain form. No flags change. The extension
//! itself reuses src/chip/core/cpu/ops/extend/extend.zig.
//!
//! Left unclaimed: Rd or Rm of SP or PC and Rn of SP (UNPREDICTABLE), and the
//! dual-halfword SXTB16/UXTB16 rows from the DSP extension.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const extend = @import("extend.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const sxth: u16 = 0xFA00;
    pub const uxth: u16 = 0xFA10;
    pub const sxtb: u16 = 0xFA40;
    pub const uxtb: u16 = 0xFA50;
    /// hw2 with Rd ([11:8]), rotate ([5:4]) and Rm ([3:0]) masked out.
    pub const hw2_mask: u16 = 0xF0C0;
    pub const hw2_fixed: u16 = 0xF080;
};

pub const group: op.Group = .{ .name = "extend_wide", .decode = decode };

pub const Fields = struct {
    kind: extend.Kind,
    rn: u4,
    rd: u4,
    rm: u4,
    /// The right rotation of Rm in bits: 0, 8, 16 or 24.
    rotation: u5,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_mask != encodings.hw2_fixed) return null;
        const kind: extend.Kind = switch (instr.hw1 & encodings.mask) {
            encodings.sxth => .sxth,
            encodings.uxth => .uxth,
            encodings.sxtb => .sxtb,
            encodings.uxtb => .uxtb,
            else => return null,
        };
        const rot: u5 = @intCast((instr.hw2 >> 4) & 0x3);
        return .{
            .kind = kind,
            .rn = @intCast(instr.hw1 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
            .rotation = rot * 8,
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rm) or f.rn == 13) return null;
    return exec;
}

/// What Rd gets from Rm, and from Rn when it accumulates (`rn` is null for
/// the plain form).
pub fn result(f: Fields, rm: u32, rn: ?u32) u32 {
    const value = extend.apply(f.kind, std.math.rotr(u32, rm, f.rotation));
    return if (rn) |base| base +% value else value;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const rn: ?u32 = if (f.rn == 15) null else cpu.regs.get(f.rn);
    cpu.regs.set(f.rd, result(f, cpu.regs.get(f.rm), rn));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const extend_wide = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const t_exec = extend_wide.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(cpu, wide(hw1, hw2));
}

test "uxtb.w and sxtb.w r0, r1 with no rotation" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x1234_5680;
    try run(&cpu, 0xFA5F, 0xF081);
    try std.testing.expectEqual(@as(u32, 0x80), cpu.regs.low[0]);
    try run(&cpu, 0xFA4F, 0xF081);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF80), cpu.regs.low[0]);
}

test "the rotation picks the byte or halfword" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x8899_AABB;
    try run(&cpu, 0xFA5F, 0xF0A1); // uxtb r0, r1, ror #16
    try std.testing.expectEqual(@as(u32, 0x99), cpu.regs.low[0]);
    try run(&cpu, 0xFA0F, 0xF0B1); // sxth r0, r1, ror #24
    try std.testing.expectEqual(@as(u32, 0xFFFF_BB88), cpu.regs.low[0]);
    try run(&cpu, 0xFA1F, 0xF0A1); // uxth r0, r1, ror #16
    try std.testing.expectEqual(@as(u32, 0x8899), cpu.regs.low[0]);
}

test "the accumulating forms add Rn and wrap" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x0000_00FF;
    cpu.regs.low[2] = 0xFFFF_FF02;
    try run(&cpu, 0xFA42, 0xF081); // sxtab r0, r2, r1
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF01), cpu.regs.low[0]);
    try run(&cpu, 0xFA52, 0xF081); // uxtab r0, r2, r1
    try std.testing.expectEqual(@as(u32, 0x0000_0001), cpu.regs.low[0]);
    cpu.regs.low[1] = 0x0001_0000;
    try run(&cpu, 0xFA12, 0xF0A1); // uxtah r0, r2, r1, ror #16
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF03), cpu.regs.low[0]);
}

test "sp/pc, the DSP rows and a set hw2[6] stay unclaimed" {
    try std.testing.expect(extend_wide.group.decode(wide(0xFA5F, 0xFD81)) == null); // Rd = SP
    try std.testing.expect(extend_wide.group.decode(wide(0xFA5F, 0xF08F)) == null); // Rm = PC
    try std.testing.expect(extend_wide.group.decode(wide(0xFA5D, 0xF081)) == null); // Rn = SP
    try std.testing.expect(extend_wide.group.decode(wide(0xFA2F, 0xF081)) == null); // SXTB16
    try std.testing.expect(extend_wide.group.decode(wide(0xFA3F, 0xF081)) == null); // UXTB16
    try std.testing.expect(extend_wide.group.decode(wide(0xFA5F, 0xF0C1)) == null); // hw2[6] set
}
