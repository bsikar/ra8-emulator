//! Panel profiles: the display hardware a board profile names (RA8EMU-1151).
//! A profile carries zero or one panel by reference to a file stem here, so
//! the board's display hardware lives with the rest of its composition
//! instead of in the GUI's own constants.
const std = @import("std");

pub const Kind = enum { tft, eink };
pub const Format = enum { rgb565, grayscale4 };

pub const Panel = struct {
    name: []const u8,
    kind: Kind,
    width: u16,
    height: u16,
    format: Format,
    ppi: u16,
};

pub const Error = error{BadPanel};

const ek_ra8d2 = @embedFile("panels/ek_ra8d2.toml");
const sample_480x272 = @embedFile("panels/sample_480x272.toml");
const sample_800x480 = @embedFile("panels/sample_800x480.toml");
const sample_eink = @embedFile("panels/sample_eink.toml");

/// The shipped panels, by the file stem a profile's `panel=` names.
const files = [_]struct { stem: []const u8, text: []const u8 }{
    .{ .stem = "ek_ra8d2", .text = ek_ra8d2 },
    .{ .stem = "sample_480x272", .text = sample_480x272 },
    .{ .stem = "sample_800x480", .text = sample_800x480 },
    .{ .stem = "sample_eink", .text = sample_eink },
};

/// The panel a stem names, or null when no shipped panel matches it.
pub fn byName(stem: []const u8) ?Panel {
    for (files) |one| {
        if (std.mem.eql(u8, one.stem, stem)) return parse(one.text) catch null;
    }
    return null;
}

/// Read a panel file. Every key is required and unknown or duplicate keys
/// fail closed, matching the board profile's own rules.
const Field = enum(usize) { name, type, format, width, height, ppi };

pub fn parse(text: []const u8) Error!Panel {
    var panel: Panel = .{
        .name = undefined,
        .kind = undefined,
        .width = undefined,
        .height = undefined,
        .format = undefined,
        .ppi = undefined,
    };
    var name: ?[]const u8 = null;
    var seen: [6]bool = @splat(false);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = commentOff(raw);
        if (line.len == 0) continue;
        try parseLine(&panel, &name, &seen, line);
    }
    panel.name = name orelse return Error.BadPanel;
    for (seen) |ok| {
        if (!ok) return Error.BadPanel;
    }
    return panel;
}

fn parseLine(panel: *Panel, name: *?[]const u8, seen: *[6]bool, line: []const u8) Error!void {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return Error.BadPanel;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
    if (key.len == 0 or value.len == 0) return Error.BadPanel;
    const field = std.meta.stringToEnum(Field, key) orelse return Error.BadPanel;
    const slot = @backingInt(field);
    if (seen[slot]) return Error.BadPanel;
    seen[slot] = true;
    switch (field) {
        .name => name.* = try quoted(value),
        .type => panel.kind = std.meta.stringToEnum(Kind, try quotedOrBare(value)) orelse return Error.BadPanel,
        .format => panel.format = std.meta.stringToEnum(Format, try quotedOrBare(value)) orelse return Error.BadPanel,
        .width => panel.width = try positive(u16, value),
        .height => panel.height = try positive(u16, value),
        .ppi => panel.ppi = try positive(u16, value),
    }
}

fn quotedOrBare(value: []const u8) Error![]const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') return value[1 .. value.len - 1];
    return value;
}

fn quoted(value: []const u8) Error![]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return Error.BadPanel;
    const inner = value[1 .. value.len - 1];
    if (std.mem.trim(u8, inner, " \t").len == 0) return Error.BadPanel;
    return inner;
}

fn positive(comptime T: type, value: []const u8) Error!T {
    const parsed = std.fmt.parseInt(T, value, 10) catch return Error.BadPanel;
    if (parsed == 0) return Error.BadPanel;
    return parsed;
}

fn commentOff(raw: []const u8) []const u8 {
    const line = std.mem.trim(u8, raw, " \t\r");
    var in_quotes = false;
    var stop = line.len;
    for (line, 0..) |ch, idx| {
        if (ch == '"') in_quotes = !in_quotes;
        if (ch == '#' and !in_quotes) {
            stop = idx;
            break;
        }
    }
    return std.mem.trim(u8, line[0..stop], " \t");
}

