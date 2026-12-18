//! `--save-state PATH` and `--load-state PATH` on a `--cpu zig` run
//! (RA8EMU-696): the whole run written once its budget is spent, and read
//! back right after reset, before the first instruction. `--snapshot-at
//! TIME:PATH` writes the same file part way, at the first boundary at or past
//! virtual time TIME, and the run keeps going; `--restore PATH` starts from
//! one through `--load-state`'s path (RA8EMU-769). The parsed options are
//! the session's own type (src/session/state_options.zig).
const std = @import("std");

const state_options = @import("ra8_session").state_options;
const world_flags = @import("world_flags.zig");

pub const At = state_options.At;
pub const Options = state_options.Options;

pub fn parse(options: *Options, argv: []const []const u8, index: *usize) !bool {
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--save-state")) {
        options.save = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--load-state") or std.mem.eql(u8, flag, "--restore")) {
        options.load = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--snapshot-at")) {
        options.at = try parseAt(try world_flags.next(argv, index));
    } else return false;
    return true;
}

/// `TIME:PATH`, split at the first colon.
fn parseAt(word: []const u8) !At {
    const colon = std.mem.indexOfScalar(u8, word, ':') orelse return error.BadSnapshotAt;
    const path = word[colon + 1 ..];
    if (path.len == 0) return error.BadSnapshotAt;
    return .{ .ns = try parseTime(word[0..colon]), .path = path };
}

const units = [_]struct { suffix: []const u8, ns: u64 }{
    .{ .suffix = "ns", .ns = 1 },
    .{ .suffix = "us", .ns = 1_000 },
    .{ .suffix = "ms", .ns = 1_000_000 },
    .{ .suffix = "s", .ns = 1_000_000_000 },
};

/// `40us`, `500ms`, `2s`, `100ns`, or a bare number of seconds, in virtual
/// nanoseconds.
pub fn parseTime(word: []const u8) !u64 {
    var digits = word;
    var scale: u64 = 1_000_000_000;
    for (units) |unit| if (std.mem.endsWith(u8, word, unit.suffix)) {
        digits = word[0 .. word.len - unit.suffix.len];
        scale = unit.ns;
        break;
    };
    const value = std.fmt.parseInt(u64, digits, 10) catch return error.BadTime;
    return std.math.mul(u64, value, scale) catch error.BadTime;
}

test "both flags take a path and leave the index on it" {
    var options: Options = .{};
    const argv = [_][]const u8{ "--save-state", "a.state", "--load-state", "b.state" };
    var index: usize = 0;
    try std.testing.expect(try parse(&options, &argv, &index));
    try std.testing.expectEqual(@as(usize, 1), index);
    index = 2;
    try std.testing.expect(try parse(&options, &argv, &index));
    try std.testing.expectEqualStrings("a.state", options.save.?);
    try std.testing.expectEqualStrings("b.state", options.load.?);
    try std.testing.expect(options.wanted());
}

test "a flag with no path is said plainly" {
    var options: Options = .{};
    const argv = [_][]const u8{"--load-state"};
    var index: usize = 0;
    try std.testing.expectError(error.MissingValue, parse(&options, &argv, &index));
}

test "other flags are left for the next parser" {
    var options: Options = .{};
    const argv = [_][]const u8{"--frames-out"};
    var index: usize = 0;
    try std.testing.expect(!try parse(&options, &argv, &index));
    try std.testing.expect(!options.wanted());
}

test "snapshot-at takes TIME:PATH and restore takes the load path" {
    var options: Options = .{};
    const argv = [_][]const u8{ "--snapshot-at", "40us:out/a.state", "--restore", "b.state" };
    var index: usize = 0;
    try std.testing.expect(try parse(&options, &argv, &index));
    index = 2;
    try std.testing.expect(try parse(&options, &argv, &index));
    try std.testing.expectEqual(@as(u64, 40_000), options.at.?.ns);
    try std.testing.expectEqualStrings("out/a.state", options.at.?.path);
    try std.testing.expect(!options.at.?.written);
    try std.testing.expectEqualStrings("b.state", options.load.?);
    try std.testing.expect(options.wanted());
}

test "times take ns, us, ms, s or bare seconds; bad ones are said plainly" {
    try std.testing.expectEqual(@as(u64, 100), try parseTime("100ns"));
    try std.testing.expectEqual(@as(u64, 500_000_000), try parseTime("500ms"));
    try std.testing.expectEqual(@as(u64, 2_000_000_000), try parseTime("2s"));
    try std.testing.expectEqual(@as(u64, 3_000_000_000), try parseTime("3"));
    try std.testing.expectError(error.BadTime, parseTime("fast"));
    try std.testing.expectError(error.BadTime, parseTime("99999999999999999999s"));
    try std.testing.expectError(error.BadSnapshotAt, parseAt("500ms"));
    try std.testing.expectError(error.BadSnapshotAt, parseAt("500ms:"));
}
