//! The camera sources `--camera-source KIND[:ARG]` can name (RA8EMU-525).
//!
//! `gradient` takes no argument; `image:PATH` captures a still picture
//! (RA8EMU-529); `video:PATH[,loop]` plays a Y4M clip by emulated time
//! (RA8EMU-499); `pipe:<path|->,<w>x<h>,<format>` reads raw frames from a
//! named pipe or stdin (RA8EMU-584); `webcam[:N|PATH]` captures the Linux
//! host camera after the consent gate (RA8EMU-506). An unknown kind is refused when the command line is read, not
//! when the camera first captures, so a typo never runs on the gradient.
//! The application opens what a spec names with source_open.zig and hands
//! it to the camera (RA8EMU-1011).
const std = @import("std");

const raw = @import("../pipe/frame.zig");
const webcam = @import("../webcam/open.zig");

pub const Kind = enum {
    gradient,
    image,
    video,
    pipe,
    webcam,
};

/// One parsed `--camera-source`. The default is the gradient, which is
/// what the CEU captures when the flag is not given at all.
pub const Spec = struct {
    kind: Kind = .gradient,
    arg: []const u8 = "",
    /// `--allow-webcam`: open a webcam without asking on the terminal.
    allow_webcam: bool = false,
};

pub const ParseError = error{ UnknownCameraSource, BadValue };

/// `KIND` or `KIND:ARG`. A kind that takes no argument refuses one,
/// `image` and `video` refuse to go without their path, and `pipe` needs
/// its path, size and format.
pub fn parse(text: []const u8) ParseError!Spec {
    const colon = std.mem.indexOfScalar(u8, text, ':');
    const name = if (colon) |at| text[0..at] else text;
    const arg = if (colon) |at| text[at + 1 ..] else "";
    const kind = std.meta.stringToEnum(Kind, name) orelse return error.UnknownCameraSource;
    switch (kind) {
        .gradient => if (arg.len != 0) return error.BadValue,
        .image, .video => if (arg.len == 0) return error.BadValue,
        .pipe => _ = raw.parseArg(arg) catch return error.BadValue,
        .webcam => _ = webcam.device(arg) catch return error.BadValue,
    }
    return .{ .kind = kind, .arg = arg };
}

const source_spec = @This();

test "gradient parses with no argument" {
    const spec = try source_spec.parse("gradient");
    try std.testing.expectEqual(source_spec.Kind.gradient, spec.kind);
    try std.testing.expectEqualStrings("", spec.arg);
    const empty = try source_spec.parse("gradient:");
    try std.testing.expectEqual(source_spec.Kind.gradient, empty.kind);
}

test "the default spec is the gradient the CEU always captured" {
    const spec = source_spec.Spec{};
    try std.testing.expectEqual(source_spec.Kind.gradient, spec.kind);
}

test "an unknown kind and a stray gradient argument are refused" {
    try std.testing.expectError(error.UnknownCameraSource, source_spec.parse("camera:0"));
    try std.testing.expectError(error.UnknownCameraSource, source_spec.parse(""));
    try std.testing.expectError(error.BadValue, source_spec.parse("gradient:x"));
}

test "image takes a path and refuses to go without one" {
    const spec = try source_spec.parse("image:shots/frame.png");
    try std.testing.expectEqual(source_spec.Kind.image, spec.kind);
    try std.testing.expectEqualStrings("shots/frame.png", spec.arg);
    try std.testing.expectError(error.BadValue, source_spec.parse("image"));
    try std.testing.expectError(error.BadValue, source_spec.parse("image:"));
}

test "video takes a path, optionally with loop" {
    const spec = try source_spec.parse("video:clips/walk.y4m,loop");
    try std.testing.expectEqual(source_spec.Kind.video, spec.kind);
    try std.testing.expectEqualStrings("clips/walk.y4m,loop", spec.arg);
    try std.testing.expectError(error.BadValue, source_spec.parse("video"));
}

test "pipe needs its path, size and format" {
    const spec = try source_spec.parse("pipe:-,2x1,rgb24");
    try std.testing.expectEqual(source_spec.Kind.pipe, spec.kind);
    try std.testing.expectError(error.BadValue, source_spec.parse("pipe:-"));
    try std.testing.expectError(error.BadValue, source_spec.parse("pipe"));
}

test "webcam takes nothing, a device number or a path, and refuses anything else" {
    try std.testing.expectEqual(source_spec.Kind.webcam, (try source_spec.parse("webcam")).kind);
    try std.testing.expectEqualStrings("2", (try source_spec.parse("webcam:2")).arg);
    try std.testing.expectEqualStrings("/dev/v4l/by-id/cam", (try source_spec.parse("webcam:/dev/v4l/by-id/cam")).arg);
    try std.testing.expectError(error.BadValue, source_spec.parse("webcam:front"));
    try std.testing.expect(!(try source_spec.parse("webcam")).allow_webcam);
}
