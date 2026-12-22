//! The seek target language: one string any front end hands the transport,
//! parsed into a typed target the seek engine resolves.
//!
//! The transport's `Seek` command carries its target as text, so the GUI's
//! time bar, the CLI and the RPC adapter all speak one grammar. The parser
//! never allocates and never consults the history's live state: it decides
//! which form the text names and turns it into numbers. Everything that
//! needs the recorded history to answer (which checkpoint is nearest, what
//! span a percent is a fraction of, whether a named branch is the current
//! line) is the seek engine's job, not this file's.
//!
//! Forms:
//!   12.402s, +500ms, -2s, 500ns   absolute or relative virtual time
//!   25%, +10%, -5%                a fraction of the recorded span
//!   3:cpu1:4:polled               round:phase:offset:gap
//!   2:3:cpu0:1:retired            branch:round:phase:offset:gap
//!   frame 12, prev, next          checkpoint pictures
//!   iter 7                        the 7th round boundary
//!   bm main_loop                  a named bookmark
//!   arrival 2 0x08001abc          the 2nd arrival at a point
//!   iter prev, iter next          the round boundary before or after the cursor
//!   rtos prev, rtos next          the thread switch before or after the cursor
//!   isr prev, isr next            the exception entry or return before or after
//!   marker main_loop 3            the 3rd arrival at an armed marker
//!
//! A bare number is refused: every time names its unit, so no form is
//! ambiguous with another. A bookmark may contain colons or percent signs;
//! the keyword forms are recognized before the bare forms are tried.
//! Fraction digits a unit cannot represent are refused unless they are all
//! zero, so 1.0ns parses and 1.5ns does not; nothing is rounded.
const std = @import("std");

const position_mod = @import("position.zig");

pub const Error = error{BadValue};

pub const Position = position_mod.Position;
pub const Phase = position_mod.Phase;
pub const Gap = position_mod.Gap;

/// A virtual time. Absolute is nanoseconds since the line's root and is
/// never negative; relative is signed nanoseconds from the current position.
pub const Time = struct {
    relative: bool,
    ns: i64,
};

/// A fraction of the recorded span, in basis points (1% is 100). Absolute
/// stays within [0, 10000]; relative is signed and unbounded here.
const Percent = struct {
    relative: bool,
    basis_points: i64,
};

/// A checkpoint picture: an absolute index, or the one before or after the
/// cursor.
pub const Frame = union(enum) {
    index: u64,
    prev,
    next,
};

/// The Nth round boundary. One, not zero, is the first.
const Iteration = struct {
    n: u64,
};

/// A named bookmark. The name borrows the parsed text; the engine copies a
/// bookmark it keeps.
const Bookmark = struct {
    name: []const u8,
};

/// The nearest entry of one index before or after the cursor.
pub const Step = struct {
    kind: enum { iteration, rtos, isr },
    dir: enum { prev, next },
};

/// The Nth arrival at an armed marker, counting from one.
const Marker = struct {
    name: []const u8,
    nth: u64,
};

/// The Nth arrival at a point. The point's identity (which armed breakpoint
/// or watch the address means) is the transport's to say, not this file's.
pub const Point = struct {
    address: u32,
    /// Which arrival, counting from one.
    nth: u64,
};

/// An exact place on a line. `branch_named` is true when the text named a
/// branch; a named branch other than the session's current line resolves to
/// OtherLine until branch support lands.
const PositionTarget = struct {
    position: Position,
    branch_named: bool,
};

pub const Target = union(enum) {
    time: Time,
    percent: Percent,
    position: PositionTarget,
    frame: Frame,
    iteration: Iteration,
    bookmark: Bookmark,
    marker: Marker,
    step: Step,
    point: Point,
};

/// Parses one target string. Refuses anything it cannot name exactly.
pub fn parse(text: []const u8) Error!Target {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return Error.BadValue;
    if (std.mem.indexOfScalar(u8, trimmed, ' ')) |sp| {
        return keyword(trimmed[0..sp], std.mem.trim(u8, trimmed[sp + 1 ..], " \t"));
    }
    if (std.mem.eql(u8, trimmed, "prev")) return .{ .frame = .prev };
    if (std.mem.eql(u8, trimmed, "next")) return .{ .frame = .next };
    if (trimmed[0] == '@') return parseAtRound(trimmed[1..]);
    if (std.mem.indexOfScalar(u8, trimmed, ':') != null) return parsePosition(trimmed);
    if (trimmed[trimmed.len - 1] == '%') return parsePercent(trimmed);
    return parseTime(trimmed);
}

