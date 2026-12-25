//! The `--touch X,Y` and `--touch-seq X:Y,X:Y,...` spellings, read into
//! contacts on the panel. `--touch-seq` is the form the firmware tree's
//! hil.conf files pass through HIL_EMU_ARGS (touch_cal's five raw points).
//!
//! Its own file so cli.zig keeps room for flags: what a contact spec looks
//! like is a separate question from which flags exist.
const std = @import("std");

const gt911 = @import("ra8_components").gt911;

/// Whether `flag` is one of the touch flags this file reads.
pub fn claims(flag: []const u8) bool {
    return std.mem.eql(u8, flag, "--touch") or std.mem.eql(u8, flag, "--touch-seq");
}

/// One touch flag's value. For `--touch`, "@PATH" names a live host
/// source and anything else is a contact queued before the run. For
/// `--touch-seq`, every comma-separated "X:Y" is queued in order.
pub fn take(options: anytype, flag: []const u8, spec: []const u8) !void {
    if (std.mem.eql(u8, flag, "--touch-seq")) {
        var points = std.mem.splitScalar(u8, spec, ',');
        while (points.next()) |point| {
            try queue(options, try parseWith(point, ':'));
        }
        return;
    }
    if (spec.len > 1 and spec[0] == '@') {
        options.touch_in = spec[1..];
        return;
    }
    try queue(options, try parse(spec));
}

fn queue(options: anytype, contact: gt911.Contact) !void {
    if (options.touch_count >= options.touches.len) return error.TooManyTouches;
    options.touches[options.touch_count] = contact;
    options.touch_count += 1;
}

/// "X,Y" as a contact on the panel, in the panel's own coordinates.
pub fn parse(spec: []const u8) !gt911.Contact {
    return parseWith(spec, ',');
}

fn parseWith(spec: []const u8, separator: u8) !gt911.Contact {
    const split = std.mem.indexOfScalar(u8, spec, separator) orelse return error.BadTouch;
    return .{
        .x = try std.fmt.parseInt(u16, spec[0..split], 10),
        .y = try std.fmt.parseInt(u16, spec[split + 1 ..], 10),
    };
}

test "touch_spec claims and parse validate coordinates and reject malformed input" {
    try std.testing.expect(claims("--touch"));
    try std.testing.expect(claims("--touch-seq"));
    try std.testing.expect(!claims("--touch-out"));
    const c = try parse("1072,1448");
    try std.testing.expectEqual(@as(u16, 1072), c.x);
    try std.testing.expectEqual(@as(u16, 1448), c.y);
    const max_c = try parse("65535,0");
    try std.testing.expectEqual(@as(u16, 65535), max_c.x);
    try std.testing.expectError(error.BadTouch, parse("100"));
    try std.testing.expectError(error.Overflow, parse("65536,0"));
    try std.testing.expectError(error.Overflow, parse("-1,0"));
    try std.testing.expectError(error.InvalidCharacter, parse("abc,0"));
}

test "touch_spec take handles single contact, @file source, sequences, and capacity" {
    var opts: struct {
        touches: [3]gt911.Contact = undefined,
        touch_count: usize = 0,
        touch_in: ?[]const u8 = null,
    } = .{};
    try take(&opts, "--touch", "@events.txt");
    try std.testing.expectEqualStrings("events.txt", opts.touch_in.?);
    try std.testing.expectEqual(@as(usize, 0), opts.touch_count);
    try std.testing.expectError(error.BadTouch, take(&opts, "--touch", "@"));
    try take(&opts, "--touch-seq", "10:20,30:40");
    try take(&opts, "--touch", "50,60");
    try std.testing.expectEqual(@as(usize, 3), opts.touch_count);
    try std.testing.expectEqual(@as(u16, 30), opts.touches[1].x);
    try std.testing.expectEqual(@as(u16, 60), opts.touches[2].y);
    try std.testing.expectError(error.TooManyTouches, take(&opts, "--touch", "70,80"));
}
