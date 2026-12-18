//! MVE VMOV, VMVN, VORR and VBIC (immediate, T1), predicated by VPR
//! (RA8EMU-633). hw1 is 111i 1111 1 D 000 imm3 and hw2 is Qd 0 cmode 0 1
//! op 1 imm4, with imm8 = i:imm3:imm4. D would name Q8 and above, so it
//! must be zero, and cmode 1111 with op set is UNDEFINED. The semantics
//! are in src/chip/core/cpu/mve/modimm/modimm.zig.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_int = @import("int/int.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const group: op.Group = .{ .name = "mve_modimm", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with i (bit 12) and imm3 (2:0) masked out.
    pub const hw1: u16 = 0xEF80;
    pub const hw1_mask: u16 = 0xEFF8;
    /// hw2 with Qd (15:13), cmode (11:8), op (5) and imm4 (3:0) masked out.
    pub const hw2: u16 = 0x0050;
    pub const hw2_mask: u16 = 0x10D0;
};

pub const Fields = struct { qd: u3, op: u1, cmode: u4, imm8: u8 };

/// The fields of an MVE modified-immediate encoding, or null when the
/// encoding is not one (including the UNDEFINED cmode 1111, op 1).
pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const f: Fields = .{
        .qd = @intCast(instr.hw2 >> 13),
        .op = @intCast(instr.hw2 >> 5 & 1),
        .cmode = @intCast(instr.hw2 >> 8 & 0xF),
        .imm8 = @intCast((instr.hw1 >> 12 & 1) << 7 | (instr.hw1 & 7) << 4 | (instr.hw2 & 0xF)),
    };
    _ = mve.modimm.kind(f.op, f.cmode) orelse return null;
    return f;
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const old = mve.qreg.read(&cpu.fp.bank, f.qd);
    mve_int.writePredicated(cpu, f.qd, mve.modimm.run(f.op, f.cmode, f.imm8, old).?);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_modimm = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = mve_modimm.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

test "fields splits imm8 across i, imm3 and imm4" {
    const f = mve_modimm.fields(wide(0xFF83, 0x665E)).?;
    try std.testing.expectEqual(@as(u3, 3), f.qd);
    try std.testing.expectEqual(@as(u4, 6), f.cmode);
    try std.testing.expectEqual(@as(u1, 0), f.op);
    try std.testing.expectEqual(@as(u8, 0xBE), f.imm8);
}

test "vmov.f32 q0, #-3.0 fills every lane" {
    var cpu: test_Cpu = .{ .bus = undefined };
    try test_run(&cpu, 0xFF80, 0x0F58);
    try std.testing.expectEqual(@as(u128, 0xC0400000_C0400000_C0400000_C0400000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vorr.i32 q3, #0xf keeps the other bits" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 3, 0xF0);
    try test_run(&cpu, 0xEF80, 0x615F);
    try std.testing.expectEqual(@as(u128, 0xF_0000000F_0000000F_000000FF), test_qreg.read(&cpu.fp.bank, 3));
}

test "cmode 1111 with op set and D set are not claimed" {
    try std.testing.expect(mve_modimm.group.decode(wide(0xFF80, 0x0F78)) == null);
    try std.testing.expect(mve_modimm.group.decode(wide(0xFFC2, 0x005B)) == null);
}
