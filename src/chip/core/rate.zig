//! How long CPU1's turn is, given how fast it runs against CPU0.
//!
//! The interleave gives CPU1 a turn after each of CPU0's rounds. Both cores
//! are clocked from the same system clock source, each through its own
//! SCKDIVCR2 divider: CPUCK0 in bits 3:0 and CPUCK1 in bits 7:4 (RA8D2 HUM
//! R01UH1065EJ0130 Rev 1.30, 9.2.3 p 328 to 329). So in the time CPU0 runs a
//! round, CPU1 runs round * div0 / div1 cycles, with no frequency needed.
//! At reset both dividers are /1 and the turn is the whole round, which is
//! what the interleave has always done. The bring-up word 0x2020
//! (CPUCLK0 /1, CPUCLK1 /4) gives CPU1 a quarter of a round, which matches
//! the datasheet ceilings: 1 GHz against 250 MHz.
//!
//! A cycle is charged as an instruction here, the same simplification the
//! time base makes. A code the HUM prohibits leaves the turn at a full round
//! rather than guessing a ratio, and a turn is never shorter than one
//! instruction, so a slow CPU1 is slowed down and never starved.

const std = @import("std");

const div = @import("../periph/sysclk/div.zig");

pub const Ratio = struct { num: u32, den: u32 };

/// CPU1's turn, in instructions, for one CPU0 round of `round` instructions
/// under the divider word `sckdivcr2`.
pub fn turn(round: u32, sckdivcr2: u32) u32 {
    const div0 = div.ratio(div.codeAt(sckdivcr2, div.shift2.cpuclk0)) orelse return round;
    const div1 = div.ratio(div.codeAt(sckdivcr2, div.shift2.cpuclk1)) orelse return round;
    return ratioTurn(round, .{ .num = div0, .den = div1 });
}

/// CPU1's turn for one CPU0 round of `round` instructions scaled by `ratio`.
pub fn ratioTurn(round: u32, ratio: Ratio) u32 {
    if (ratio.num == 0 or ratio.den == 0) return round;
    const share = @as(u64, round) * ratio.num / ratio.den;
    return @intCast(@max(@min(share, @as(u64, std.math.maxInt(u32))), 1));
}

const rate = @This();

test "at reset both cores run the same clock and CPU1 gets the whole round" {
    try std.testing.expectEqual(@as(u32, 500_000), rate.turn(500_000, 0));
}

test "the bring-up dividers give CPU1 a quarter of each round" {
    // internal_program_dividers: CPUCLK0 /1, CPUCLK1 /4, MRICLK /4.
    try std.testing.expectEqual(@as(u32, 125_000), rate.turn(500_000, 0x2020));
}

test "the divide-by-three codes scale the turn too" {
    // CPUCLK0 /3 (code 8), CPUCLK1 /6 (code 9): CPU1 at half CPU0.
    try std.testing.expectEqual(@as(u32, 250_000), rate.turn(500_000, 0x98));
}

test "a prohibited divider code leaves the turn at a full round" {
    try std.testing.expectEqual(@as(u32, 500_000), rate.turn(500_000, 0x70));
    try std.testing.expectEqual(@as(u32, 500_000), rate.turn(500_000, 0x07));
}

test "a slow CPU1 is never starved of its turn" {
    // CPUCLK1 /64 against a one-instruction round still runs one.
    try std.testing.expectEqual(@as(u32, 1), rate.turn(1, 0x60));
}

test "a CPU1 faster than CPU0 gets more than a round" {
    try std.testing.expectEqual(@as(u32, 8), rate.turn(4, 0x01));
}

test "fixed core clock ratio scales HX6538 150 MHz CM55S against 400 MHz CM55M" {
    try std.testing.expectEqual(@as(u32, 384), rate.ratioTurn(1024, .{ .num = 150_000_000, .den = 400_000_000 }));
    try std.testing.expectEqual(@as(u32, 1), rate.ratioTurn(1, .{ .num = 150_000_000, .den = 400_000_000 }));
}