fn parseAtRound(rest: []const u8) Error!Target {
    if (rest.len == 0) return Error.BadValue;
    const digits = if (rest[0] == 'r' or rest[0] == 'R') rest[1..] else rest;
    const r = try unsigned(u64, digits);
    return .{ .position = .{
        .position = .{ .branch = 0, .r = r, .phase = .cpu0, .o = 0, .gap = .retired },
        .branch_named = false,
    } };
}

fn keyword(word: []const u8, rest: []const u8) Error!Target {
    if (std.mem.eql(u8, word, "frame")) {
        return .{ .frame = .{ .index = try unsigned(u64, rest) } };
    }
    if (std.mem.eql(u8, word, "rtos")) return stepOf(.rtos, rest);
    if (std.mem.eql(u8, word, "isr")) return stepOf(.isr, rest);
    if (std.mem.eql(u8, word, "iter") and (std.mem.eql(u8, rest, "prev") or std.mem.eql(u8, rest, "next"))) {
        return stepOf(.iteration, rest);
    }
    if (std.mem.eql(u8, word, "iter")) {
        const n = try unsigned(u64, rest);
        if (n == 0) return Error.BadValue;
        return .{ .iteration = .{ .n = n } };
    }
    if (std.mem.eql(u8, word, "bm")) {
        if (rest.len == 0) return Error.BadValue;
        return .{ .bookmark = .{ .name = rest } };
    }
    if (std.mem.eql(u8, word, "arrival")) return parseArrival(rest);
    if (std.mem.eql(u8, word, "marker")) return parseMarker(rest);
    return Error.BadValue;
}

fn parseArrival(rest: []const u8) Error!Target {
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return Error.BadValue;
    const nth = try unsigned(u64, rest[0..sp]);
    if (nth == 0) return Error.BadValue;
    const addr_text = std.mem.trim(u8, rest[sp + 1 ..], " \t");
    if (addr_text.len == 0 or std.mem.indexOfScalar(u8, addr_text, ' ') != null) return Error.BadValue;
    const address: u32 = if (isHex(addr_text))
        std.fmt.parseInt(u32, addr_text[2..], 16) catch return Error.BadValue
    else
        try unsigned(u32, addr_text);
    return .{ .point = .{ .address = address, .nth = nth } };
}

fn stepOf(kind: @FieldType(Step, "kind"), rest: []const u8) Error!Target {
    const dir = std.meta.stringToEnum(@FieldType(Step, "dir"), rest) orelse return Error.BadValue;
    return .{ .step = .{ .kind = kind, .dir = dir } };
}

fn parseMarker(rest: []const u8) Error!Target {
    const sp = std.mem.lastIndexOfScalar(u8, rest, ' ') orelse {
        if (rest.len == 0) return Error.BadValue;
        return .{ .marker = .{ .name = rest, .nth = 1 } };
    };
    const nth = try unsigned(u64, std.mem.trim(u8, rest[sp + 1 ..], " \t"));
    if (nth == 0) return Error.BadValue;
    const name = std.mem.trim(u8, rest[0..sp], " \t");
    if (name.len == 0) return Error.BadValue;
    return .{ .marker = .{ .name = name, .nth = nth } };
}

fn isHex(text: []const u8) bool {
    if (text.len < 3) return false;
    return text[0] == '0' and (text[1] == 'x' or text[1] == 'X');
}

