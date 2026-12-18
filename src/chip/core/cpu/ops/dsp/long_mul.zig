//! The DSP long multiplies (T1), each accumulating into RdHi:RdLo:
//!   SMLAL<x><y> on 0xFBC0, hw2[7:6] = 10: one signed halfword of Rn (N,
//!     hw2 bit 5) times one of Rm (M, hw2 bit 4).
//!   SMLALD on 0xFBC0 and SMLSLD on 0xFBD0, hw2[7:5] = 110: the bottom
//!     halves multiplied plus (SMLALD) or minus (SMLSLD) the top halves,
//!     with Rm's halves swapped when X (hw2 bit 4) is set.
//! The 64-bit accumulate wraps and none of them touches the flags.
//!
//! Left unclaimed: SP or PC in any register field, RdHi == RdLo
//! (UNPREDICTABLE), and the other hw2[7:4] rows, which belong to
//! ops/long.mul.zig (0000) or are unallocated.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const smlal: u16 = 0xFBC0;
    pub const smlsld: u16 = 0xFBD0;
    pub const halves_mask: u16 = 0x00C0;
    pub const halves: u16 = 0x0080;
    pub const dual_mask: u16 = 0x00E0;
    pub const dual: u16 = 0x00C0;
    pub const n_top: u16 = 0x0020;
    pub const m_top: u16 = 0x0010;
};

pub const Form = union(enum) {
    /// SMLAL<x><y>: which halves of Rn and Rm.
    halves: struct { n_top: bool, m_top: bool },
    /// SMLALD/SMLSLD.
    dual: struct { subtract: bool, swap: bool },
};

pub const group: op.Group = .{ .name = "dsp_long_mul", .decode = decode };

pub const Fields = struct {
    form: Form,
    rn: u4,
    rm: u4,
    rd_lo: u4,
    rd_hi: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4) return null;
        const form = formOf(instr.hw1 & encodings.mask, instr.hw2) orelse return null;
        return .{
            .form = form,
            .rn = @intCast(instr.hw1 & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
            .rd_lo = @intCast(instr.hw2 >> 12),
            .rd_hi = @intCast((instr.hw2 >> 8) & 0xF),
        };
    }
};

fn formOf(hw1: u16, hw2: u16) ?Form {
    const m_top = hw2 & encodings.m_top != 0;
    if (hw2 & encodings.dual_mask == encodings.dual) return switch (hw1) {
        encodings.smlal => .{ .dual = .{ .subtract = false, .swap = m_top } },
        encodings.smlsld => .{ .dual = .{ .subtract = true, .swap = m_top } },
        else => null,
    };
    if (hw1 == encodings.smlal and hw2 & encodings.halves_mask == encodings.halves) {
        return .{ .halves = .{ .n_top = hw2 & encodings.n_top != 0, .m_top = m_top } };
    }
    return null;
}

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rn) or spOrPc(f.rm) or spOrPc(f.rd_lo) or spOrPc(f.rd_hi)) return null;
    if (f.rd_lo == f.rd_hi) return null;
    return exec;
}

fn half(v: u32, top: bool) i64 {
    const h: u16 = @truncate(if (top) v >> 16 else v);
    return @as(i16, @bitCast(h));
}

/// The signed amount `form` adds to the accumulator for Rn and Rm.
pub fn product(form: Form, rn: u32, rm: u32) i64 {
    return switch (form) {
        .halves => |h| half(rn, h.n_top) * half(rm, h.m_top),
        .dual => |d| blk: {
            const p1 = half(rn, false) * half(rm, d.swap);
            const p2 = half(rn, true) * half(rm, !d.swap);
            break :blk if (d.subtract) p1 - p2 else p1 + p2;
        },
    };
}

