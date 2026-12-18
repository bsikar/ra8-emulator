//! The SCKDIVCR / SCKDIVCR2 divider nibbles, and what each code divides by.
//!
//! (HUM Ch 9.2.6 "SCKDIVCR" and 9.2.7 "SCKDIVCR2".) Both registers are bags of
//! four-bit fields, one per clock domain, and each field holds a divider code
//! rather than a ratio. The shifts come from ra8_cgc_regs.h: the
//! ra8_sckdivcr_shift_t enum for the eight in SCKDIVCR, and
//! ra8_sckdivcr2_shift_t for the four in SCKDIVCR2.
//!
//! TWO RUNS OF CODES. ra8_clock_div_t runs div_1 = 0 through div_64 = 6, so a
//! code of N up to 6 divides by 2^N. The HUM's own field tables (RA8D2
//! R01UH1065EJ0130 Rev 1.30, 9.2.2 p 328 and 9.2.3 p 329) add a second run:
//! 8 = /3, 9 = /6, 10 = /12, 11 = /24. Every other code is "setting
//! prohibited", and `ratio` answers null for it so the report says the code
//! rather than inventing a divisor.
//!
//! This file is the decode alone. What the tree does with a programmed
//! divider, and the protection in front of the registers, is `sysclk.zig`.

const std = @import("std");

/// Nibble positions in SCKDIVCR (ra8_sckdivcr_shift_t).
pub const shift = struct {
    pub const pckd: u5 = 0;
    pub const pckc: u5 = 4;
    pub const pckb: u5 = 8;
    pub const pcka: u5 = 12;
    pub const bck: u5 = 16;
    pub const pcke: u5 = 20;
    pub const ick: u5 = 24;
    pub const fck: u5 = 28;
};

/// Nibble positions in SCKDIVCR2 (ra8_sckdivcr2_shift_t).
pub const shift2 = struct {
    pub const cpuclk0: u5 = 0;
    pub const cpuclk1: u5 = 4;
    pub const npuclk: u5 = 8;
    pub const mriclk: u5 = 12;
};

/// The highest power-of-two code (div_64).
pub const code_max: u4 = 6;

/// The first of the HUM's divide-by-three codes (8 = /3).
pub const code_thirds: u4 = 8;

/// What a divider code divides by, or null when the HUM marks the code
/// prohibited.
pub fn ratio(code: u4) ?u32 {
    if (code <= code_max) return @as(u32, 1) << code;
    if (code < code_thirds or code > code_thirds + 3) return null;
    return @as(u32, 3) << (code - code_thirds);
}

/// One clock domain: the name the report uses and the nibble it reads.
pub const Domain = struct { name: []const u8, at: u5 };

/// SCKDIVCR's eight domains, fastest-named first so the report reads the way
/// the HUM table does.
pub const domains = [_]Domain{
    .{ .name = "FCLK", .at = shift.fck },
    .{ .name = "ICLK", .at = shift.ick },
    .{ .name = "PCLKE", .at = shift.pcke },
    .{ .name = "BCLK", .at = shift.bck },
    .{ .name = "PCLKA", .at = shift.pcka },
    .{ .name = "PCLKB", .at = shift.pckb },
    .{ .name = "PCLKC", .at = shift.pckc },
    .{ .name = "PCLKD", .at = shift.pckd },
};

/// SCKDIVCR2's four domains.
pub const domains2 = [_]Domain{
    .{ .name = "CPUCLK0", .at = shift2.cpuclk0 },
    .{ .name = "CPUCLK1", .at = shift2.cpuclk1 },
    .{ .name = "NPUCLK", .at = shift2.npuclk },
    .{ .name = "MRICLK", .at = shift2.mriclk },
};

/// The code sitting in one nibble of a divider word.
pub fn codeAt(word: u32, at: u5) u4 {
    return @truncate(word >> at);
}

const div = @This();

test "a divider code is an exponent" {
    try std.testing.expectEqual(@as(?u32, 1), div.ratio(0));
    try std.testing.expectEqual(@as(?u32, 2), div.ratio(1));
    try std.testing.expectEqual(@as(?u32, 4), div.ratio(2));
    try std.testing.expectEqual(@as(?u32, 8), div.ratio(3));
    try std.testing.expectEqual(@as(?u32, 16), div.ratio(4));
    try std.testing.expectEqual(@as(?u32, 32), div.ratio(5));
    try std.testing.expectEqual(@as(?u32, 64), div.ratio(6));
}