fn parsePosition(text: []const u8) Error!Target {
    var fields: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |field| {
        if (count == fields.len) return Error.BadValue;
        fields[count] = field;
        count += 1;
    }
    var first: usize = 0;
    var branch: u32 = 0;
    var branch_named = false;
    if (count == fields.len) {
        branch = try unsigned(u32, fields[0]);
        branch_named = true;
        first = 1;
    } else if (count != 4) return Error.BadValue;
    return .{ .position = .{
        .position = .{
            .branch = branch,
            .r = try unsigned(u64, fields[first]),
            .phase = std.meta.stringToEnum(Phase, fields[first + 1]) orelse return Error.BadValue,
            .o = try unsigned(u32, fields[first + 2]),
            .gap = std.meta.stringToEnum(Gap, fields[first + 3]) orelse return Error.BadValue,
        },
        .branch_named = branch_named,
    } };
}

fn parsePercent(text: []const u8) Error!Target {
    const num = try parseNumber(text[0 .. text.len - 1]);
    const total = try value(num, 2);
    if (!num.relative and (total < 0 or total > 10_000)) return Error.BadValue;
    return .{ .percent = .{ .relative = num.relative, .basis_points = try narrow(total) } };
}

fn parseTime(text: []const u8) Error!Target {
    var digits_end: usize = 0;
    if (text.len > 0 and (text[0] == '+' or text[0] == '-')) digits_end = 1;
    while (digits_end < text.len and (std.ascii.isDigit(text[digits_end]) or text[digits_end] == '.')) {
        digits_end += 1;
    }
    const exp = unitExp(text[digits_end..]) orelse return Error.BadValue;
    const num = try parseNumber(text[0..digits_end]);
    return .{ .time = .{ .relative = num.relative, .ns = try narrow(try value(num, exp)) } };
}

/// The unit's log10 scale in nanoseconds: seconds are 1e9, milliseconds
/// 1e6, microseconds 1e3, nanoseconds 1.
fn unitExp(unit: []const u8) ?u6 {
    if (std.mem.eql(u8, unit, "s")) return 9;
    if (std.mem.eql(u8, unit, "ms")) return 6;
    if (std.mem.eql(u8, unit, "us")) return 3;
    if (std.mem.eql(u8, unit, "ns")) return 0;
    return null;
}

fn narrow(total: i128) Error!i64 {
    if (total > std.math.maxInt(i64) or total < std.math.minInt(i64)) return Error.BadValue;
    return @intCast(total);
}

const Number = struct {
    relative: bool,
    negative: bool,
    int: u64,
    frac: []const u8,
};

/// Splits a signed decimal with an optional fraction into its parts. The
/// unit suffix is already off; `text` is only digits, dots and the sign.
fn parseNumber(text: []const u8) Error!Number {
    var body = text;
    var num = Number{ .relative = false, .negative = false, .int = 0, .frac = "" };
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) {
        num.relative = true;
        num.negative = body[0] == '-';
        body = body[1..];
    }
    const dot = std.mem.indexOfScalar(u8, body, '.');
    const int_part = if (dot) |d| body[0..d] else body;
    if (dot) |d| num.frac = try parseFraction(body[d + 1 ..]);
    if (int_part.len == 0 and num.frac.len == 0) return Error.BadValue;
    if (int_part.len > 0) num.int = std.fmt.parseInt(u64, int_part, 10) catch return Error.BadValue;
    return num;
}

fn parseFraction(frac: []const u8) Error![]const u8 {
    if (frac.len == 0) return Error.BadValue;
    for (frac) |c| {
        if (!std.ascii.isDigit(c)) return Error.BadValue;
    }
    return frac;
}

/// The number's exact value in the unit `exp` names, as an i128 wide
/// enough to hold any i64 after the overflow check its caller applies.
/// Fraction digits past the unit's precision must all be zero.
fn value(num: Number, exp: u6) Error!i128 {
    var total: i128 = @as(i128, @intCast(num.int)) * @as(i128, @intCast(pow10(exp)));
    if (num.frac.len > 0) total += try fracValue(num.frac, exp);
    if (num.negative) total = -total;
    return total;
}

fn requireAllZeros(bytes: []const u8) Error!void {
    for (bytes) |c| {
        if (c != '0') return Error.BadValue;
    }
}

