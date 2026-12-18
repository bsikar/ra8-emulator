//! The camera source `--camera-source` and set_camera_source name, opened
//! for the board's CEU (RA8EMU-525, RA8EMU-1011): the camera model's own
//! gradient, or a host input from ra8_host wrapped as the camera's frame
//! source, which reads the sensor's FORMAT CONTROL byte at each capture.
const std = @import("std");

const frame_source = @import("ra8_chip").periph.frame_source;
const hosted = @import("ra8_components").camera.hosted;
const ra8_chip = @import("ra8_chip");
const ra8_host = @import("ra8_host");
const source_open = @import("ra8_host").camera.source_open;
const source_spec = @import("ra8_host").camera.source_spec;

/// The source `spec` names, ready to hand to the CEU. A picture that cannot
/// be read or decoded says why and refuses the run.
pub fn open(
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: source_spec.Spec,
    format_control: *const u8,
) !frame_source.FrameSource {
    return hosted.wrap(allocator, try source_open.open(allocator, io, spec), format_control);
}

const gradient = ra8_chip.periph.ceu.camera.gradient;
const test_allocator = std.testing.allocator;

/// The sensor's FORMAT CONTROL byte as the camera example leaves it.
var test_format_control: u8 = 0x30;

test "the gradient spec and the default spec open the gradient source" {
    const spec = try source_spec.parse("gradient");
    try std.testing.expectEqual(
        gradient.source().vtable,
        (try open(test_allocator, std.testing.io, spec, &test_format_control)).vtable,
    );
    const default = try open(test_allocator, std.testing.io, .{}, &test_format_control);
    try std.testing.expectEqual(gradient.source().vtable, default.vtable);
    try std.testing.expectEqualStrings("synthetic gradient", default.label);
    try std.testing.expectEqualStrings("", default.detail);
}

test "an image or a clip that is not there refuses the run when it opens" {
    const image = try source_spec.parse("image:/nonexistent/ra8-camera.png");
    try std.testing.expectError(error.FileNotFound, open(test_allocator, std.testing.io, image, &test_format_control));
    const video = try source_spec.parse("video:/nonexistent/ra8.y4m");
    try std.testing.expectError(error.FileNotFound, open(test_allocator, std.testing.io, video, &test_format_control));
}

test "a picture is named a still image with its path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "frame.ppm", .data = "P6\n1 1\n255\n\xff\x00\x00" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "frame.ppm", test_allocator);
    defer test_allocator.free(path);
    const named = try open(test_allocator, std.testing.io, .{ .kind = .image, .arg = path }, &test_format_control);
    defer named.close();
    try std.testing.expectEqualStrings("still image", named.label);
    try std.testing.expectEqualStrings(path, named.detail);
}

test "a clip is named video with its argument" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "walk.y4m", .data = "YUV4MPEG2 W2 H2 F25:1 Ip C420jpeg\nFRAME\n\x10\x10\x10\x10\x80\x80" },
    );
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "walk.y4m", test_allocator);
    defer test_allocator.free(path);
    const arg = try std.mem.concat(test_allocator, u8, &.{ path, ",loop" });
    defer test_allocator.free(arg);
    const named = try open(test_allocator, std.testing.io, .{ .kind = .video, .arg = arg }, &test_format_control);
    defer named.close();
    try std.testing.expectEqualStrings("video", named.label);
    try std.testing.expectEqualStrings(arg, named.detail);
}
