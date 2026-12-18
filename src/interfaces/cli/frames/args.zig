//! CLI arguments for still and sequential panel captures.
const std = @import("std");

const cli = @import("../cli.zig");
const world_flags = @import("../world_flags.zig");

pub const Options = struct {
    frames_out: ?[]const u8 = null,
    eink_log: ?[]const u8 = null,
    frames_every: usize = 1,
    gif_out: ?[]const u8 = null,
    frame_on_settle: ?[]const u8 = null,
    video_out: ?[]const u8 = null,
    settle_window_ns: u64 = 50_000_000,
};

pub fn parse(options: *Options, argv: []const []const u8, index: *usize) !bool {
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--eink-log")) {
        options.eink_log = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--frames-out")) {
        options.frames_out = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--gif-out")) {
        options.gif_out = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--frame-on-settle")) {
        options.frame_on_settle = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--video-out")) {
        options.video_out = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--settle-window-ms")) {
        const millis = try std.fmt.parseInt(u64, try world_flags.next(argv, index), 10);
        if (millis == 0) return error.BadValue;
        options.settle_window_ns = std.math.mul(u64, millis, 1_000_000) catch return error.BadValue;
    } else if (std.mem.eql(u8, flag, "--frames-every")) {
        options.frames_every = try std.fmt.parseInt(usize, try world_flags.next(argv, index), 10);
        if (options.frames_every == 0) return error.BadValue;
    } else return false;
    return true;
}

test "frame sequence flags are optional and validate the scan interval" {
    const defaults = try cli.parse(&.{ "emu", "a.elf" });
    try std.testing.expect(defaults.frames.frames_out == null);
    try std.testing.expect(defaults.frames.gif_out == null);
    try std.testing.expect(defaults.frames.video_out == null);
    try std.testing.expectEqual(@as(usize, 1), defaults.frames.frames_every);

    const asked = try cli.parse(&.{
        "emu",
        "a.elf",
        "--frames-out",
        "frames",
        "--gif-out",
        "movie.gif",
        "--frames-every",
        "2",
    });
    try std.testing.expectEqualStrings("frames", asked.frames.frames_out.?);
    try std.testing.expectEqualStrings("movie.gif", asked.frames.gif_out.?);
    try std.testing.expectEqual(@as(usize, 2), asked.frames.frames_every);
    try std.testing.expectError(error.BadValue, cli.parse(&.{ "emu", "a.elf", "--frames-every", "0" }));
    try std.testing.expectError(error.MissingValue, cli.parse(&.{ "emu", "a.elf", "--frames-out" }));
    try std.testing.expectError(error.MissingValue, cli.parse(&.{ "emu", "a.elf", "--gif-out" }));
}

test "frame-on-settle captures to its own directory with a virtual stability window" {
    const parsed = try cli.parse(&.{ "emu", "image.elf", "--frame-on-settle", "settled", "--settle-window-ms", "75" });
    try std.testing.expectEqualStrings("settled", parsed.frames.frame_on_settle.?);
    try std.testing.expectEqual(@as(u64, 75_000_000), parsed.frames.settle_window_ns);
}

test "the retired --gui flag is rejected" {
    try std.testing.expectError(error.UnknownFlag, cli.parse(&.{ "emu", "a.elf", "--gui" }));
}

test "retired native window capture flags are rejected" {
    try std.testing.expectError(error.UnknownFlag, cli.parse(&.{ "emu", "a.elf", "--window-stills", "shots" }));
    try std.testing.expectError(error.UnknownFlag, cli.parse(&.{ "emu", "a.elf", "--window-stills-every", "30" }));
}

test "video output argument takes a path" {
    const parsed = try cli.parse(&.{ "emu", "image.elf", "--video-out", "capture.y4m" });
    try std.testing.expectEqualStrings("capture.y4m", parsed.frames.video_out.?);
}
