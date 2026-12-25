//! APSR.NZCV and the arithmetic that produces it, per the Arm ARM pseudocode
//! (AddWithCarry), plus the IT-block test the 16-bit data-processing forms
//! need: outside an IT block they set the flags, inside one they do not.
const std = @import("std");

const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

pub const bits = struct {
    pub const n: u32 = 1 << 31;
    pub const z: u32 = 1 << 30;
    pub const c: u32 = 1 << 29;
    pub const v: u32 = 1 << 28;
    /// EPSR.IT[1:0] at [26:25] and IT[7:2] at [15:10].
    pub const it: u32 = (0x3 << 25) | (0x3F << 10);
    /// EPSR.IT[3:0] (the IT block mask): IT[1:0] at [26:25] and IT[3:2] at [11:10].
    pub const it_mask: u32 = (0x3 << 25) | (0x3 << 10);
};

pub const Sum = struct {
    result: u32,
    carry: bool,
    overflow: bool,
};

/// AddWithCarry(x, y, carry_in).
pub fn addWithCarry(x: u32, y: u32, carry_in: bool) Sum {
    const wide = @as(u64, x) + @as(u64, y) + @intFromBool(carry_in);
    const result: u32 = @truncate(wide);
    const sx: i64 = @as(i32, @bitCast(x));
    const sy: i64 = @as(i32, @bitCast(y));
    const signed_sum = sx + sy + @intFromBool(carry_in);
    return .{
        .result = result,
        .carry = wide >> 32 != 0,
        .overflow = signed_sum != @as(i32, @bitCast(result)),
    };
}

pub fn carry(file: *const regs.Regs) bool {
    return file.xpsr & bits.c != 0;
}

pub fn inItBlock(file: *const regs.Regs) bool {
    return file.xpsr & bits.it_mask != 0;
}

fn put(file: *regs.Regs, bit: u32, on: bool) void {
    file.xpsr = if (on) file.xpsr | bit else file.xpsr & ~bit;
}

pub fn setNZ(file: *regs.Regs, result: u32) void {
    put(file, bits.n, result & (1 << 31) != 0);
    put(file, bits.z, result == 0);
}

pub fn setNZC(file: *regs.Regs, result: u32, carry_out: bool) void {
    setNZ(file, result);
    put(file, bits.c, carry_out);
}

pub fn setNZCV(file: *regs.Regs, sum: Sum) void {
    setNZC(file, sum.result, sum.carry);
    put(file, bits.v, sum.overflow);
}

const flags = @This();

const test_regs = chip_root.core.cpu.regs;

const Case = struct { x: u32, y: u32, c: bool, result: u32, carry: bool, overflow: bool };

test "AddWithCarry matches the pseudocode on the edge cases" {
    const cases = [_]Case{
        .{ .x = 1, .y = 2, .c = false, .result = 3, .carry = false, .overflow = false },
        .{ .x = 0xFFFF_FFFF, .y = 1, .c = false, .result = 0, .carry = true, .overflow = false },
        .{ .x = 0x7FFF_FFFF, .y = 1, .c = false, .result = 0x8000_0000, .carry = false, .overflow = true },
        .{ .x = 0x8000_0000, .y = 0x8000_0000, .c = false, .result = 0, .carry = true, .overflow = true },
        // 5 - 5 as 5 + NOT 5 + 1: no borrow, so C set
        .{ .x = 5, .y = ~@as(u32, 5), .c = true, .result = 0, .carry = true, .overflow = false },
        // 3 - 5: borrow, C clear
        .{ .x = 3, .y = ~@as(u32, 5), .c = true, .result = 0xFFFF_FFFE, .carry = false, .overflow = false },
        .{ .x = 0xFFFF_FFFF, .y = 0xFFFF_FFFF, .c = true, .result = 0xFFFF_FFFF, .carry = true, .overflow = false },
    };
    for (cases) |case| {
        const sum = flags.addWithCarry(case.x, case.y, case.c);
        try std.testing.expectEqual(case.result, sum.result);
        try std.testing.expectEqual(case.carry, sum.carry);
        try std.testing.expectEqual(case.overflow, sum.overflow);
    }
}

test "setting flags touches only NZCV" {
    var file: test_regs.Regs = .{ .xpsr = test_regs.xpsr_bits.thumb | 0x0F };
    flags.setNZCV(&file, .{ .result = 0, .carry = true, .overflow = true });
    try std.testing.expectEqual(
        test_regs.xpsr_bits.thumb | 0x0F | flags.bits.z | flags.bits.c | flags.bits.v,
        file.xpsr,
    );
    flags.setNZ(&file, 0x8000_0000);
    try std.testing.expectEqual(
        test_regs.xpsr_bits.thumb | 0x0F | flags.bits.n | flags.bits.c | flags.bits.v,
        file.xpsr,
    );
}

test "an IT block is active only when IT[3:0] is non-zero, not on EPSR.ECI" {
    var file: test_regs.Regs = .{ .xpsr = test_regs.xpsr_bits.thumb };
    try std.testing.expect(!flags.inItBlock(&file));
    // Non-zero IT[7:4] with zero IT[3:0] is EPSR.ECI, not an IT block (DDI0553 InITBlock).
    file.xpsr = test_regs.xpsr_bits.thumb | (1 << 12);
    try std.testing.expect(!flags.inItBlock(&file));
    file.xpsr = test_regs.xpsr_bits.thumb | (0x5 << 12);
    try std.testing.expect(!flags.inItBlock(&file));
    // IT[3:2] at bit 10..11 and IT[1:0] at bit 25..26 indicate an active IT block.
    file.xpsr = test_regs.xpsr_bits.thumb | (1 << 10);
    try std.testing.expect(flags.inItBlock(&file));
    file.xpsr = test_regs.xpsr_bits.thumb | (1 << 25);
    try std.testing.expect(flags.inItBlock(&file));
}
