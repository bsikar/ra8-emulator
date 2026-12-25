//! One virtual time for the whole machine (RA8EMU-179, slice RA8EMU-511).
//!
//! Time is retired CPU0 cycles at the core's rate. It is kept as cycles and
//! a rate, and nanoseconds are worked out from those two on every read, so a
//! week-long soak adds no rounding at all at a fixed rate. A rate change
//! folds what has gone by into whole nanoseconds and starts counting again,
//! which loses under one nanosecond per change.
//!
//! Until the clock tree feeds the rate (RA8EMU-515), it is the part's CPU0
//! ceiling, 1 GHz (core/part/clock.zig). Normal runs charge one cycle per
//! instruction; the `--ms` boundary scales its fixed instruction cadence into
//! cycles at the selected rate.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const ns_per_s: u64 = 1_000_000_000;

/// CPU0's maximum clock on both modelled parts (RA8D2 Table 1.14, RA8P1
/// Table 1.15).
pub const default_hz: u64 = 1_000_000_000;

pub const TimeBase = struct {
    /// Whole nanoseconds that went by before the current rate took effect.
    base_ns: u64 = 0,
    /// Cycles counted at the current rate.
    cycles: u64 = 0,
    /// Every cycle this run retired, across rate changes.
    retired: u64 = 0,
    hz: u64 = default_hz,

    pub fn advance(self: *TimeBase, cycles: u64) void {
        self.cycles += cycles;
        self.retired += cycles;
    }

    /// Virtual nanoseconds since the run started.
    pub fn now(self: *const TimeBase) u64 {
        return self.base_ns + toNs(self.cycles, self.hz);
    }

    /// The time `cycles` from now, at the current rate.
    pub fn nowAfter(self: *const TimeBase, cycles: u64) u64 {
        return self.base_ns + toNs(self.cycles + cycles, self.hz);
    }

    /// Switch the rate from here on. A zero rate is ignored rather than
    /// stopping time.
    pub fn setRate(self: *TimeBase, hz: u64) void {
        if (hz == 0 or hz == self.hz) return;
        self.base_ns = self.now();
        self.cycles = 0;
        self.hz = hz;
    }

    /// Cycles at the current rate until `at_ns` has been reached; zero when
    /// it already has.
    pub fn cyclesUntil(self: *const TimeBase, at_ns: u64) u64 {
        const at = self.now();
        if (at_ns <= at) return 0;
        // The first cycle count whose time is at or past at_ns.
        const target = at_ns - self.base_ns;
        const whole = target / ns_per_s;
        const rest = target % ns_per_s;
        const needed = @as(u128, whole) * self.hz + divCeil(@as(u128, rest) * self.hz, ns_per_s);
        if (needed <= self.cycles) return 0;
        return @intCast(@min(needed - self.cycles, std.math.maxInt(u64)));
    }
};

/// cycles * 1e9 / hz, rounded down, without overflowing on a long run.
pub fn toNs(cycles: u64, hz: u64) u64 {
    if (hz == 0) return 0;
    const whole = cycles / hz;
    const rest = cycles % hz;
    const frac: u64 = @intCast(@as(u128, rest) * ns_per_s / hz);
    return whole *| ns_per_s +| frac;
}

fn divCeil(a: u128, b: u128) u128 {
    return (a + b - 1) / b;
}

const time = @This();

const test_TimeBase = time.TimeBase;

test "a run starts at zero and counts one ns per cycle at 1 GHz" {
    var base = test_TimeBase{};
    try std.testing.expectEqual(@as(u64, 0), base.now());
    base.advance(1500);
    try std.testing.expectEqual(@as(u64, 1500), base.now());
}

test "a slow clock adds no drift over a long run" {
    var base = test_TimeBase{ .hz = 120_000_000 };
    // A week at 120 MHz, in chunks that do not divide the rate evenly.
    const week_cycles: u64 = 120_000_000 * 60 * 60 * 24 * 7;
    var left = week_cycles;
    while (left > 0) {
        const step = @min(left, 999_999_937);
        base.advance(step);
        left -= step;
    }
    try std.testing.expectEqual(@as(u64, 60 * 60 * 24 * 7) * time.ns_per_s, base.now());
}

test "a rate change keeps the time already gone by" {
    var base = test_TimeBase{};
    base.advance(2000);
    base.setRate(250_000_000);
    base.advance(250);
    try std.testing.expectEqual(@as(u64, 3000), base.now());
    try std.testing.expectEqual(@as(u64, 2250), base.retired);
}

test "a zero rate is ignored" {
    var base = test_TimeBase{};
    base.setRate(0);
    base.advance(10);
    try std.testing.expectEqual(@as(u64, 10), base.now());
}

test "cyclesUntil lands on the first cycle at or past the target" {
    var base = test_TimeBase{ .hz = 3 };
    base.advance(1);
    const due = time.ns_per_s;
    const cycles = base.cyclesUntil(due);
    try std.testing.expectEqual(@as(u64, 2), cycles);
    base.advance(cycles - 1);
    try std.testing.expect(base.now() < due);
    base.advance(1);
    try std.testing.expect(base.now() >= due);
    try std.testing.expectEqual(@as(u64, 0), base.cyclesUntil(due));
}

test "the board's clock starts at zero with nothing scheduled" {
    const clock = chip_root.periph.clocks.Time{};
    try std.testing.expectEqual(@as(u64, 0), clock.base.now());
    try std.testing.expect(clock.queue.next() == null);
}

test "toNs and cyclesUntil handle zero and very high frequencies without overflow" {
    try std.testing.expectEqual(@as(u64, 0), time.toNs(12345, 0));
    const high_hz: u64 = 20_000_000_000;
    try std.testing.expectEqual(@as(u64, 999_999_999), time.toNs(high_hz - 1, high_hz));
    var tb = test_TimeBase{ .hz = high_hz };
    try std.testing.expectEqual(@as(u64, 19_999_999_980), tb.cyclesUntil(999_999_999));
}