/// RdHi:RdLo after accumulating `form`'s product into `acc`.
pub fn result(form: Form, rn: u32, rm: u32, acc: u64) u64 {
    return acc +% @as(u64, @bitCast(product(form, rn, rm)));
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const acc = (@as(u64, cpu.regs.get(f.rd_hi)) << 32) | cpu.regs.get(f.rd_lo);
    const sum = result(f.form, cpu.regs.get(f.rn), cpu.regs.get(f.rm), acc);
    cpu.regs.set(f.rd_lo, @truncate(sum));
    cpu.regs.set(f.rd_hi, @truncate(sum >> 32));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const dsp_long_mul = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs the op with r1:r0 = acc, r2 = rn, r3 = rm; returns r1:r0 and
/// checks the flags were left alone.
fn run(hw1: u16, hw2: u16, rn: u32, rm: u32, acc: u64) !u64 {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[0] = @truncate(acc);
    cpu.regs.low[1] = @truncate(acc >> 32);
    cpu.regs.low[2] = rn;
    cpu.regs.low[3] = rm;
    cpu.regs.xpsr = 0x0100_0000;
    const t_exec = dsp_long_mul.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(&cpu, wide(hw1, hw2));
    try std.testing.expectEqual(@as(u32, 0x0100_0000), cpu.regs.xpsr);
    return (@as(u64, cpu.regs.low[1]) << 32) | cpu.regs.low[0];
}

const Case = struct { hw1: u16, hw2: u16, rn: u32, rm: u32, acc: u64, want: u64 };

// rn = (top 3, bottom -2), rm = (top 5, bottom 7)
const rn_pair: u32 = 0x0003_FFFE;

const rm_pair: u32 = 0x0005_0007;

const cases = [_]Case{
    // smlalbb/bt/tb/tt pick the halves: -2*7, -2*5, 3*7, 3*5, plus 100
    .{ .hw1 = 0xFBC2, .hw2 = 0x0183, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 86 },
    .{ .hw1 = 0xFBC2, .hw2 = 0x0193, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 90 },
    .{ .hw1 = 0xFBC2, .hw2 = 0x01A3, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 121 },
    .{ .hw1 = 0xFBC2, .hw2 = 0x01B3, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 115 },
    // a negative product borrows across the 32-bit boundary: 0 + -14
    .{ .hw1 = 0xFBC2, .hw2 = 0x0183, .rn = rn_pair, .rm = rm_pair, .acc = 0, .want = 0xFFFF_FFFF_FFFF_FFF2 },
    // carry from RdLo into RdHi: 0xFFFF_FFFF + 1
    .{ .hw1 = 0xFBC2, .hw2 = 0x0183, .rn = 1, .rm = 1, .acc = 0xFFFF_FFFF, .want = 0x1_0000_0000 },
    // the accumulate wraps at 64 bits
    .{ .hw1 = 0xFBC2, .hw2 = 0x0183, .rn = 1, .rm = 1, .acc = 0xFFFF_FFFF_FFFF_FFFF, .want = 0 },
    // smlald: -2*7 + 3*5 = 1; smlaldx: -2*5 + 3*7 = 11
    .{ .hw1 = 0xFBC2, .hw2 = 0x01C3, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 101 },
    .{ .hw1 = 0xFBC2, .hw2 = 0x01D3, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 111 },
    // smlald of 0x8000 squared twice is 2^31, which needs RdHi's sign room
    .{ .hw1 = 0xFBC2, .hw2 = 0x01C3, .rn = 0x8000_8000, .rm = 0x8000_8000, .acc = 0, .want = 0x8000_0000 },
    // smlsld: -2*7 - 3*5 = -29; smlsldx: -2*5 - 3*7 = -31
    .{ .hw1 = 0xFBD2, .hw2 = 0x01C3, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 71 },
    .{ .hw1 = 0xFBD2, .hw2 = 0x01D3, .rn = rn_pair, .rm = rm_pair, .acc = 100, .want = 69 },
};

test "smlal<x><y>, smlald and smlsld against the Arm ARM pseudocode" {
    for (cases) |c| {
        try std.testing.expectEqual(c.want, try run(c.hw1, c.hw2, c.rn, c.rm, c.acc));
    }
}

test "the encodings it leaves alone" {
    const left = [_][2]u16{
        .{ 0xFBC2, 0x0103 }, // plain smlal: ops/long/mul.zig
        .{ 0xFBD2, 0x0183 }, // 0xFBD0 has no halfword form
        .{ 0xFBC2, 0x01E3 }, // hw2[7:5] = 111
        .{ 0xFBC2, 0x0083 }, // RdHi == RdLo
        .{ 0xFBC2, 0xD183 }, // RdLo = SP
        .{ 0xFBC2, 0x0F83 }, // RdHi = PC
        .{ 0xFBCD, 0x0183 }, // Rn = SP
        .{ 0xFBC2, 0x018F }, // Rm = PC
    };
    for (left) |pair| {
        try std.testing.expect(dsp_long_mul.group.decode(wide(pair[0], pair[1])) == null);
    }
}
