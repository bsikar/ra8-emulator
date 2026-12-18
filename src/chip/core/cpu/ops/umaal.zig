//! UMAAL (T1): RdHi:RdLo = Rn * Rm + RdHi + RdLo, all unsigned. The sum always
//! fits in 64 bits. src/chip/core/cpu/ops/long/mul.zig owns the hw2[7:4] = 0000 rows on 0xFBE0
//! (UMLAL); this is the 0110 row.
//!
//! Left unclaimed: SP or PC anywhere, and RdLo == RdHi (UNPREDICTABLE).
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const umaal: u16 = 0xFBE0;
    pub const hw2_op_mask: u16 = 0x00F0;
    pub const hw2_op: u16 = 0x0060;
};

pub const group: op.Group = .{ .name = "umaal", .decode = decode };

pub const Fields = struct {
    rn: u4,
    rm: u4,
    rd_lo: u4,
    rd_hi: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.umaal) return null;
        if (instr.hw2 & encodings.hw2_op_mask != encodings.hw2_op) return null;
        return .{
            .rn = @intCast(instr.hw1 & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
            .rd_lo = @intCast(instr.hw2 >> 12),
            .rd_hi = @intCast((instr.hw2 >> 8) & 0xF),
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rn) or spOrPc(f.rm) or spOrPc(f.rd_lo) or spOrPc(f.rd_hi)) return null;
    if (f.rd_lo == f.rd_hi) return null;
    return exec;
}

/// The 64-bit result for the given operands.
pub fn result(rn: u32, rm: u32, hi: u32, lo: u32) u64 {
    return @as(u64, rn) * rm + hi + lo;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const r = cpu.regs;
    const v = result(r.get(f.rn), r.get(f.rm), r.get(f.rd_hi), r.get(f.rd_lo));
    cpu.regs.set(f.rd_lo, @truncate(v));
    cpu.regs.set(f.rd_hi, @truncate(v >> 32));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_umaal = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// umaal r0, r1, r2, r3: r1:r0 = r2 * r3 + r1 + r0. Returns r1:r0.
fn run(lo: u32, hi: u32, rn: u32, rm: u32) !u64 {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[0] = lo;
    cpu.regs.low[1] = hi;
    cpu.regs.low[2] = rn;
    cpu.regs.low[3] = rm;
    const i = wide(0xFBE2, 0x0163);
    const t_exec = test_umaal.group.decode(i) orelse return error.NotClaimed;
    try t_exec(&cpu, i);
    return (@as(u64, cpu.regs.low[1]) << 32) | cpu.regs.low[0];
}

test "umaal adds both halves to the product" {
    try std.testing.expectEqual(@as(u64, 6 * 7 + 5 + 3), try run(3, 5, 6, 7));
}

test "umaal at the maximum operands fills 64 bits exactly" {
    const m: u32 = 0xFFFF_FFFF;
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFF_FFFF_FFFF), try run(m, m, m, m));
}

test "umlal row, sp/pc and RdLo == RdHi stay unclaimed" {
    try std.testing.expect(test_umaal.group.decode(wide(0xFBE2, 0x0103)) == null); // UMLAL
    try std.testing.expect(test_umaal.group.decode(wide(0xFBED, 0x0163)) == null); // Rn = SP
    try std.testing.expect(test_umaal.group.decode(wide(0xFBE2, 0x016F)) == null); // Rm = PC
    try std.testing.expect(test_umaal.group.decode(wide(0xFBE2, 0x0F63)) == null); // RdHi = PC
    try std.testing.expect(test_umaal.group.decode(wide(0xFBE2, 0x1163)) == null); // RdLo == RdHi
}
