//! The speed factor a run asks for (RA8EMU-184, slice 1).
//!
//! A factor is kept in thousandths of real time, the unit the pacer works in
//! (src/session/run/pacer.zig): 1000 is 1x, 250 is 0.25x, 5000 is 5x. Text
//! takes any positive decimal with up to three places, or `max` for an
//! unpaced run, which is what a run without the flag already is.
const std = @import("std");

const ra8_chip = @import("ra8_chip");
const test_run = @import("run.zig");

pub const Error = error{ NotANumber, NotPositive, TooFine, TooFast };

/// The fastest factor that can be asked for: a million times real time. Past
/// that no host keeps up and the run is unpaced in all but name.
pub const max_milli: u64 = 1_000_000 * 1000;

/// Thousandths of real time, or null for `max`.
pub fn parse(text: []const u8) Error!?u64 {
    if (std.mem.eql(u8, text, "max")) return null;
    if (text.len > 0 and text[0] == '-') return error.NotPositive;
    const dot = std.mem.indexOfScalar(u8, text, '.');
    const whole_text = text[0 .. dot orelse text.len];
    const frac_text = if (dot) |at| text[at + 1 ..] else "";
    if (whole_text.len == 0 and frac_text.len == 0) return error.NotANumber;
    if (frac_text.len > 3) return error.TooFine;
    const whole = try digits(whole_text);
    var frac = try digits(frac_text);
    for (frac_text.len..3) |_| {
        frac *= 10;
    }
    if (whole > max_milli / 1000) return error.TooFast;
    const milli = whole * 1000 + frac;
    if (milli == 0) return error.NotPositive;
    if (milli > max_milli) return error.TooFast;
    return milli;
}

/// What a bad factor gets told, in words.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NotANumber => "not a number; give a factor like 0.25, 1 or 100, or max",
        error.NotPositive => "a speed must be above zero",
        error.TooFine => "at most three decimal places (0.001x is the finest step)",
        error.TooFast => "over the 1000000x limit; use max for an unpaced run",
    };
}

fn digits(text: []const u8) Error!u64 {
    var value: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return error.NotANumber;
        value = std.math.mul(u64, value, 10) catch return error.TooFast;
        value = std.math.add(u64, value, c - '0') catch return error.TooFast;
    }
    return value;
}

const clocks = ra8_chip.periph.clocks;
const time_policy = test_run;

const test_speed = time_policy.speed;
const Pacer = time_policy.pacer.Pacer;
const ms = std.time.ns_per_ms;

const Fake = struct {
    at: u64 = 0,

    fn clock(self: *Fake) time_policy.pacer.Clock {
        return .{ .ctx = self, .nowFn = now, .sleepFn = sleep };
    }

    fn now(ctx: *anyopaque) u64 {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return self.at;
    }

    fn sleep(ctx: *anyopaque, ns: u64) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.at += ns;
    }
};

test "factors read as thousandths of real time" {
    try std.testing.expectEqual(@as(?u64, 100), try test_speed.parse("0.1"));
    try std.testing.expectEqual(@as(?u64, 250), try test_speed.parse("0.25"));
    try std.testing.expectEqual(@as(?u64, 1000), try test_speed.parse("1"));
    try std.testing.expectEqual(@as(?u64, 5000), try test_speed.parse("5"));
    try std.testing.expectEqual(@as(?u64, 100_000), try test_speed.parse("100"));
    try std.testing.expectEqual(@as(?u64, 500), try test_speed.parse(".5"));
    try std.testing.expectEqual(@as(?u64, 2000), try test_speed.parse("2."));
    try std.testing.expectEqual(@as(?u64, 1), try test_speed.parse("0.001"));
}

test "max is an unpaced run" {
    try std.testing.expectEqual(@as(?u64, null), try test_speed.parse("max"));
}

test "zero, negative, text and over-fine factors are refused" {
    try std.testing.expectError(error.NotPositive, test_speed.parse("0"));
    try std.testing.expectError(error.NotPositive, test_speed.parse("0.000"));
    try std.testing.expectError(error.NotPositive, test_speed.parse("-1"));
    try std.testing.expectError(error.NotANumber, test_speed.parse("fast"));
    try std.testing.expectError(error.NotANumber, test_speed.parse(""));
    try std.testing.expectError(error.NotANumber, test_speed.parse("."));
    try std.testing.expectError(error.NotANumber, test_speed.parse("1x"));
    try std.testing.expectError(error.TooFine, test_speed.parse("0.0001"));
    try std.testing.expectError(error.TooFast, test_speed.parse("1000001"));
    try std.testing.expectError(error.TooFast, test_speed.parse("99999999999999999999999"));
}

test "every refusal has words for the user" {
    for ([_]test_speed.Error{ error.NotANumber, error.NotPositive, error.TooFine, error.TooFast }) |err| {
        try std.testing.expect(test_speed.describe(err).len > 0);
    }
}

test "a mid-run speed change keeps virtual time where it is" {
    var fake = Fake{};
    var pacer = Pacer.begin(fake.clock(), 0, 1000);
    pacer.pace(fake.clock(), 10 * ms);
    try std.testing.expectEqual(@as(u64, 10 * ms), fake.at);
    pacer.setSpeed(fake.clock(), 10 * ms, 5000);
    pacer.pace(fake.clock(), 20 * ms);
    try std.testing.expectEqual(@as(u64, 12 * ms), fake.at);
    pacer.setSpeed(fake.clock(), 20 * ms, 250);
    pacer.pace(fake.clock(), 21 * ms);
    try std.testing.expectEqual(@as(u64, 16 * ms), fake.at);
    try std.testing.expectEqual(@as(u64, 0), pacer.report(fake.clock(), 21 * ms).drift_ns);
    try std.testing.expectEqual(@as(u64, 250), pacer.speed_milli);
}

test "a zero factor leaves the pacer as it was" {
    var fake = Fake{};
    var pacer = Pacer.begin(fake.clock(), 0, 2000);
    pacer.setSpeed(fake.clock(), 0, 0);
    try std.testing.expectEqual(@as(u64, 2000), pacer.speed_milli);
}
