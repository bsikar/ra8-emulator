//! The RTC's calendar: the time the counters publish, and what an armed
//! alarm is matched against.
//!
//! The register window next door in rtc.zig is a byte shadow the firmware
//! reads in BCD. The running time is kept here in binary instead, because
//! everything the model has to decide (has a second elapsed, has the alarm
//! come round, has the day rolled) is arithmetic, and doing it on packed BCD
//! is how a calendar model grows a bug it cannot see.
//!
//! Months have their real lengths and February has 29 days in a leap year
//! (RA8EMU-182). The year is the 2000-based low BCD pair the counter
//! carries, so it spans 2000 to 2099, where every fourth year is a leap
//! year without exception: 2000 is one (divisible by 400) and 2100, the
//! first century year that is not, is past the counter's reach.

const std = @import("std");

/// Calendar moduli. The day and month ones are the model's own rule above.
pub const limit = struct {
    const seconds_per_minute: u8 = 60;
    const minutes_per_hour: u8 = 60;
    const hours_per_day: u8 = 24;
    const months_per_year: u8 = 12;
    /// The counter holds two BCD digits, so it wraps a century.
    const years_per_century: u8 = 100;
};

/// Days in each month of a common year, January first.
const month_days = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

/// Whether a 2000-based counter year is a leap year. Exact across the
/// counter's whole century; see the header.
fn leap(year: u8) bool {
    return year % 4 == 0;
}

/// The days in `month` (1 to 12) of `year`. A month the counter should
/// never hold answers 31, so a stray value still rolls rather than sticking.
pub fn daysIn(month: u8, year: u8) u8 {
    if (month == 0 or month > limit.months_per_year) return 31;
    if (month == 2 and leap(year)) return 29;
    return month_days[month - 1];
}

/// Packed BCD, the form every calendar and alarm register is read and
/// written in.
pub const bcd = struct {
    pub const base: u8 = 10;
    pub const shift: u3 = 4;
    pub const nibble: u8 = 0x0F;

    pub fn fromBinary(value: u8) u8 {
        const wrapped = value % limit.years_per_century;
        return ((wrapped / base) << shift) | (wrapped % base);
    }

    /// A nibble above 9 is not a digit. Firmware that writes one has written
    /// a value the counter cannot hold, so the tens nibble is taken as it
    /// stands rather than folded into a plausible-looking number.
    pub fn toBinary(value: u8) u8 {
        const tens = (value >> shift) & nibble;
        const units = value & nibble;
        return tens *% base +% units;
    }
};

/// One alarm register: an enable bit over a BCD value. A field whose enable
/// is clear takes no part in the match, which is how a single alarm can mean
/// "every minute at :30" or "once, at this date and time".
pub const alarm = struct {
    pub const enable: u8 = 0x80;
    pub const value: u8 = 0x7F;

    pub fn armed(register: u8) bool {
        return register & enable != 0;
    }

    /// True when this field does not object: either it is not armed, or the
    /// value under it is the time now.
    pub fn agrees(register: u8, now: u8) bool {
        if (!armed(register)) return true;
        return bcd.toBinary(register & value) == now;
    }
};

/// The running time, in binary. Reset leaves it at the first day of the
/// first month: dev zeroes the whole struct and reports a 00-00 date no
/// calendar has, and a driver that reads the counters before setting them
/// should get a date that at least exists.
pub const Calendar = struct {
    second: u8 = 0,
    minute: u8 = 0,
    hour: u8 = 0,
    day: u8 = 1,
    month: u8 = 1,
    /// 2000-based, the low BCD pair the year counter carries.
    year: u8 = 0,

    /// Move the clock on by one second, carrying through every field.
    pub fn advance(self: *Calendar) void {
        _ = self.advanceAndRolledDay();
    }

    /// Move the clock on by one second, returning true when midnight rolled
    /// the day forward (so the caller can advance RWKCNT).
    pub fn advanceAndRolledDay(self: *Calendar) bool {
        if (self.second +| 1 < limit.seconds_per_minute) {
            self.second += 1;
            return false;
        }
        self.second = 0;
        if (self.minute +| 1 < limit.minutes_per_hour) {
            self.minute += 1;
            return false;
        }
        self.minute = 0;
        if (self.hour +| 1 < limit.hours_per_day) {
            self.hour += 1;
            return false;
        }
        self.hour = 0;
        if (self.day < daysIn(self.month, self.year)) {
            self.day += 1;
            return true;
        }
        self.day = 1;
        if (self.month < limit.months_per_year) {
            self.month += 1;
            return true;
        }
        self.month = 1;
        self.year = @intCast((@as(u16, self.year) + 1) % limit.years_per_century);
        return true;
    }
};

const clock = @This();

test "bcd packs and unpacks a two-digit value" {
    try std.testing.expectEqual(@as(u8, 0x00), clock.bcd.fromBinary(0));
    try std.testing.expectEqual(@as(u8, 0x09), clock.bcd.fromBinary(9));
    try std.testing.expectEqual(@as(u8, 0x10), clock.bcd.fromBinary(10));
    try std.testing.expectEqual(@as(u8, 0x59), clock.bcd.fromBinary(59));
    try std.testing.expectEqual(@as(u8, 0), clock.bcd.toBinary(0x00));
    try std.testing.expectEqual(@as(u8, 23), clock.bcd.toBinary(0x23));
    try std.testing.expectEqual(@as(u8, 99), clock.bcd.toBinary(0x99));
}

