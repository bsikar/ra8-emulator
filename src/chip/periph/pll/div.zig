//! The code-to-ratio maps PLL1's configuration registers carry: PLLCCR's
//! input divider and multiplier packing, and PLLCCR2's three output dividers.
//!
//! Each field encodes its ratio differently and none of them is a plain
//! binary ratio, so the tables live here and the block that answers on the
//! bus holds bytes and counters only.

const std = @import("std");

/// PLLCCR.PLIDIV[1:0], the input divider (ra8_cgc_regs.h, from the FSP CMSIS
/// header and bsp_clocks.c). Code is ratio - 1 for the three ratios the part
/// supports; code 3 is not one of them.
pub fn inputRatio(code: u2) ?u8 {
    return switch (code) {
        0 => 1,
        1 => 2,
        2 => 3,
        3 => null,
    };
}

/// PLLCCR2.PLODIVP/Q/R, an output divider. Code is ratio - 1 for ratios 1
/// through 6, then three discrete codes for /8, /9 and /16. Code 0 is listed
/// as "Setting prohibited" in HUM Ch 9.2.7, which is why it answers null
/// rather than /1: the hardware rejects the whole register write when any
/// field carries it.
pub fn outputRatio(code: u4) ?u8 {
    return switch (code) {
        0 => null,
        1 => 2,
        2 => 3,
        3 => 4,
        4 => 5,
        5 => 6,
        7 => 8,
        8 => 9,
        15 => 16,
        else => null,
    };
}

/// The multiplier PLLCCR packs across PLLMULNF[7:6] and PLLMUL[16:8]: one
/// eleven-bit field of quarter steps, written as (integer * 4 + quarters)
/// shifted up by 6. Kept as quarters rather than a float so nothing here
/// rounds; the report does the division when it prints.
pub const Multiplier = struct {
    quarters: u16,

    pub fn whole(self: Multiplier) u16 {
        return self.quarters / 4;
    }

    pub fn hundredths(self: Multiplier) u8 {
        return @intCast((self.quarters % 4) * 25);
    }
};

pub const pllccr = struct {
    pub const plidiv_mask: u32 = 0x0000_0003;
    pub const plsrcsel_bit: u32 = 0x0000_0010;
    pub const quarters_shift: u5 = 6;
    pub const quarters_mask: u32 = 0x0000_07FF;
};

pub const pllccr2 = struct {
    pub const field_mask: u16 = 0x000F;
    pub const plodivp_shift: u4 = 0;
    pub const plodivq_shift: u4 = 4;
    pub const plodivr_shift: u4 = 8;
};

/// PLLCCR.PLSRCSEL, bit 4: what feeds the PLL.
pub const Source = enum {
    main,
    hoco,

    pub fn name(self: Source) []const u8 {
        return switch (self) {
            .main => "main",
            .hoco => "HOCO",
        };
    }
};

pub fn sourceOf(word: u32) Source {
    return if (word & pllccr.plsrcsel_bit != 0) .hoco else .main;
}

pub fn multiplierOf(word: u32) Multiplier {
    return .{ .quarters = @intCast((word >> pllccr.quarters_shift) & pllccr.quarters_mask) };
}

pub fn inputCodeOf(word: u32) u2 {
    return @intCast(word & pllccr.plidiv_mask);
}

/// The three output divider codes, P then Q then R.
pub fn outputCodesOf(word: u16) [3]u4 {
    return .{
        @intCast((word >> pllccr2.plodivp_shift) & pllccr2.field_mask),
        @intCast((word >> pllccr2.plodivq_shift) & pllccr2.field_mask),
        @intCast((word >> pllccr2.plodivr_shift) & pllccr2.field_mask),
    };
}

/// Whether every output field carries a code the part defines. A single
/// prohibited field is what makes silicon drop the whole 16-bit write.
pub fn outputsAllowed(word: u16) bool {
    for (outputCodesOf(word)) |code| {
        if (outputRatio(code) == null) return false;
    }
    return true;
}

const div = @This();

test "PLIDIV is ratio minus one for the three the part supports" {
    try std.testing.expectEqual(@as(u8, 1), div.inputRatio(0).?);
    try std.testing.expectEqual(@as(u8, 2), div.inputRatio(1).?);
    try std.testing.expectEqual(@as(u8, 3), div.inputRatio(2).?);
    try std.testing.expect(div.inputRatio(3) == null);
}

test "PLODIV code 0 is prohibited rather than divide by one" {
    try std.testing.expect(div.outputRatio(0) == null);
    try std.testing.expectEqual(@as(u8, 2), div.outputRatio(1).?);
    try std.testing.expectEqual(@as(u8, 6), div.outputRatio(5).?);
    try std.testing.expectEqual(@as(u8, 8), div.outputRatio(7).?);
    try std.testing.expectEqual(@as(u8, 9), div.outputRatio(8).?);
    try std.testing.expectEqual(@as(u8, 16), div.outputRatio(15).?);
}

test "the codes between the discrete ratios are undefined" {
    for ([_]u4{ 6, 9, 10, 11, 12, 13, 14 }) |code| {
        try std.testing.expect(div.outputRatio(code) == null);
    }
}

test "the quickstart PLLCCR decodes to main in, divide by three, times 250" {
    const word: u32 = 0xFA02;
    try std.testing.expectEqual(div.Source.main, div.sourceOf(word));
    try std.testing.expectEqual(@as(u8, 3), div.inputRatio(div.inputCodeOf(word)).?);
    const mul = div.multiplierOf(word);
    try std.testing.expectEqual(@as(u16, 250), mul.whole());
    try std.testing.expectEqual(@as(u8, 0), mul.hundredths());
}

test "a quarter step shows up as hundredths rather than a rounded whole" {
    const mul = div.Multiplier{ .quarters = 250 * 4 + 3 };
    try std.testing.expectEqual(@as(u16, 250), mul.whole());
    try std.testing.expectEqual(@as(u8, 75), mul.hundredths());
}

test "PLSRCSEL bit 4 picks HOCO" {
    try std.testing.expectEqual(div.Source.hoco, div.sourceOf(0x10));
    try std.testing.expectEqualStrings("HOCO", div.Source.hoco.name());
    try std.testing.expectEqualStrings("main", div.Source.main.name());
}

test "the quickstart PLLCCR2 decodes to P/2 Q/6 R/5" {
    const codes = div.outputCodesOf(0x451);
    try std.testing.expectEqual(@as(u4, 1), codes[0]);
    try std.testing.expectEqual(@as(u4, 5), codes[1]);
    try std.testing.expectEqual(@as(u4, 4), codes[2]);
    try std.testing.expect(div.outputsAllowed(0x451));
}

test "one prohibited field is enough to disallow the whole word" {
    try std.testing.expect(!div.outputsAllowed(0x450));
    try std.testing.expect(!div.outputsAllowed(0x401));
    try std.testing.expect(!div.outputsAllowed(0x051));
    try std.testing.expect(!div.outputsAllowed(0x000));
}
