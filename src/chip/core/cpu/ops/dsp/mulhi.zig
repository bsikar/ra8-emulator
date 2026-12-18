//! The most-significant-word multiplies (T1): SMMLA/SMMUL on 0xFB50 and
//! SMMLS on 0xFB60. Each forms the 64-bit signed product of Rn and Rm, adds
//! it to (SMMLA) or subtracts it from (SMMLS) Ra shifted up 32 bits, and
//! writes the top word to Rd. Ra = 1111 on 0xFB50 is SMMUL. R (hw2 bit 4)
//! adds 0x8000_0000 before the top word is taken, which rounds instead of
//! truncating. None of them touches the flags.
//!
//! Only bits 63:32 of the sum reach Rd, so wrapping 64-bit arithmetic gives
//! the same top word as the Arm ARM's unbounded integers.
//!
//! Left unclaimed: SP or PC in Rd, Rn or Rm, Ra = SP (UNPREDICTABLE), Ra =
//! 1111 on 0xFB60 (no SMMLS without an accumulator), and nonzero hw2[7:5].
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const smmla: u16 = 0xFB50;
    pub const smmls: u16 = 0xFB60;
    pub const hw2_zero: u16 = 0x00E0;
    pub const round_bit: u16 = 0x0010;
    pub const no_ra: u4 = 15;
    pub const round_add: u64 = 0x8000_0000;
};

pub const group: op.Group = .{ .name = "dsp_mulhi", .decode = decode };

pub const Fields = struct {
    subtract: bool,
    round: bool,
    rn: u4,
    ra: u4,
    rd: u4,
    rm: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
        const subtract = switch (instr.hw1 & encodings.mask) {
            encodings.smmla => false,
            encodings.smmls => true,
            else => return null,
        };
        return .{
            .subtract = subtract,
            .round = instr.hw2 & encodings.round_bit != 0,
            .rn = @intCast(instr.hw1 & 0xF),
            .ra = @intCast(instr.hw2 >> 12),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rn) or spOrPc(f.rm) or f.ra == 13) return null;
    if (f.subtract and f.ra == encodings.no_ra) return null;
    return exec;
}

