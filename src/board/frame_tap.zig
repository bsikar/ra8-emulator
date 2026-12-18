//! The frame tap: a passive per-boundary capture hook (RA8EMU milestone M7).
//!
//! It runs once per boundary, after the board's tick. It is never a grid
//! edge and never arms the panel's frame clock: the clock is the run's
//! `panel_vsync` config, and a consumer captures through the tap only when
//! the config has armed no edges to ride. Captures are rate-capped in host
//! time, so a run at `max` speed does not composite at every boundary.
//!
//! What the tap does with a capture (change-trigger or not) is the
//! consumer's own business; the tap only decides when one may happen.
const std = @import("std");

pub const Tap = struct {
    io: std.Io,
    context: *anyopaque,
    captureFn: *const fn (context: *anyopaque, virtual_ns: u64) void,
    /// Host nanoseconds between captures.
    interval_ns: i96 = 16_666_667,
    last_ns: i96 = 0,

    /// One boundary has passed. Capture, unless the host rate cap says not yet.
    pub fn afterBoundary(self: *Tap, virtual_ns: u64) void {
        const now = std.Io.Timestamp.now(self.io, .real).toNanoseconds();
        if (self.last_ns != 0 and now - self.last_ns < self.interval_ns) return;
        self.captureFn(self.context, virtual_ns);
        self.last_ns = std.Io.Timestamp.now(self.io, .real).toNanoseconds();
    }
};

/// Multi-subscriber fan-out for passive frame taps.
pub const FanOut = struct {
    pub const max_subscribers = 4;
    subscribers: [max_subscribers]?*Tap = .{ null, null, null, null },

    pub fn add(self: *FanOut, tap: *Tap) bool {
        for (&self.subscribers) |*slot| {
            if (slot.* == tap) return true;
        }
        for (&self.subscribers) |*slot| {
            if (slot.* == null) {
                slot.* = tap;
                return true;
            }
        }
        return false;
    }

    pub fn remove(self: *FanOut, tap: *Tap) void {
        for (&self.subscribers) |*slot| {
            if (slot.* == tap) {
                slot.* = null;
                return;
            }
        }
    }

    pub fn contains(self: *const FanOut, tap: *const Tap) bool {
        for (self.subscribers) |slot| {
            if (slot == tap) return true;
        }
        return false;
    }

    pub fn first(self: *const FanOut) ?*Tap {
        for (self.subscribers) |slot| {
            if (slot) |t| return t;
        }
        return null;
    }

    pub fn count(self: *const FanOut) usize {
        var n: usize = 0;
        for (self.subscribers) |slot| {
            if (slot != null) n += 1;
        }
        return n;
    }

    pub fn isEmpty(self: *const FanOut) bool {
        return self.first() == null;
    }

    pub fn afterBoundary(self: *FanOut, virtual_ns: u64) void {
        for (self.subscribers) |maybe_tap| {
            if (maybe_tap) |tap| tap.afterBoundary(virtual_ns);
        }
    }
};

var test_captures: u32 = 0;
var test_captured_at: u64 = 0;

fn testOnCapture(_: *anyopaque, when_ns: u64) void {
    test_captures += 1;
    test_captured_at = when_ns;
}

test "the first boundary captures and the host cap holds the next ones back" {
    test_captures = 0;
    var tap: Tap = .{
        .io = std.testing.io,
        .context = undefined,
        .captureFn = testOnCapture,
        .interval_ns = 1_000_000,
    };
    tap.afterBoundary(1);
    try std.testing.expectEqual(@as(u32, 1), test_captures);
    // The second boundary lands microseconds later in host time.
    tap.afterBoundary(2);
    try std.testing.expectEqual(@as(u32, 1), test_captures);
    // A zero interval takes every boundary (the setting tests drive by).
    tap.interval_ns = 0;
    tap.afterBoundary(3);
    try std.testing.expectEqual(@as(u32, 2), test_captures);
}

test "the capture carries the boundary's virtual time" {
    test_captures = 0;
    var tap: Tap = .{
        .io = std.testing.io,
        .context = undefined,
        .captureFn = testOnCapture,
        .interval_ns = 0,
    };
    tap.afterBoundary(7_654_321);
    try std.testing.expectEqual(@as(u32, 1), test_captures);
    try std.testing.expectEqual(@as(u64, 7_654_321), test_captured_at);
}

var test_fan_captures_1: u32 = 0;
var test_fan_captures_2: u32 = 0;

fn testOnFanCapture1(_: *anyopaque, _: u64) void {
    test_fan_captures_1 += 1;
}

fn testOnFanCapture2(_: *anyopaque, _: u64) void {
    test_fan_captures_2 += 1;
}

test "fan-out dispatches boundary to multiple subscribers" {
    test_fan_captures_1 = 0;
    test_fan_captures_2 = 0;
    var fan: FanOut = .{};
    try std.testing.expect(fan.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), fan.count());

    var tap1: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture1, .interval_ns = 0 };
    var tap2: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture2, .interval_ns = 0 };

    try std.testing.expect(fan.add(&tap1));
    try std.testing.expect(fan.add(&tap2));
    try std.testing.expect(!fan.isEmpty());
    try std.testing.expectEqual(@as(usize, 2), fan.count());
    try std.testing.expect(fan.contains(&tap1));
    try std.testing.expect(fan.contains(&tap2));

    fan.afterBoundary(100);
    try std.testing.expectEqual(@as(u32, 1), test_fan_captures_1);
    try std.testing.expectEqual(@as(u32, 1), test_fan_captures_2);

    fan.remove(&tap1);
    try std.testing.expectEqual(@as(usize, 1), fan.count());
    try std.testing.expect(!fan.contains(&tap1));
    try std.testing.expect(fan.contains(&tap2));

    fan.afterBoundary(200);
    try std.testing.expectEqual(@as(u32, 1), test_fan_captures_1);
    try std.testing.expectEqual(@as(u32, 2), test_fan_captures_2);

    fan.remove(&tap2);
    try std.testing.expect(fan.isEmpty());
}

test "fan-out duplicate add and capacity limits" {
    var fan: FanOut = .{};
    var tap1: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture1, .interval_ns = 0 };
    var tap2: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture1, .interval_ns = 0 };
    var tap3: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture1, .interval_ns = 0 };
    var tap4: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture1, .interval_ns = 0 };
    var tap5: Tap = .{ .io = std.testing.io, .context = undefined, .captureFn = testOnFanCapture1, .interval_ns = 0 };

    try std.testing.expect(fan.add(&tap1));
    try std.testing.expect(fan.add(&tap1));
    try std.testing.expectEqual(@as(usize, 1), fan.count());

    try std.testing.expect(fan.add(&tap2));
    try std.testing.expect(fan.add(&tap3));
    try std.testing.expect(fan.add(&tap4));
    try std.testing.expectEqual(@as(usize, 4), fan.count());
    try std.testing.expect(!fan.add(&tap5));
}
