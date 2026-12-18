//! Pure byte budgets. The machine allocation is outside these shares.
const std = @import("std");

pub const bytes = struct {
    pub const mib: u64 = 1024 * 1024;
    pub const gib: u64 = 1024 * mib;
    pub const floor: u64 = 128 * mib;
    pub const window_floor: u64 = 16 * mib;
};

pub const Shares = struct {
    window: u64,
    frames: u64,
    checkpoints: u64,
    output: u64,
    workers: u32,

    pub fn total(self: Shares) u64 {
        return self.window + self.frames + self.checkpoints + self.output;
    }
};

pub fn defaultRam(physical: u64) u64 {
    return std.math.clamp(physical / 8, 256 * bytes.mib, bytes.gib);
}

pub fn ram(physical: u64, override: ?u64) error{BudgetTooSmall}!u64 {
    const result = override orelse defaultRam(physical);
    if (result < bytes.floor) return error.BudgetTooSmall;
    return result;
}

/// Start at the next tier up, then shrink checkpoints, frames and window.
/// The explicit override is a cap, including for values between tiers.
pub fn partition(cap: u64) error{BudgetTooSmall}!Shares {
    if (cap < bytes.floor) return error.BudgetTooSmall;
    var result: Shares = if (cap > 512 * bytes.mib)
        .{
            .window = 64 * bytes.mib,
            .frames = 256 * bytes.mib,
            .checkpoints = 640 * bytes.mib,
            .output = 64 * bytes.mib,
            .workers = if (cap >= bytes.gib) 4 else 1,
        }
    else if (cap > 256 * bytes.mib)
        .{
            .window = 32 * bytes.mib,
            .frames = 128 * bytes.mib,
            .checkpoints = 320 * bytes.mib,
            .output = 32 * bytes.mib,
            .workers = if (cap >= 512 * bytes.mib) 1 else 0,
        }
    else if (cap > bytes.floor)
        .{
            .window = 16 * bytes.mib,
            .frames = 48 * bytes.mib,
            .checkpoints = 160 * bytes.mib,
            .output = 32 * bytes.mib,
            .workers = 0,
        }
    else
        .{
            .window = 16 * bytes.mib,
            .frames = 0,
            .checkpoints = 80 * bytes.mib,
            .output = 32 * bytes.mib,
            .workers = 0,
        };
    var excess = result.total() -| cap;
    shrink(&result.checkpoints, 80 * bytes.mib, &excess);
    shrink(&result.frames, 0, &excess);
    shrink(&result.window, bytes.window_floor, &excess);
    return result;
}

fn shrink(share: *u64, floor: u64, excess: *u64) void {
    const cut = @min(share.* - floor, excess.*);
    share.* -= cut;
    excess.* -= cut;
}

pub const Disk = struct {
    ephemeral: u64,
    kept: u64,
    session: u64,
    frames: u64,
    checkpoints: u64,
    free_floor: u64,
};

/// Session minimums can overcommit the global cap. Both global and local
/// caps must be checked at commit; one cannot replace the other.
pub fn disk(volume: u64, live: u64) Disk {
    const ephemeral = @min(10 * bytes.gib, volume / 10);
    const share = @max(bytes.gib, ephemeral / @max(1, live));
    return .{
        .ephemeral = ephemeral,
        .kept = @min(20 * bytes.gib, volume / 10),
        .session = share,
        .frames = share / 5,
        .checkpoints = percent(share, 60),
        .free_floor = @max(2 * bytes.gib, volume / 20),
    };
}

/// disk() with the session's share capped by an explicit override: the
/// derived pieces scale from the capped share, the volume's own floors
/// stay. Below the minimum share the answer is BudgetTooSmall.
pub fn diskCapped(volume: u64, live: u64, cap: u64) error{BudgetTooSmall}!Disk {
    if (cap < bytes.floor) return error.BudgetTooSmall;
    var result = disk(volume, live);
    result.session = cap;
    result.frames = cap / 5;
    result.checkpoints = percent(cap, 60);
    return result;
}

