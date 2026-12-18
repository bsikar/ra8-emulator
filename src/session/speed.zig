//! A speed change asked through the session (RA8EMU-184, slice 3): the
//! factor as the debugger's run budget and as the pacer's thousandths.
//!
//! One range for both, the one `--speed` already takes (src/chip/periph/time/
//! speed.zig): 0.001x to 1000000x. A factor between thousandths rounds to
//! the nearest one; one that rounds to zero is refused, not paused, since
//! pause is Session.pause.
const std = @import("std");

const debug_session = @import("session.zig");
const speed = @import("run/run.zig").speed;

/// Where a running engine takes the new factor, in thousandths of real time,
/// or null to run unpaced as `--speed max` does (RA8EMU-714).
pub const Hook = struct {
    context: *anyopaque,
    setFn: *const fn (context: *anyopaque, milli: ?u64) anyerror!void,
};

pub const Error = error{InvalidSpeed};

pub const Change = struct {
    /// Instructions per run command at this factor.
    budget: u64,
    /// The factor in the pacer's unit: 1000 is 1x. Null is `max`: unpaced.
    milli: ?u64,

    /// A factor, or null for `max`, which keeps the default budget and drops
    /// the pacer, the way a run without `--speed` already goes.
    pub fn of(wanted: ?f64, default_budget: u64) Error!Change {
        const factor = wanted orelse return .{ .budget = default_budget, .milli = null };
        if (!(factor > 0)) return Error.InvalidSpeed;
        const milli = @round(factor * 1000);
        if (milli < 1 or milli > @as(f64, @floatFromInt(speed.max_milli))) return Error.InvalidSpeed;
        const scaled = @as(f64, @floatFromInt(default_budget)) * factor;
        return .{ .budget = @intFromFloat(@max(scaled, 1)), .milli = @intFromFloat(milli) };
    }
};

pub fn setSpeed(session: anytype, core: anytype, factor: ?f64) anyerror!void {
    const change = try Change.of(factor, debug_session.limits.default_budget);
    try setRunBudget(session, core, change.budget);
    if (session.speed) |hook| try hook.setFn(hook.context, change.milli);
    session.publish(.{ .core = core, .kind = .speed_changed });
}

pub fn setRunBudget(session: anytype, core: anytype, instructions: u64) anyerror!void {
    if (instructions == 0) return error.InvalidSpeed;
    try session.select(core);
    session.live.budget = instructions;
}

const test_self = @This();

const test_Change = test_self.Change;

test "a factor becomes a budget and thousandths" {
    const quarter = try test_Change.of(0.25, 1_000_000);
    try std.testing.expectEqual(@as(?u64, 250), quarter.milli);
    try std.testing.expectEqual(@as(u64, 250_000), quarter.budget);
    const five = try test_Change.of(5, 1_000_000);
    try std.testing.expectEqual(@as(?u64, 5000), five.milli);
    try std.testing.expectEqual(@as(u64, 5_000_000), five.budget);
    const finest = try test_Change.of(0.001, 100);
    try std.testing.expectEqual(@as(?u64, 1), finest.milli);
    try std.testing.expectEqual(@as(u64, 1), finest.budget);
    try std.testing.expectEqual(@as(?u64, 1235), (try test_Change.of(1.2346, 1)).milli);
}

test "zero, negative, too fine, too fast and not-a-number are refused" {
    const refused = [_]f64{ 0, -1, 0.0004, 1_000_001, std.math.nan(f64), std.math.inf(f64) };
    for (refused) |factor| {
        try std.testing.expectError(error.InvalidSpeed, test_Change.of(factor, 1_000_000));
    }
    _ = try test_Change.of(1_000_000, 1_000_000);
}

test "max keeps the default budget and asks for no pacer" {
    const max = try test_Change.of(null, 1_000_000);
    try std.testing.expectEqual(@as(u64, 1_000_000), max.budget);
    try std.testing.expectEqual(@as(?u64, null), max.milli);
}