test "codes 8 to 11 divide by three, six, twelve and twenty-four" {
    // HUM 9.2.2 p 328 and 9.2.3 p 329: 1000 /3, 1001 /6, 1010 /12, 1011 /24.
    try std.testing.expectEqual(@as(?u32, 3), div.ratio(8));
    try std.testing.expectEqual(@as(?u32, 6), div.ratio(9));
    try std.testing.expectEqual(@as(?u32, 12), div.ratio(10));
    try std.testing.expectEqual(@as(?u32, 24), div.ratio(11));
}

test "a prohibited code has no ratio" {
    try std.testing.expectEqual(@as(?u32, null), div.ratio(7));
    try std.testing.expectEqual(@as(?u32, null), div.ratio(12));
    try std.testing.expectEqual(@as(?u32, null), div.ratio(15));
}

test "the nibble shifts match ra8_sckdivcr_shift_t" {
    try std.testing.expectEqual(@as(u5, 0), div.shift.pckd);
    try std.testing.expectEqual(@as(u5, 4), div.shift.pckc);
    try std.testing.expectEqual(@as(u5, 8), div.shift.pckb);
    try std.testing.expectEqual(@as(u5, 12), div.shift.pcka);
    try std.testing.expectEqual(@as(u5, 16), div.shift.bck);
    try std.testing.expectEqual(@as(u5, 20), div.shift.pcke);
    try std.testing.expectEqual(@as(u5, 24), div.shift.ick);
    try std.testing.expectEqual(@as(u5, 28), div.shift.fck);
}

test "the word the bring-up driver writes decodes to its own dividers" {
    // internal_program_dividers (ra8_cgc.c:527) builds exactly this word:
    // FCLK /8, ICLK /4, PCLKE /4, BCLK /8, PCLKA /8, PCLKB /16, PCLKC /8,
    // PCLKD /4. It is also the value all 26 programming images write.
    const word: u32 = 0x3223_3432;
    try std.testing.expectEqual(@as(?u32, 8), div.ratio(div.codeAt(word, div.shift.fck)));
    try std.testing.expectEqual(@as(?u32, 4), div.ratio(div.codeAt(word, div.shift.ick)));
    try std.testing.expectEqual(@as(?u32, 4), div.ratio(div.codeAt(word, div.shift.pcke)));
    try std.testing.expectEqual(@as(?u32, 8), div.ratio(div.codeAt(word, div.shift.bck)));
    try std.testing.expectEqual(@as(?u32, 8), div.ratio(div.codeAt(word, div.shift.pcka)));
    try std.testing.expectEqual(@as(?u32, 16), div.ratio(div.codeAt(word, div.shift.pckb)));
    try std.testing.expectEqual(@as(?u32, 8), div.ratio(div.codeAt(word, div.shift.pckc)));
    try std.testing.expectEqual(@as(?u32, 4), div.ratio(div.codeAt(word, div.shift.pckd)));
}

test "the second divider word decodes the same way" {
    // internal_program_dividers again: CPUCLK0 /1, CPUCLK1 /4, NPUCLK /1,
    // MRICLK /4.
    const word: u32 = 0x2020;
    try std.testing.expectEqual(@as(?u32, 1), div.ratio(div.codeAt(word, div.shift2.cpuclk0)));
    try std.testing.expectEqual(@as(?u32, 4), div.ratio(div.codeAt(word, div.shift2.cpuclk1)));
    try std.testing.expectEqual(@as(?u32, 1), div.ratio(div.codeAt(word, div.shift2.npuclk)));
    try std.testing.expectEqual(@as(?u32, 4), div.ratio(div.codeAt(word, div.shift2.mriclk)));
}

test "every domain is listed once, in HUM table order" {
    try std.testing.expectEqual(@as(usize, 8), div.domains.len);
    try std.testing.expectEqual(@as(usize, 4), div.domains2.len);
    try std.testing.expectEqualStrings("FCLK", div.domains[0].name);
    try std.testing.expectEqualStrings("PCLKD", div.domains[div.domains.len - 1].name);
    try std.testing.expectEqualStrings("CPUCLK0", div.domains2[0].name);
}