fn fracValue(frac: []const u8, exp: u6) Error!i128 {
    if (exp == 0) {
        try requireAllZeros(frac);
        return 0;
    }
    if (frac.len > exp) {
        try requireAllZeros(frac[exp..]);
        return @intCast(try unsigned(u64, frac[0..exp]));
    }
    const f: i128 = @intCast(try unsigned(u64, frac));
    const rest: u6 = exp - @as(u6, @intCast(frac.len));
    return f * @as(i128, @intCast(pow10(rest)));
}

fn pow10(n: u6) u128 {
    var out: u128 = 1;
    var left: u6 = n;
    while (left > 0) : (left -= 1) {
        out *= 10;
    }
    return out;
}

fn unsigned(comptime T: type, text: []const u8) Error!T {
    if (text.len == 0) return Error.BadValue;
    if (text[0] == '+' or text[0] == '-') return Error.BadValue;
    for (text) |c| if (!std.ascii.isDigit(c)) return Error.BadValue;
    return std.fmt.parseInt(T, text, 10) catch return Error.BadValue;
}

const test_self = @This();

const test_seek = test_self;

test "absolute and relative virtual times parse to nanoseconds" {
    try std.testing.expectEqual(@as(i64, 12_402_000_000), (try test_seek.parse("12.402s")).time.ns);
    try std.testing.expectEqual(@as(i64, 500_000_000), (try test_seek.parse("0.5s")).time.ns);
    try std.testing.expectEqual(@as(i64, 1500), (try test_seek.parse("1.5us")).time.ns);
    try std.testing.expectEqual(@as(i64, 500), (try test_seek.parse("500ns")).time.ns);
    try std.testing.expectEqual(@as(i64, 1), (try test_seek.parse("1.0ns")).time.ns);
    try std.testing.expect(!(try test_seek.parse("12.402s")).time.relative);
    try std.testing.expectEqual(@as(i64, 500_000_000), (try test_seek.parse("+500ms")).time.ns);
    try std.testing.expect((try test_seek.parse("+500ms")).time.relative);
    try std.testing.expectEqual(@as(i64, -2_000_000_000), (try test_seek.parse("-2s")).time.ns);
    try std.testing.expect((try test_seek.parse("-2s")).time.relative);
}

test "times the units cannot represent exactly are refused" {
    try std.testing.expectError(error.BadValue, test_seek.parse("1.5ns"));
    try std.testing.expectError(error.BadValue, test_seek.parse("12"));
    try std.testing.expectError(error.BadValue, test_seek.parse("12x"));
    try std.testing.expectError(error.BadValue, test_seek.parse("12."));
    try std.testing.expectError(error.BadValue, test_seek.parse(""));
    try std.testing.expectError(error.BadValue, test_seek.parse("18446744073709551616s"));
}

test "percents parse to basis points and stay inside the span" {
    try std.testing.expectEqual(@as(i64, 2500), (try test_seek.parse("25%")).percent.basis_points);
    try std.testing.expectEqual(@as(i64, 1250), (try test_seek.parse("12.5%")).percent.basis_points);
    try std.testing.expect(!(try test_seek.parse("25%")).percent.relative);
    try std.testing.expectEqual(@as(i64, 1000), (try test_seek.parse("+10%")).percent.basis_points);
    try std.testing.expectEqual(@as(i64, -500), (try test_seek.parse("-5%")).percent.basis_points);
    try std.testing.expect((try test_seek.parse("+10%")).percent.relative);
    try std.testing.expectEqual(@as(i64, 0), (try test_seek.parse("0%")).percent.basis_points);
}

test "percents beyond two fraction digits or the span are refused" {
    try std.testing.expectError(error.BadValue, test_seek.parse("12.501%"));
    try std.testing.expectError(error.BadValue, test_seek.parse("101%"));
    try std.testing.expectError(error.BadValue, test_seek.parse("100.0001%"));
    try std.testing.expect((try test_seek.parse("100.0000%")).percent.basis_points == 10_000);
}