test "the shipped panel files parse their shape" {
    const panel = try parse(ek_ra8d2);
    try std.testing.expectEqualStrings("ER-TFT070-6", panel.name);
    try std.testing.expectEqual(Kind.tft, panel.kind);
    try std.testing.expectEqual(@as(u16, 1024), panel.width);
    try std.testing.expectEqual(@as(u16, 600), panel.height);
    try std.testing.expectEqual(Format.rgb565, panel.format);
    try std.testing.expectEqual(@as(u16, 169), panel.ppi);

    const eink = try parse(sample_eink);
    try std.testing.expectEqualStrings("E-ink 1072x1448", eink.name);
    try std.testing.expectEqual(Kind.eink, eink.kind);
    try std.testing.expectEqual(@as(u16, 1072), eink.width);
    try std.testing.expectEqual(@as(u16, 1448), eink.height);
    try std.testing.expectEqual(Format.grayscale4, eink.format);
}

test "a panel stem resolves by name and unknown stems fail closed" {
    try std.testing.expect(byName("ek_ra8d2") != null);
    try std.testing.expectEqual(@as(u16, 800), byName("sample_800x480").?.width);
    try std.testing.expect(byName("nope") == null);
    try std.testing.expect(byName("") == null);
}

test "panel files reject missing, unknown and duplicate keys" {
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "X"
        \\type = "tft"
        \\width = 1
        \\height = 1
        \\format = "rgb565"
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "X"
        \\type = "tft"
        \\width = 1
        \\height = 1
        \\format = "rgb565"
        \\ppi = 1
        \\junk = 1
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "X"
        \\type = "tft"
        \\width = 1
        \\width = 1
        \\height = 1
        \\format = "rgb565"
        \\ppi = 1
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "X"
        \\type = "lcd"
        \\width = 1
        \\height = 1
        \\format = "rgb565"
        \\ppi = 1
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = X
        \\type = "tft"
        \\width = 1
        \\height = 1
        \\format = "rgb565"
        \\ppi = 1
    ));
}

test "panel files tolerate comments and blank lines" {
    const panel = try parse(
        "# a comment\n\nname = \"X\"  # trailing\n\n" ++
            "type = \"eink\"\nwidth = 1\nheight = 2\nformat = \"grayscale4\"\nppi = 3\n",
    );
    try std.testing.expectEqualStrings("X", panel.name);
    try std.testing.expectEqual(Kind.eink, panel.kind);
}

test "panel parser rejects zero dimensions, zero ppi, and empty names while keeping # inside quotes" {
    try std.testing.expectError(error.BadPanel, parse(
        \\name = ""
        \\type = "tft"
        \\width = 320
        \\height = 240
        \\format = "rgb565"
        \\ppi = 100
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "   "
        \\type = "tft"
        \\width = 320
        \\height = 240
        \\format = "rgb565"
        \\ppi = 100
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "ZeroW"
        \\type = "tft"
        \\width = 0
        \\height = 240
        \\format = "rgb565"
        \\ppi = 100
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "ZeroH"
        \\type = "tft"
        \\width = 320
        \\height = 0
        \\format = "rgb565"
        \\ppi = 100
    ));
    try std.testing.expectError(error.BadPanel, parse(
        \\name = "ZeroPpi"
        \\type = "tft"
        \\width = 320
        \\height = 240
        \\format = "rgb565"
        \\ppi = 0
    ));
    const hashed = try parse(
        \\name = "Panel #1" # trailing comment
        \\type = "tft"
        \\width = 320
        \\height = 240
        \\format = "rgb565"
        \\ppi = 150
    );
    try std.testing.expectEqualStrings("Panel #1", hashed.name);
}

test "all shipped panel profiles have unique stems and valid non-zero geometry" {
    try std.testing.expect(files.len > 0);
    for (files, 0..) |entry, i| {
        try std.testing.expect(entry.stem.len > 0);
        for (files[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, entry.stem, other.stem));
        }
        const parsed = try parse(entry.text);
        const looked = byName(entry.stem) orelse return error.BadPanel;
        try std.testing.expectEqualStrings(parsed.name, looked.name);
        try std.testing.expect(parsed.name.len > 0);
        try std.testing.expect(parsed.width > 0);
        try std.testing.expect(parsed.height > 0);
        try std.testing.expect(parsed.ppi > 0);
        _ = try std.math.mul(u32, parsed.width, parsed.height);
    }
}
