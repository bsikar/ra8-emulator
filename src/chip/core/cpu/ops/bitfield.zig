//! The bitfield instructions with a plain binary immediate: SBFX and UBFX
//! extract a field and sign- or zero-extend it, BFI inserts the low bits of
//! Rn into Rd, and BFC (BFI with Rn = PC) clears a field of Rd. None of them
//! touch the flags.
//!
//! Left unclaimed as UNPREDICTABLE: Rd or Rn of SP or PC (Rn = PC is BFC), an
//! extract running past bit 31, and an insert whose msb sits below its lsb.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const sbfx: u16 = 0xF340;
    pub const bfi: u16 = 0xF360;
    pub const ubfx: u16 = 0xF3C0;
    /// hw2[15] and hw2[5] are zero in all three.
    pub const hw2_zero: u16 = 0x8020;
};

pub const group: op.Group = .{ .name = "bitfield", .decode = decode };

pub const Kind = enum { sbfx, ubfx, bfi };

pub const Fields = struct {
    kind: Kind,
    rn: u4,
    rd: u4,
    lsb: u5,
    /// widthm1 for the extracts, msb for the insert.
    top: u5,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
        const kind: Kind = switch (instr.hw1 & encodings.mask) {
            encodings.sbfx => .sbfx,
            encodings.ubfx => .ubfx,
            encodings.bfi => .bfi,
            else => return null,
        };
        const imm3: u5 = @intCast((instr.hw2 >> 12) & 0x7);
        const imm2: u5 = @intCast((instr.hw2 >> 6) & 0x3);
        return .{
            .kind = kind,
            .rn = @intCast(instr.hw1 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .lsb = (imm3 << 2) | imm2,
            .top = @intCast(instr.hw2 & 0x1F),
        };
    }

    /// Whether this is an encoding the architecture defines a result for.
    pub fn valid(self: Fields) bool {
        if (self.rd == 13 or self.rd == 15 or self.rn == 13) return false;
        return switch (self.kind) {
            .bfi => self.top >= self.lsb,
            .sbfx, .ubfx => self.rn != 15 and @as(u6, self.lsb) + self.top <= 31,
        };
    }
};

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    return if (f.valid()) exec else null;
}

/// A mask of `width` ones starting at bit 0; `width` is 1 to 32.
pub fn ones(width: u6) u32 {
    return if (width == 32) ~@as(u32, 0) else (@as(u32, 1) << @intCast(width)) - 1;
}

/// The value Rd gets, given the current Rn (0 for BFC) and Rd.
pub fn result(f: Fields, rn: u32, rd: u32) u32 {
    switch (f.kind) {
        .bfi => {
            const field = ones(@as(u6, f.top) - f.lsb + 1) << f.lsb;
            return (rd & ~field) | ((rn << f.lsb) & field);
        },
        .ubfx => return (rn >> f.lsb) & ones(@as(u6, f.top) + 1),
        .sbfx => {
            const shl: u5 = @intCast(31 - (@as(u6, f.lsb) + f.top));
            const shr: u5 = @intCast(31 - @as(u6, f.top));
            const signed: i32 = @bitCast(rn << shl);
            return @bitCast(signed >> shr);
        },
    }
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const rn = if (f.rn == 15) 0 else cpu.regs.get(f.rn);
    cpu.regs.set(f.rd, result(f, rn, cpu.regs.get(f.rd)));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const bitfield = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const t_exec = bitfield.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(cpu, wide(hw1, hw2));
}

test "ubfx r2, r1, #8, #8 is the blink_hal and threadx_blink encoding" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x1234_ABCD;
    try run(&cpu, 0xF3C1, 0x2207);
    try std.testing.expectEqual(@as(u32, 0xAB), cpu.regs.low[2]);
}

test "sbfx sign-extends the field and keeps a positive one" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x0000_0F00;
    try run(&cpu, 0xF341, 0x2203); // sbfx r2, r1, #8, #4
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[2]);
    cpu.regs.low[1] = 0x0000_0700;
    try run(&cpu, 0xF341, 0x2203);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.low[2]);
}

test "a full-width extract returns Rn" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x8765_4321;
    try run(&cpu, 0xF3C1, 0x021F); // ubfx r2, r1, #0, #32
    try std.testing.expectEqual(@as(u32, 0x8765_4321), cpu.regs.low[2]);
    try run(&cpu, 0xF341, 0x031F); // sbfx r3, r1, #0, #32
    try std.testing.expectEqual(@as(u32, 0x8765_4321), cpu.regs.low[3]);
}

test "bfi inserts and bfc clears" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0xFFFF_FF5A;
    cpu.regs.low[2] = 0x1111_1111;
    try run(&cpu, 0xF361, 0x120B); // bfi r2, r1, #4, #8 (msb 11)
    try std.testing.expectEqual(@as(u32, 0x1111_15A1), cpu.regs.low[2]);
    try run(&cpu, 0xF36F, 0x121F); // bfc r2, #4, #28 (msb 31)
    try std.testing.expectEqual(@as(u32, 0x0000_0001), cpu.regs.low[2]);
}

test "unpredictable forms stay unclaimed" {
    try std.testing.expect(bitfield.group.decode(wide(0xF3C1, 0x7F07)) == null); // lsb 28 + width 8
    try std.testing.expect(bitfield.group.decode(wide(0xF361, 0x2203)) == null); // msb below lsb
    try std.testing.expect(bitfield.group.decode(wide(0xF3C1, 0x2D07)) == null); // Rd = SP
    try std.testing.expect(bitfield.group.decode(wide(0xF3CF, 0x2207)) == null); // ubfx Rn = PC
    try std.testing.expect(bitfield.group.decode(wide(0xF3C1, 0x2227)) == null); // hw2[5] set
}