test "positions parse their four fields and an optional branch" {
    const bare = try test_seek.parse("3:cpu1:4:polled");
    try std.testing.expectEqual(@as(u64, 3), bare.position.position.r);
    try std.testing.expectEqual(.cpu1, bare.position.position.phase);
    try std.testing.expectEqual(@as(u32, 4), bare.position.position.o);
    try std.testing.expectEqual(.polled, bare.position.position.gap);
    try std.testing.expect(!bare.position.branch_named);

    const named = try test_seek.parse("2:3:cpu0:1:retired");
    try std.testing.expectEqual(@as(u32, 2), named.position.position.branch);
    try std.testing.expectEqual(@as(u64, 3), named.position.position.r);
    try std.testing.expectEqual(.cpu0, named.position.position.phase);
    try std.testing.expectEqual(@as(u32, 1), named.position.position.o);
    try std.testing.expectEqual(.retired, named.position.position.gap);
    try std.testing.expect(named.position.branch_named);
}

test "positions with a wrong phase, gap or field count are refused" {
    try std.testing.expectError(error.BadValue, test_seek.parse("3:cpu2:4:polled"));
    try std.testing.expectError(error.BadValue, test_seek.parse("3:cpu1:4:later"));
    try std.testing.expectError(error.BadValue, test_seek.parse("3:cpu1:4"));
    try std.testing.expectError(error.BadValue, test_seek.parse("1:2:3:cpu1:4:polled"));
    try std.testing.expectError(error.BadValue, test_seek.parse("a:cpu1:4:polled"));
}

test "frames parse an index and the two steps" {
    try std.testing.expectEqual(@as(u64, 12), (try test_seek.parse("frame 12")).frame.index);
    try std.testing.expect((try test_seek.parse("prev")).frame == .prev);
    try std.testing.expect((try test_seek.parse("next")).frame == .next);
    try std.testing.expectError(error.BadValue, test_seek.parse("frame"));
    try std.testing.expectError(error.BadValue, test_seek.parse("frame x"));
    try std.testing.expectError(error.BadValue, test_seek.parse("prev x"));
    try std.testing.expectError(error.BadValue, test_seek.parse("next 1"));
}

test "iterations count from one and bookmarks take the rest of the line" {
    try std.testing.expectEqual(@as(u64, 7), (try test_seek.parse("iter 7")).iteration.n);
    try std.testing.expectError(error.BadValue, test_seek.parse("iter 0"));
    const name = try test_seek.parse("bm main_loop");
    try std.testing.expectEqualStrings("main_loop", name.bookmark.name);
    try std.testing.expectEqualStrings("run:1", (try test_seek.parse("bm run:1")).bookmark.name);
    try std.testing.expectError(error.BadValue, test_seek.parse("bm"));
}

test "arrivals parse an address and a count from one" {
    const hex = try test_seek.parse("arrival 2 0x08001abc");
    try std.testing.expectEqual(@as(u32, 0x08001abc), hex.point.address);
    try std.testing.expectEqual(@as(u64, 2), hex.point.nth);
    const dec = try test_seek.parse("arrival 1 4096");
    try std.testing.expectEqual(@as(u32, 4096), dec.point.address);
    try std.testing.expectError(error.BadValue, test_seek.parse("arrival 0 0x10"));
    try std.testing.expectError(error.BadValue, test_seek.parse("arrival 2"));
    try std.testing.expectError(error.BadValue, test_seek.parse("arrival 2 0x"));
    try std.testing.expectError(error.BadValue, test_seek.parse("arrival 2 0x10 0x20"));
}

test "keyword forms are recognized before the bare forms" {
    // A bookmark may carry colons and percent signs of its own.
    try std.testing.expectEqualStrings("25%", (try test_seek.parse("bm 25%")).bookmark.name);
    // Two colon fields is a malformed position, not a time.
    try std.testing.expectError(error.BadValue, test_seek.parse("12:30"));
    try std.testing.expectError(error.BadValue, test_seek.parse("unknown 5"));
}

test "a marker target names an armed marker and optionally its Nth arrival" {
    const first = try test_seek.parse("marker loop");
    try std.testing.expectEqualStrings("loop", first.marker.name);
    try std.testing.expectEqual(@as(u64, 1), first.marker.nth);
    const third = try test_seek.parse("marker loop 3");
    try std.testing.expectEqual(@as(u64, 3), third.marker.nth);
    try std.testing.expectError(error.BadValue, test_seek.parse("marker loop 0"));
    try std.testing.expectError(error.BadValue, test_seek.parse("marker a b"));
}
