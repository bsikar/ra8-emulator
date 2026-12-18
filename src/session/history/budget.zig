//! The persistent history's disk-side enforcement, applied where the bytes
//! go out: a commit or a checkpoint may only land when the volume still
//! holds this history's share. The application computes the shares and
//! reads the free space (src/host/history/budget.zig, resources.zig);
//! this file answers whether the bytes may go out. Session stays
//! std-only, so the enforcement math lives here and never touches the
//! host.
const std = @import("std");

pub const Pressure = enum { normal, warning, history_full };

pub fn pressure(used: u64, cap: u64) Pressure {
    if (used >= cap) return .history_full;
    return if (@as(u128, used) * 100 >= @as(u128, cap) * 80) .warning else .normal;
}

/// Checked before each commit and checkpoint with fresh free-space
/// information the application read for the moment.
pub fn checkCommit(used: u64, additional: u64, cap: u64, free: u64, floor: u64) error{HistoryFull}!Pressure {
    if (additional > free or
        free - additional < floor or
        additional > cap or
        used >= cap - additional) return error.HistoryFull;
    return pressure(used + additional, cap);
}

const test_self = @This();

const test_budget = test_self;

test "pressure stays normal below 80 percent, warns at 80 and stops at the cap" {
    try std.testing.expectEqual(test_budget.Pressure.normal, test_budget.pressure(0, 100));
    try std.testing.expectEqual(test_budget.Pressure.normal, test_budget.pressure(79, 100));
    try std.testing.expectEqual(test_budget.Pressure.warning, test_budget.pressure(80, 100));
    try std.testing.expectEqual(test_budget.Pressure.history_full, test_budget.pressure(100, 100));
    try std.testing.expectEqual(test_budget.Pressure.history_full, test_budget.pressure(150, 100));
}

test "checkCommit refuses what the volume or the share cannot take" {
    // The volume does not hold the bytes.
    try std.testing.expectError(error.HistoryFull, test_budget.checkCommit(0, 10, 100, 5, 0));
    // The volume would fall below its floor after the bytes.
    try std.testing.expectError(error.HistoryFull, test_budget.checkCommit(0, 10, 1_000, 55, 50));
    // The bytes alone cross the share.
    try std.testing.expectError(error.HistoryFull, test_budget.checkCommit(0, 200, 100, 1_000, 0));
    // The share is already spent.
    try std.testing.expectError(error.HistoryFull, test_budget.checkCommit(95, 10, 100, 1_000, 0));
    // Even at the u64 ceiling a spent share refuses.
    try std.testing.expectError(
        error.HistoryFull,
        test_budget.checkCommit(std.math.maxInt(u64), 1, std.math.maxInt(u64), std.math.maxInt(u64), 0),
    );
    // What fits answers with the pressure it leaves behind.
    try std.testing.expectEqual(test_budget.Pressure.normal, try test_budget.checkCommit(0, 10, 100, 1_000, 0));
    try std.testing.expectEqual(test_budget.Pressure.warning, try test_budget.checkCommit(80, 5, 100, 1_000, 0));
}
