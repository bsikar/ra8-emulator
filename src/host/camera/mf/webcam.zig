//! `--camera-source webcam[:N]` on Windows (RA8EMU-501): the same consent
//! question and privacy check as Linux, then Media Foundation device N
//! through the source reader into the shared Webcam. Windows has no
//! device paths, so `webcam:PATH` is refused; a bare `webcam` is device 0.
const std = @import("std");

const consent = @import("../webcam/consent.zig");
const mf = @import("abi.zig");
const mf_capture = @import("capture.zig");
const mf_open = @import("open.zig");
const privacy = @import("../webcam/privacy.zig");
const source = @import("../webcam/input.zig");

pub const request_width: u32 = 640;
pub const request_height: u32 = 480;

/// The device index a webcam ARG names, or null for a path or junk.
pub fn index(arg: []const u8) ?u32 {
    if (arg.len == 0) return 0;
    return std.fmt.parseUnsigned(u8, arg, 10) catch null;
}

fn formatName(name: *[24]u8, n: u32) error{BadDevice}![]const u8 {
    return std.fmt.bufPrint(name, "webcam {d}", .{n}) catch return error.BadDevice;
}

/// Validates the device, consent, and Windows privacy setting before loading MF.
pub fn preflight(
    arg: []const u8,
    grant: consent.Grant,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
) !u32 {
    const n = index(arg) orelse return error.BadDevice;
    var name: [24]u8 = undefined;
    const named = try formatName(&name, n);
    if (consent.decide(grant, named, reader, writer) == .refused) return error.WebcamRefused;
    try privacy.gate(privacy.host(), writer);
    return n;
}

/// Opens device N after `preflight` has checked the index, consent, and privacy.
pub fn openPrepared(
    allocator: std.mem.Allocator,
    calls: mf_open.Calls,
    n: u32,
    writer: *std.Io.Writer,
) !*source.Webcam {
    var name: [24]u8 = undefined;
    const named = try formatName(&name, n);
    var opened = try mf_open.open(calls, n, request_width, request_height);
    const cap = mf_capture.MfCapture.create(allocator, opened) catch |err| {
        opened.close();
        return err;
    };
    errdefer cap.capture().closeFn(cap);
    const webcam = try source.Webcam.open(allocator, cap.capture(), cap.agreed(), named);
    cap.setName(named);
    webcam.device_path = cap.named();
    consent.logStart(writer, cap.named()) catch |err| {
        std.log.warn("camera: failed to log webcam capture start on {s}: {t}", .{ cap.named(), err });
    };
    return webcam;
}

/// Asks (unless allowed), checks the privacy setting and opens device N.
pub fn openWith(
    allocator: std.mem.Allocator,
    calls: mf_open.Calls,
    arg: []const u8,
    grant: consent.Grant,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
) !*source.Webcam {
    const n = try preflight(arg, grant, reader, writer);
    return openPrepared(allocator, calls, n, writer);
}

const mf_webcam = @This();
const input = source;

var starts: u32 = 0;
var running: i32 = 0;
var start_result: mf.HRESULT = -1;

fn startup() mf.HRESULT {
    starts += 1;
    if (mf.succeeded(start_result)) running += 1;
    return start_result;
}

fn stop() void {
    running -= 1;
}

fn none(_: *?*anyopaque) mf.HRESULT {
    return -1;
}

fn noDevices(_: *anyopaque, _: *?[*]?*anyopaque, _: *u32) mf.HRESULT {
    return -1;
}

fn noReader(_: *anyopaque, _: ?*anyopaque, _: *?*anyopaque) mf.HRESULT {
    return -1;
}

fn free(_: ?*anyopaque) void {}

const test_calls = mf_open.Calls{
    .startup = startup,
    .shutdown = stop,
    .create_attributes = none,
    .create_media_type = none,
    .enum_devices = noDevices,
    .create_reader = noReader,
    .free = free,
};

fn openAnswering(
    arg: []const u8,
    grant: consent.Grant,
    answer: []const u8,
    said: *std.Io.Writer.Allocating,
) !*input.Webcam {
    var in = std.Io.Reader.fixed(answer);
    return mf_webcam.openWith(std.testing.allocator, test_calls, arg, grant, &in, &said.writer);
}

test "webcam args name a device index; paths are not Windows devices" {
    try std.testing.expectEqual(@as(?u32, 0), mf_webcam.index(""));
    try std.testing.expectEqual(@as(?u32, 3), mf_webcam.index("3"));
    try std.testing.expectEqual(@as(?u32, null), mf_webcam.index("/dev/video0"));
    try std.testing.expectEqual(@as(?u32, null), mf_webcam.index("front"));
}

test "a refusal asks about webcam N and never starts Media Foundation" {
    starts = 0;
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    try std.testing.expectError(error.WebcamRefused, openAnswering("2", .ask, "n\n", &said));
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "open the host camera webcam 2?") != null);
    try std.testing.expectEqual(@as(u32, 0), starts);
    try std.testing.expectError(error.BadDevice, openAnswering("/dev/video0", .allowed, "", &said));
    try std.testing.expectEqual(@as(u32, 0), starts);
}

test "a failed start or a missing device leaves Media Foundation stopped" {
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    starts = 0;
    running = 0;
    start_result = -1;
    try std.testing.expectError(error.StartupFailed, openAnswering("", .allowed, "", &said));
    try std.testing.expectEqual(@as(u32, 1), starts);
    start_result = 0;
    try std.testing.expectError(error.NoDevice, openAnswering("0", .ask, "y\n", &said));
    try std.testing.expectEqual(@as(i32, 0), running);
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "capture started") == null);
}

test "preflight validates device index and consent before Media Foundation loads" {
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    var bad_in = std.Io.Reader.fixed("y\n");
    try std.testing.expectError(error.BadDevice, mf_webcam.preflight("front", .ask, &bad_in, &said.writer));
    var no_in = std.Io.Reader.fixed("n\n");
    try std.testing.expectError(error.WebcamRefused, mf_webcam.preflight("1", .ask, &no_in, &said.writer));
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "webcam 1") != null);
    var yes_in = std.Io.Reader.fixed("y\n");
    try std.testing.expectEqual(@as(u32, 2), try mf_webcam.preflight("2", .ask, &yes_in, &said.writer));
}
