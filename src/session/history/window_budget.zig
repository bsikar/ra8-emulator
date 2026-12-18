//! RAM budget scaling table and window sizing calculations (Section 2.9).
//!
//! The reverse window capacity scales with configured `ram_budget`:
//! - 1 GiB -> 64 MiB window
//! - 512 MiB -> 32 MiB window
//! - 256 MiB -> 16 MiB window
//! - 128 MiB -> 16 MiB window (floor)
//!
//! The `--ram-budget` command-line option has a hard floor of 128 MiB.
//! Default ram_budget is clamp(physical RAM / 8, 256 MiB, 1 GiB).
const std = @import("std");

pub const min_ram_budget: usize = 128 * 1024 * 1024;
pub const default_ram_budget_min: usize = 256 * 1024 * 1024;
pub const default_ram_budget_max: usize = 1024 * 1024 * 1024;

pub const min_window_bytes: usize = 16 * 1024 * 1024;
pub const default_window_bytes: usize = 64 * 1024 * 1024;

pub const BudgetTier = struct {
    ram_budget: usize,
    window_bytes: usize,
    hot_frames_bytes: usize,
    hot_checkpoints_bytes: usize,
    output_bytes: usize,
    workers_allowed: u8,
};

/// Computes the default ram_budget from host physical RAM.
pub fn defaultRamBudget(physical_ram: u64) usize {
    const eighth = physical_ram / 8;
    if (eighth < default_ram_budget_min) return default_ram_budget_min;
    if (eighth > default_ram_budget_max) return default_ram_budget_max;
    return @intCast(eighth);
}

/// Clamps a user-specified ram_budget to the hard floor of 128 MiB.
pub fn clampRamBudget(requested_budget: usize) usize {
    return @max(min_ram_budget, requested_budget);
}

/// Derives the reverse window capacity in bytes from the configured RAM budget.
pub fn windowCapacity(ram_budget: usize) usize {
    const budget = clampRamBudget(ram_budget);
    if (budget >= 1024 * 1024 * 1024) return 64 * 1024 * 1024;
    if (budget >= 512 * 1024 * 1024) return 32 * 1024 * 1024;
    return min_window_bytes;
}

/// Resolves the full budget tier breakdown for the given RAM budget.
pub fn tierFor(ram_budget: usize) BudgetTier {
    const budget = clampRamBudget(ram_budget);
    if (budget >= 1024 * 1024 * 1024) {
        return .{
            .ram_budget = budget,
            .window_bytes = 64 * 1024 * 1024,
            .hot_frames_bytes = 256 * 1024 * 1024,
            .hot_checkpoints_bytes = 640 * 1024 * 1024,
            .output_bytes = 64 * 1024 * 1024,
            .workers_allowed = 4,
        };
    } else if (budget >= 512 * 1024 * 1024) {
        return .{
            .ram_budget = budget,
            .window_bytes = 32 * 1024 * 1024,
            .hot_frames_bytes = 128 * 1024 * 1024,
            .hot_checkpoints_bytes = 320 * 1024 * 1024,
            .output_bytes = 32 * 1024 * 1024,
            .workers_allowed = 1,
        };
    } else if (budget >= 256 * 1024 * 1024) {
        return .{
            .ram_budget = budget,
            .window_bytes = 16 * 1024 * 1024,
            .hot_frames_bytes = 48 * 1024 * 1024,
            .hot_checkpoints_bytes = 160 * 1024 * 1024,
            .output_bytes = 32 * 1024 * 1024,
            .workers_allowed = 0,
        };
    } else {
        return .{
            .ram_budget = budget,
            .window_bytes = 16 * 1024 * 1024,
            .hot_frames_bytes = 0,
            .hot_checkpoints_bytes = 80 * 1024 * 1024,
            .output_bytes = 32 * 1024 * 1024,
            .workers_allowed = 0,
        };
    }
}

const test_self = @This();

const testing = std.testing;
const test_budget = test_self;