test "a year past the century wraps, because the counter holds two digits" {
    try std.testing.expectEqual(@as(u8, 0x00), clock.bcd.fromBinary(100));
    try std.testing.expectEqual(@as(u8, 0x01), clock.bcd.fromBinary(101));
}

test "a second carries into the minute and the minute into the hour" {
    var now = clock.Calendar{ .second = 59, .minute = 59, .hour = 7 };
    try std.testing.expect(!now.advanceAndRolledDay());
    try std.testing.expectEqual(@as(u8, 0), now.second);
    try std.testing.expectEqual(@as(u8, 0), now.minute);
    try std.testing.expectEqual(@as(u8, 8), now.hour);
}

/// One second before midnight on the given date.
fn lastSecond(day: u8, month: u8, year: u8) clock.Calendar {
    return .{ .second = 59, .minute = 59, .hour = 23, .day = day, .month = month, .year = year };
}

test "midnight rolls the day inside a month" {
    var now = lastSecond(27, 3, 26);
    try std.testing.expect(now.advanceAndRolledDay());
    try std.testing.expectEqual(@as(u8, 0), now.hour);
    try std.testing.expectEqual(@as(u8, 28), now.day);
    try std.testing.expectEqual(@as(u8, 3), now.month);
}

test "each month rolls after its own last day" {
    const ends = [_][2]u8{ .{ 31, 1 }, .{ 30, 4 }, .{ 31, 7 }, .{ 31, 8 }, .{ 30, 9 }, .{ 30, 11 } };
    for (ends) |end| {
        var now = lastSecond(end[0], end[1], 26);
        try std.testing.expect(now.advanceAndRolledDay());
        try std.testing.expectEqual(@as(u8, 1), now.day);
        try std.testing.expectEqual(end[1] + 1, now.month);
    }
    var short = lastSecond(30, 4, 26);
    short.day = 29;
    short.advance();
    try std.testing.expectEqual(@as(u8, 30), short.day);
}

test "February has 28 days in a common year and 29 in a leap year" {
    var common = lastSecond(28, 2, 27);
    common.advance();
    try std.testing.expectEqual(@as(u8, 1), common.day);
    try std.testing.expectEqual(@as(u8, 3), common.month);

    var leap_eve = lastSecond(28, 2, 28);
    leap_eve.advance();
    try std.testing.expectEqual(@as(u8, 29), leap_eve.day);
    try std.testing.expectEqual(@as(u8, 2), leap_eve.month);
    leap_eve = lastSecond(29, 2, 28);
    leap_eve.advance();
    try std.testing.expectEqual(@as(u8, 1), leap_eve.day);
    try std.testing.expectEqual(@as(u8, 3), leap_eve.month);
}

test "2000 is a leap year and the counter's other leap years fall every fourth" {
    try std.testing.expect(clock.leap(0));
    try std.testing.expect(clock.leap(24));
    try std.testing.expect(!clock.leap(25));
    try std.testing.expect(!clock.leap(99));
    try std.testing.expectEqual(@as(u8, 29), clock.daysIn(2, 0));
    try std.testing.expectEqual(@as(u8, 28), clock.daysIn(2, 1));
    try std.testing.expectEqual(@as(u8, 31), clock.daysIn(0, 1));
}

test "the last second of the year carries into the next one" {
    var now = lastSecond(31, 12, 25);
    try std.testing.expect(now.advanceAndRolledDay());
    try std.testing.expectEqual(@as(u8, 1), now.day);
    try std.testing.expectEqual(@as(u8, 1), now.month);
    try std.testing.expectEqual(@as(u8, 26), now.year);
    now = lastSecond(31, 12, 99);
    now.advance();
    try std.testing.expectEqual(@as(u8, 0), now.year);
}

test "reset leaves a date that exists, not the zeroth of the zeroth" {
    const now = clock.Calendar{};
    try std.testing.expectEqual(@as(u8, 1), now.day);
    try std.testing.expectEqual(@as(u8, 1), now.month);
}

test "an unarmed alarm field agrees with anything, an armed one only with its value" {
    try std.testing.expect(clock.alarm.agrees(0x00, 17));
    try std.testing.expect(clock.alarm.agrees(0x30, 17));
    try std.testing.expect(clock.alarm.agrees(0x80 | 0x17, 17));
    try std.testing.expect(!clock.alarm.agrees(0x80 | 0x17, 18));
    try std.testing.expect(clock.alarm.armed(0x80));
    try std.testing.expect(!clock.alarm.armed(0x7F));
}

test "advance carries maxed u8 calendar fields without overflowing" {
    var maxed = clock.Calendar{
        .second = 255,
        .minute = 255,
        .hour = 255,
        .day = 255,
        .month = 255,
        .year = 255,
    };
    maxed.advance();
    try std.testing.expectEqual(@as(u8, 0), maxed.second);
    try std.testing.expectEqual(@as(u8, 0), maxed.minute);
    try std.testing.expectEqual(@as(u8, 0), maxed.hour);
    try std.testing.expectEqual(@as(u8, 1), maxed.day);
    try std.testing.expectEqual(@as(u8, 1), maxed.month);
    try std.testing.expectEqual(@as(u8, 56), maxed.year);
}
