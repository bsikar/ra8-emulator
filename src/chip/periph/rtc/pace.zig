//! How far the RTC moves at a chunk boundary.
//!
//! `boundary` is the geared clock the corpus was recorded on: one second
//! and one R64CNT step per boundary, whatever the virtual time. `virtual`
//! counts the virtual nanoseconds the time base reports, so the date and
//! time firmware reads match the run at any speed. A run fits its board
//! with the virtual clock (RA8EMU-185, board_fit.zig); a bare `Rtc.init()`
//! keeps the boundary gear so the RTC's own tests stay one second a tick.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const ns_per_second: u64 = 1_000_000_000;

/// R64CNT's rate: the 64 Hz sub-second count.
const r64_hz: u64 = 64;

pub const Mode = enum { boundary, virtual };

/// What one boundary owes the counters.
pub const Owed = struct {
    seconds: u64,
    r64: u64,
};

/// The running clock's virtual time and the gear it moves in.
pub const Pace = struct {
    mode: Mode = .boundary,
    /// Virtual nanoseconds counted while the clock ran. The sub-second
    /// part is the carry the next boundary builds on.
    run_ns: u64 = 0,

    /// What a boundary `elapsed_ns` after the last one owes. A geared
    /// clock ignores the time and owes `boundary_seconds`.
    pub fn step(self: *Pace, elapsed_ns: u64, boundary_seconds: u8) Owed {
        if (self.mode == .boundary) return .{ .seconds = boundary_seconds, .r64 = 1 };
        const before: u128 = self.run_ns;
        const after: u128 = before + elapsed_ns;
        self.run_ns = @truncate(after);
        return .{
            .seconds = @intCast(after / ns_per_second - before / ns_per_second),
            .r64 = @intCast((after * r64_hz) / ns_per_second - (before * r64_hz) / ns_per_second),
        };
    }
};

/// Whole R64CNT steps in `ns`.
fn r64Count(ns: u64) u64 {
    return @intCast(@as(u128, ns) * r64_hz / ns_per_second);
}

const rtc = chip_root.periph.rtc;

const pace = rtc.pace;

fn read8(unit: *rtc.Rtc, offset: u32) u8 {
    return @truncate(unit.read(rtc.win_base + offset, 1));
}

fn started(mode: pace.Mode) rtc.Rtc {
    var unit = rtc.Rtc.init();
    unit.pace.mode = mode;
    unit.write(rtc.win_base + rtc.off.rcr2, 1, 0x01);
    return unit;
}

test "a geared clock owes one second and one sub-second step whatever the time" {
    var gear = pace.Pace{};
    const owed = gear.step(123_456_789_000, 1);
    try std.testing.expectEqual(@as(u64, 1), owed.seconds);
    try std.testing.expectEqual(@as(u64, 1), owed.r64);
    try std.testing.expectEqual(@as(u64, 0), gear.run_ns);
}

test "a virtual clock carries the sub-second part to the next boundary" {
    var gear = pace.Pace{ .mode = .virtual };
    try std.testing.expectEqual(@as(u64, 0), gear.step(999_999_999, 1).seconds);
    try std.testing.expectEqual(@as(u64, 1), gear.step(1, 1).seconds);
    try std.testing.expectEqual(@as(u64, 2), gear.step(2_000_000_000, 1).seconds);
}

test "R64CNT steps at 64 Hz of virtual time" {
    var gear = pace.Pace{ .mode = .virtual };
    try std.testing.expectEqual(@as(u64, 0), gear.step(15_624_999, 1).r64);
    try std.testing.expectEqual(@as(u64, 1), gear.step(1, 1).r64);
    try std.testing.expectEqual(@as(u64, 64), pace.r64Count(pace.ns_per_second));
}

test "a virtual RTC publishes the seconds the run actually took" {
    var unit = started(.virtual);
    unit.tickFor(500_000_000);
    try std.testing.expectEqual(@as(u8, 0x00), read8(&unit, rtc.off.seccnt));
    try std.testing.expectEqual(@as(u8, 32), read8(&unit, rtc.off.r64cnt));
    unit.tickFor(2_500_000_000);
    try std.testing.expectEqual(@as(u8, 0x03), read8(&unit, rtc.off.seccnt));
    try std.testing.expectEqual(@as(u32, 3), unit.seconds);
}

test "a geared RTC still moves a second a boundary" {
    var unit = started(.boundary);
    unit.tickFor(1);
    unit.tickFor(1);
    try std.testing.expectEqual(@as(u8, 0x02), read8(&unit, rtc.off.seccnt));
}

test "a stopped virtual RTC banks no time" {
    var unit = rtc.Rtc.init();
    unit.pace.mode = .virtual;
    unit.tickFor(5_000_000_000);
    try std.testing.expectEqual(@as(u64, 0), unit.pace.run_ns);
    try std.testing.expectEqual(@as(u32, 0), unit.seconds);
}

test "virtual pace computes exact deltas across u64 nanosecond wraparound" {
    var gear = pace.Pace{
        .mode = .virtual,
        .run_ns = std.math.maxInt(u64) - 250_000_000,
    };
    const owed = gear.step(1_000_000_000, 1);
    try std.testing.expectEqual(@as(u64, 1), owed.seconds);
    try std.testing.expectEqual(@as(u64, 64), owed.r64);
}