test "window budget: tier selection across standard budgets" {
    // 1 GiB budget -> 64 MiB window
    const tier_1g = test_budget.tierFor(1024 * 1024 * 1024);
    try testing.expectEqual(@as(usize, 64 * 1024 * 1024), tier_1g.window_bytes);
    try testing.expectEqual(@as(usize, 256 * 1024 * 1024), tier_1g.hot_frames_bytes);
    try testing.expectEqual(@as(usize, 640 * 1024 * 1024), tier_1g.hot_checkpoints_bytes);
    try testing.expectEqual(@as(usize, 64 * 1024 * 1024), tier_1g.output_bytes);
    try testing.expectEqual(@as(usize, 64 * 1024 * 1024), test_budget.windowCapacity(1024 * 1024 * 1024));

    // 512 MiB budget -> 32 MiB window
    const tier_512m = test_budget.tierFor(512 * 1024 * 1024);
    try testing.expectEqual(@as(usize, 32 * 1024 * 1024), tier_512m.window_bytes);
    try testing.expectEqual(@as(usize, 128 * 1024 * 1024), tier_512m.hot_frames_bytes);
    try testing.expectEqual(@as(usize, 320 * 1024 * 1024), tier_512m.hot_checkpoints_bytes);
    try testing.expectEqual(@as(usize, 32 * 1024 * 1024), tier_512m.output_bytes);
    try testing.expectEqual(@as(usize, 32 * 1024 * 1024), test_budget.windowCapacity(512 * 1024 * 1024));

    // 256 MiB budget -> 16 MiB window
    const tier_256m = test_budget.tierFor(256 * 1024 * 1024);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), tier_256m.window_bytes);
    try testing.expectEqual(@as(usize, 48 * 1024 * 1024), tier_256m.hot_frames_bytes);
    try testing.expectEqual(@as(usize, 160 * 1024 * 1024), tier_256m.hot_checkpoints_bytes);
    try testing.expectEqual(@as(usize, 32 * 1024 * 1024), tier_256m.output_bytes);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), test_budget.windowCapacity(256 * 1024 * 1024));

    // 128 MiB budget (floor) -> 16 MiB window
    const tier_128m = test_budget.tierFor(128 * 1024 * 1024);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), tier_128m.window_bytes);
    try testing.expectEqual(@as(usize, 0), tier_128m.hot_frames_bytes);
    try testing.expectEqual(@as(usize, 80 * 1024 * 1024), tier_128m.hot_checkpoints_bytes);
    try testing.expectEqual(@as(usize, 32 * 1024 * 1024), tier_128m.output_bytes);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), test_budget.windowCapacity(128 * 1024 * 1024));
}

test "window budget: hard floor clamps sub-128 MiB requests" {
    try testing.expectEqual(@as(usize, 128 * 1024 * 1024), test_budget.clampRamBudget(0));
    try testing.expectEqual(@as(usize, 128 * 1024 * 1024), test_budget.clampRamBudget(64 * 1024 * 1024));
    try testing.expectEqual(@as(usize, 128 * 1024 * 1024), test_budget.clampRamBudget(100 * 1024 * 1024));

    const tier_sub = test_budget.tierFor(50 * 1024 * 1024);
    try testing.expectEqual(@as(usize, 128 * 1024 * 1024), tier_sub.ram_budget);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), tier_sub.window_bytes);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), test_budget.windowCapacity(50 * 1024 * 1024));
}

test "window budget: default from physical RAM clamping" {
    // 16 GiB physical RAM -> clamp to 1 GiB
    try testing.expectEqual(@as(usize, 1024 * 1024 * 1024), test_budget.defaultRamBudget(16 * 1024 * 1024 * 1024));
    // 8 GiB physical RAM -> 1 GiB
    try testing.expectEqual(@as(usize, 1024 * 1024 * 1024), test_budget.defaultRamBudget(8 * 1024 * 1024 * 1024));
    // 4 GiB physical RAM -> 512 MiB
    try testing.expectEqual(@as(usize, 512 * 1024 * 1024), test_budget.defaultRamBudget(4 * 1024 * 1024 * 1024));
    // 2 GiB physical RAM -> 256 MiB
    try testing.expectEqual(@as(usize, 256 * 1024 * 1024), test_budget.defaultRamBudget(2 * 1024 * 1024 * 1024));
    // 1 GiB physical RAM -> 128 MiB, clamped up to 256 MiB default minimum
    try testing.expectEqual(@as(usize, 256 * 1024 * 1024), test_budget.defaultRamBudget(1024 * 1024 * 1024));
    // 512 MiB physical RAM -> 64 MiB, clamped up to 256 MiB default minimum
    try testing.expectEqual(@as(usize, 256 * 1024 * 1024), test_budget.defaultRamBudget(512 * 1024 * 1024));
}