/// Rd for `f` given Rn, Rm and the accumulator (null for SMMUL).
pub fn result(f: Fields, rn: u32, rm: u32, ra: ?u32) u32 {
    const product: i64 = @as(i64, @as(i32, @bitCast(rn))) * @as(i32, @bitCast(rm));
    const p: u64 = @bitCast(product);
    const acc: u64 = if (ra) |a| @as(u64, a) << 32 else 0;
    var sum = if (f.subtract) acc -% p else acc +% p;
    if (f.round) sum +%= encodings.round_add;
    return @truncate(sum >> 32);
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const ra: ?u32 = if (f.ra == encodings.no_ra) null else cpu.regs.get(f.ra);
    cpu.regs.set(f.rd, result(f, cpu.regs.get(f.rn), cpu.regs.get(f.rm), ra));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const dsp_mulhi = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs the op with r1 = rn, r2 = rm, r3 = ra; returns r0 and checks the
/// flags were left alone.
fn run(hw1: u16, hw2: u16, rn: u32, rm: u32, ra: u32) !u32 {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = rn;
    cpu.regs.low[2] = rm;
    cpu.regs.low[3] = ra;
    cpu.regs.xpsr = 0x0100_0000;
    const t_exec = dsp_mulhi.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(&cpu, wide(hw1, hw2));
    try std.testing.expectEqual(@as(u32, 0x0100_0000), cpu.regs.xpsr);
    return cpu.regs.low[0];
}

const Case = struct { hw1: u16, hw2: u16, rn: u32, rm: u32, ra: u32, want: u32 };

const cases = [_]Case{
    // smmul: 0x40000000 * 4 = 1 << 32
    .{ .hw1 = 0xFB51, .hw2 = 0xF002, .rn = 0x4000_0000, .rm = 4, .ra = 0, .want = 1 },
    // smmul of two negatives: -1 * -1 = 1, top word 0
    .{ .hw1 = 0xFB51, .hw2 = 0xF002, .rn = 0xFFFF_FFFF, .rm = 0xFFFF_FFFF, .ra = 0, .want = 0 },
    // smmul of opposite signs: -1 * 1 = -1, top word all ones
    .{ .hw1 = 0xFB51, .hw2 = 0xF002, .rn = 0xFFFF_FFFF, .rm = 1, .ra = 0, .want = 0xFFFF_FFFF },
    // smmulr rounds -1 up to 0
    .{ .hw1 = 0xFB51, .hw2 = 0xF012, .rn = 0xFFFF_FFFF, .rm = 1, .ra = 0, .want = 0 },
    // smmulr: 0x8000_0000 low word rounds up, 0x7FFF_FFFF does not
    .{ .hw1 = 0xFB51, .hw2 = 0xF012, .rn = 0x8000_0000, .rm = 0xFFFF_FFFF, .ra = 0, .want = 1 },
    .{ .hw1 = 0xFB51, .hw2 = 0xF012, .rn = 0x7FFF_FFFF, .rm = 1, .ra = 0, .want = 0 },
    // smmul of the most negative value squared: 2^62, top word 0x4000_0000
    .{ .hw1 = 0xFB51, .hw2 = 0xF002, .rn = 0x8000_0000, .rm = 0x8000_0000, .ra = 0, .want = 0x4000_0000 },
    // smmla adds Ra to the top word
    .{ .hw1 = 0xFB51, .hw2 = 0x3002, .rn = 0x4000_0000, .rm = 4, .ra = 10, .want = 11 },
    // smmla wraps: 0x7FFF_FFFF + 1 = 0x8000_0000
    .{ .hw1 = 0xFB51, .hw2 = 0x3002, .rn = 0x4000_0000, .rm = 4, .ra = 0x7FFF_FFFF, .want = 0x8000_0000 },
    // smmlar: (5 << 32) + 0x8000_0000 product low word rounds up
    .{ .hw1 = 0xFB51, .hw2 = 0x3012, .rn = 0x4000_0000, .rm = 2, .ra = 5, .want = 6 },
    // smmls subtracts: (10 << 32) - (1 << 32) = 9
    .{ .hw1 = 0xFB61, .hw2 = 0x3002, .rn = 0x4000_0000, .rm = 4, .ra = 10, .want = 9 },
    // smmls borrows from the top word: (10 << 32) - 1 = 9:FFFF_FFFF
    .{ .hw1 = 0xFB61, .hw2 = 0x3002, .rn = 1, .rm = 1, .ra = 10, .want = 9 },
    // smmlsr rounds that back up to 10
    .{ .hw1 = 0xFB61, .hw2 = 0x3012, .rn = 1, .rm = 1, .ra = 10, .want = 10 },
};

test "smmul, smmla and smmls against the Arm ARM pseudocode" {
    for (cases) |c| {
        try std.testing.expectEqual(c.want, try run(c.hw1, c.hw2, c.rn, c.rm, c.ra));
    }
}

test "the encodings it leaves alone" {
    const left = [_][2]u16{
        .{ 0xFB61, 0xF002 }, // smmls with Ra = 1111
        .{ 0xFB51, 0xD002 }, // Ra = SP
        .{ 0xFB51, 0xFD02 }, // Rd = SP
        .{ 0xFB5D, 0xF002 }, // Rn = SP
        .{ 0xFB51, 0xF00F }, // Rm = PC
        .{ 0xFB51, 0xF022 }, // hw2[7:5] nonzero
        .{ 0xFB71, 0xF002 }, // not this group
    };
    for (left) |pair| {
        try std.testing.expect(dsp_mulhi.group.decode(wide(pair[0], pair[1])) == null);
    }
}