pub const Relief = enum { orphans, frames, checkpoints, stop };
pub const relief_order = [_]Relief{ .orphans, .frames, .checkpoints, .stop };

fn percent(value: u64, part: u64) u64 {
    return @intCast(@as(u128, value) * part / 100);
}

const budget = @This();

test "host lifecycle RAM defaults clamp physical eighth and enforce override floor" {
    try std.testing.expectEqual(256 * bytes.mib, budget.defaultRam(512 * bytes.mib));
    try std.testing.expectEqual(512 * bytes.mib, budget.defaultRam(4 * bytes.gib));
    try std.testing.expectEqual(bytes.gib, budget.defaultRam(64 * bytes.gib));
    try std.testing.expectError(error.BudgetTooSmall, budget.ram(64 * bytes.gib, 127 * bytes.mib));
    try std.testing.expectEqual(128 * bytes.mib, try budget.ram(64 * bytes.gib, 128 * bytes.mib));
}

test "host lifecycle exact four RAM tiers and intermediate degradation stay bounded" {
    const tiers = [_][5]u64{
        .{ 1024, 64, 256, 640, 64 },
        .{ 512, 32, 128, 320, 32 },
        .{ 256, 16, 48, 160, 32 },
        .{ 128, 16, 0, 80, 32 },
    };
    for (tiers) |tier| {
        const shares = try budget.partition(tier[0] * bytes.mib);
        try std.testing.expectEqual(tier[1] * bytes.mib, shares.window);
        try std.testing.expectEqual(tier[2] * bytes.mib, shares.frames);
        try std.testing.expectEqual(tier[3] * bytes.mib, shares.checkpoints);
        try std.testing.expectEqual(tier[4] * bytes.mib, shares.output);
        try std.testing.expectEqual(tier[0] * bytes.mib, shares.total());
    }
    for (128..1025) |cap| {
        const shares = try budget.partition(cap * bytes.mib);
        try std.testing.expect(shares.total() <= cap * bytes.mib);
        try std.testing.expect(shares.window >= 16 * bytes.mib);
    }
    const degraded = try budget.partition(900 * bytes.mib);
    try std.testing.expectEqual(256 * bytes.mib, degraded.frames);
    try std.testing.expectEqual(516 * bytes.mib, degraded.checkpoints);
}

test "host lifecycle disk share override scales the derived pieces and enforces its floor" {
    const disk_val = try budget.diskCapped(200 * bytes.gib, 4, 2 * bytes.gib);
    try std.testing.expectEqual(2 * bytes.gib, disk_val.session);
    try std.testing.expectEqual(2 * bytes.gib / 5, disk_val.frames);
    try std.testing.expectEqual(2 * bytes.gib * 60 / 100, disk_val.checkpoints);
    try std.testing.expectEqual(10 * bytes.gib, disk_val.free_floor);
    try std.testing.expectEqual(10 * bytes.gib, disk_val.ephemeral);
    try std.testing.expectError(error.BudgetTooSmall, budget.diskCapped(200 * bytes.gib, 4, 127 * bytes.mib));
}
test "host lifecycle disk quotas warning free floor and overflow refusal" {
    const disk_val = budget.disk(200 * bytes.gib, 4);
    try std.testing.expectEqual(10 * bytes.gib, disk_val.ephemeral);
    try std.testing.expectEqual(20 * bytes.gib, disk_val.kept);
    try std.testing.expectEqual(5 * bytes.gib / 2, disk_val.session);
    try std.testing.expectEqual(disk_val.session / 5, disk_val.frames);
    try std.testing.expectEqual(10 * bytes.gib, disk_val.free_floor);
    try std.testing.expectEqual(bytes.gib, budget.disk(5 * bytes.gib, 10).session);
}
