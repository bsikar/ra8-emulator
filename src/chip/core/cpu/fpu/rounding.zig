//! The rounding an operation applies, which is FPSCR's mode for most of
//! them but fixed by the encoding for VCVTA/N/P/M and VRINTA/N/P/M/Z.
//! Ties-away (the A forms) has no FPSCR encoding, so it is its own value.
const std = @import("std");

const fpscr_mod = @import("fpscr.zig");

const RMode = fpscr_mod.RMode;
const round = @import("round.zig");

pub const Rounding = enum {
    nearest,
    plus_inf,
    minus_inf,
    zero,
    ties_away,

    /// The rounding FPSCR's mode field selects.
    pub fn of(mode: RMode) Rounding {
        return switch (mode) {
            .nearest => .nearest,
            .plus_inf => .plus_inf,
            .minus_inf => .minus_inf,
            .zero => .zero,
        };
    }
};

/// Whether rounding a cut magnitude moves it up one: the pseudocode's
/// round_up on the signed value, restated for sign and magnitude.
pub fn roundsUp(cut: round.Cut, sign: u1, rounding: Rounding) bool {
    if (cut.err == .none) return false;
    return switch (rounding) {
        .nearest => cut.err == .above_half or (cut.err == .half and cut.int & 1 == 1),
        .ties_away => cut.err == .half or cut.err == .above_half,
        .plus_inf => sign == 0,
        .minus_inf => sign == 1,
        .zero => false,
    };
}

const test_rounding = @This();

test "each FPSCR mode maps to the rounding of the same name" {
    try std.testing.expectEqual(test_rounding.Rounding.nearest, test_rounding.Rounding.of(.nearest));
    try std.testing.expectEqual(test_rounding.Rounding.plus_inf, test_rounding.Rounding.of(.plus_inf));
    try std.testing.expectEqual(test_rounding.Rounding.minus_inf, test_rounding.Rounding.of(.minus_inf));
    try std.testing.expectEqual(test_rounding.Rounding.zero, test_rounding.Rounding.of(.zero));
}

test "an exact cut never rounds up" {
    try std.testing.expect(!test_rounding.roundsUp(.{ .int = 3, .err = .none }, 0, .plus_inf));
}

test "a tie rounds up only from an odd magnitude to nearest even" {
    try std.testing.expect(test_rounding.roundsUp(.{ .int = 3, .err = .half }, 0, .nearest));
    try std.testing.expect(!test_rounding.roundsUp(.{ .int = 2, .err = .half }, 1, .nearest));
}

test "ties away rounds every tie up in magnitude" {
    try std.testing.expect(test_rounding.roundsUp(.{ .int = 2, .err = .half }, 1, .ties_away));
    try std.testing.expect(!test_rounding.roundsUp(.{ .int = 2, .err = .below_half }, 0, .ties_away));
}

test "the directed modes move the magnitude only toward their infinity" {
    try std.testing.expect(test_rounding.roundsUp(.{ .int = 2, .err = .below_half }, 1, .minus_inf));
    try std.testing.expect(!test_rounding.roundsUp(.{ .int = 2, .err = .above_half }, 1, .plus_inf));
}
