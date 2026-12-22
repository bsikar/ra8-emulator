//! `--camera-source webcam[:N]` on macOS (RA8EMU-502): the same consent
//! question as Linux and Windows, then the camera permission, then
//! AVFoundation device N at 640x480 2vuy into a Mailbox that the shared
//! Webcam reads as YUYV. macOS has no device paths, so `webcam:PATH`
//! is refused; a bare `webcam` is device 0. A read with no new frame since
//! the last one is a failed read, so the source holds the last picture.
const builtin = @import("builtin");
const std = @import("std");

const consent = @import("../webcam/consent.zig");
const delegate = @import("delegate.zig");
const frame = @import("frame.zig");
const negotiate = @import("../v4l2/negotiate.zig");
const objc = @import("objc.zig");
const permission = @import("permission.zig");
const session = @import("session.zig");
const source = @import("../webcam/input.zig");
const v4l2 = @import("../v4l2/abi.zig");

/// Everything the open needs from the Mac, gathered up front.
pub const Host = struct {
    rt: objc.Runtime,
    media: delegate.Media,
    syms: session.Symbols,
    permission: permission.Status,
};

/// The device index a webcam ARG names, or null for a path or junk.
pub fn index(arg: []const u8) ?u32 {
    if (arg.len == 0) return 0;
    return std.fmt.parseUnsigned(u8, arg, 10) catch null;
}

/// The layout the Mailbox hands Webcam.
pub fn agreed() negotiate.Agreed {
    const row = session.width * 2;
    return .{
        .width = session.width,
        .height = session.height,
        .pixelformat = frame.pixelformat(.uyvy),
        .bytesperline = row,
        .sizeimage = row * session.height,
        .streaming = true,
    };
}

const AvCapture = struct {
    allocator: std.mem.Allocator,
    box: frame.Mailbox,
    sink: delegate.Sink = undefined,
    running: session.Session = undefined,
    name: [24]u8 = undefined,
    name_len: usize = 0,

    fn capture(self: *AvCapture) source.Capture {
        return .{ .ctx = self, .readFn = read, .closeFn = close };
    }

    fn read(ctx: *anyopaque, out: []u8) bool {
        const self: *AvCapture = @ptrCast(@alignCast(ctx));
        return self.box.take(out);
    }

    fn close(ctx: *anyopaque) void {
        const self: *AvCapture = @ptrCast(@alignCast(ctx));
        self.running.close();
        self.box.deinit();
        if (self.name_len > 0) consent.logStopStderr(self.name[0..self.name_len]);
        self.allocator.destroy(self);
    }
};

/// Asks (unless allowed), checks the permission and opens device N.
pub fn openWith(
    allocator: std.mem.Allocator,
    host: Host,
    arg: []const u8,
    grant: consent.Grant,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
) !*source.Webcam {
    const n = try preflight(arg, grant, reader, writer);
    return openPrepared(allocator, host, n, writer);
}

fn formatName(name: *[24]u8, n: u32) error{BadDevice}![]const u8 {
    return std.fmt.bufPrint(name, "webcam {d}", .{n}) catch return error.BadDevice;
}

/// Validates the device and gets consent before opening host camera libraries.
pub fn preflight(arg: []const u8, grant: consent.Grant, reader: *std.Io.Reader, writer: *std.Io.Writer) !u32 {
    const n = index(arg) orelse return error.BadDevice;
    var name: [24]u8 = undefined;
    const named = try formatName(&name, n);
    if (consent.decide(grant, named, reader, writer) == .refused) return error.WebcamRefused;
    return n;
}

/// Opens a device after `preflight` has validated its index and consent.
pub fn openPrepared(allocator: std.mem.Allocator, host: Host, n: u32, writer: *std.Io.Writer) !*source.Webcam {
    var name: [24]u8 = undefined;
    const named = try formatName(&name, n);
    try permission.gate(host.permission, writer);
    const cap = try allocator.create(AvCapture);
    cap.* = .{ .allocator = allocator, .box = frame.Mailbox.init(
        allocator,
        .uyvy,
        session.width,
        session.height,
    ) catch |err| {
        allocator.destroy(cap);
        return err;
    } };
    cap.sink = .{ .media = host.media, .box = &cap.box };
    cap.running = session.open(host.rt, host.syms, n, &cap.sink) catch |err| {
        cap.box.deinit();
        allocator.destroy(cap);
        return err;
    };
    errdefer AvCapture.close(cap);
    const webcam = try source.Webcam.open(allocator, cap.capture(), agreed(), named);
    @memcpy(cap.name[0..named.len], named);
    cap.name_len = named.len;
    webcam.device_path = cap.name[0..cap.name_len];
    consent.logStart(writer, webcam.device_path) catch |err| {
        std.log.warn("camera: failed to log webcam capture start on {s}: {t}", .{ webcam.device_path, err });
    };
    return webcam;
}

pub const system_path = "/usr/lib/libSystem.B.dylib";

/// This Mac's runtime, media calls, constants and permission; null off
/// macOS or when anything is missing. The libraries stay loaded.
pub fn system() ?Host {
    if (builtin.os.tag != .macos) return null;
    var av = std.DynLib.open(permission.avfoundation_path) catch return null;
    var keep_libraries = false;
    defer if (!keep_libraries) av.close();
    var cv = std.DynLib.open(delegate.corevideo_path) catch return null;
    defer if (!keep_libraries) cv.close();
    var sys = std.DynLib.open(system_path) catch return null;
    defer if (!keep_libraries) sys.close();
    const video = av.lookup(*const objc.Id, "AVMediaTypeVideo") orelse return null;
    const preset = av.lookup(*const objc.Id, "AVCaptureSessionPreset640x480") orelse return null;
    const scaling_key = av.lookup(*const objc.Id, "AVVideoScalingModeKey") orelse return null;
    const aspect_fill = av.lookup(*const objc.Id, "AVVideoScalingModeResizeAspectFill") orelse return null;
    const key = cv.lookup(*const objc.Id, "kCVPixelBufferPixelFormatTypeKey") orelse return null;
    const width_key = cv.lookup(*const objc.Id, "kCVPixelBufferWidthKey") orelse return null;
    const height_key = cv.lookup(*const objc.Id, "kCVPixelBufferHeightKey") orelse return null;
    const host: Host = .{
        .rt = objc.host() orelse return null,
        .media = delegate.host() orelse return null,
        .syms = .{
            .video = video.*,
            .preset = preset.*,
            .format_key = key.*,
            .width_key = width_key.*,
            .height_key = height_key.*,
            .scaling_key = scaling_key.*,
            .aspect_fill = aspect_fill.*,
            .queue_create = sys.lookup(
                @FieldType(session.Symbols, "queue_create"),
                "dispatch_queue_create",
            ) orelse return null,
        },
        .permission = permission.host(),
    };
    keep_libraries = true;
    return host;
}

const av_webcam = @This();
const Id = objc.Id;
const av_permission = permission;
const input = source;

var objects: [4]u8 = undefined;
var queue: u8 = 0;
var sends: usize = 0;
var stops: usize = 0;
var releases: usize = 0;
var device_count: usize = 1;

fn reset() void {
    sends = 0;
    stops = 0;
    releases = 0;
    device_count = 1;
}

fn class(_: [*:0]const u8) callconv(.c) Id {
    return &objects[0];
}
fn selector(name: [*:0]const u8) callconv(.c) Id {
    return @ptrCast(@constCast(name));
}
fn msgSend(_: Id, sel: Id, _: usize, _: usize) callconv(.c) usize {
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(sel.?)));
    sends += 1;
    if (std.mem.eql(u8, name, "stopRunning")) stops += 1;
    if (std.mem.eql(u8, name, "release")) releases += 1;
    if (std.mem.eql(u8, name, "count")) return device_count;
    if (std.mem.startsWith(u8, name, "can")) return 1;
    return @intFromPtr(&objects[1]);
}
fn allocate(_: Id, _: [*:0]const u8, _: usize) callconv(.c) Id {
    return &objects[2];
}
fn addMethod(_: Id, _: Id, _: objc.Imp, _: [*:0]const u8) callconv(.c) u8 {
    return 1;
}
fn noop(_: Id) callconv(.c) void {}
fn queueCreate(_: [*:0]const u8, _: Id) callconv(.c) Id {
    return &queue;
}

fn test_host(answer: av_permission.Status) av_webcam.Host {
    return .{
        .rt = .{
            .class = class,
            .selector = selector,
            .msg_send = @ptrCast(&msgSend),
            .allocate_class = allocate,
            .add_method = addMethod,
            .register_class = noop,
            .dispose_class = noop,
        },
        .media = undefined,
        .syms = .{
            .video = &objects[3],
            .preset = &objects[3],
            .format_key = &objects[3],
            .width_key = &objects[3],
            .height_key = &objects[3],
            .scaling_key = &objects[3],
            .aspect_fill = &objects[3],
            .queue_create = queueCreate,
        },
        .permission = answer,
    };
}

fn openAnswering(
    answer: av_permission.Status,
    arg: []const u8,
    grant: consent.Grant,
    typed: []const u8,
    said: *std.Io.Writer.Allocating,
) !*input.Webcam {
    var in = std.Io.Reader.fixed(typed);
    return av_webcam.openWith(std.testing.allocator, test_host(answer), arg, grant, &in, &said.writer);
}

test "webcam args name a device index; paths are not macOS devices" {
    try std.testing.expectEqual(@as(?u32, 0), av_webcam.index(""));
    try std.testing.expectEqual(@as(?u32, 2), av_webcam.index("2"));
    try std.testing.expectEqual(@as(?u32, null), av_webcam.index("/dev/video0"));
    const agreed_val = av_webcam.agreed();
    try std.testing.expectEqual(v4l2.pix_yuyv, agreed_val.pixelformat);
    try std.testing.expectEqual(@as(u32, 640 * 2 * 480), agreed_val.sizeimage);
}
test "a refusal asks about webcam N and never touches AVFoundation" {
    reset();
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    try std.testing.expectError(error.WebcamRefused, openAnswering(.authorized, "1", .ask, "n\n", &said));
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "webcam 1") != null);
    try std.testing.expectEqual(@as(usize, 0), sends);
}

test "a denied permission says where to fix it and opens nothing" {
    reset();
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    try std.testing.expectError(error.PrivacyBlocked, openAnswering(.denied, "", .allowed, "", &said));
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "Privacy & Security") != null);
    try std.testing.expectEqual(@as(usize, 0), sends);
}

test "no camera returns cleanly and frees the partial capture" {
    reset();
    device_count = 0;
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    try std.testing.expectError(error.NoDevice, openAnswering(.authorized, "", .allowed, "", &said));
    try std.testing.expectEqual(@as(usize, 0), stops);
    try std.testing.expectEqual(@as(usize, 0), releases);
}

test "an allowed open runs the session and close stops and releases it" {
    reset();
    var said = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer said.deinit();
    const camera = try openAnswering(.authorized, "0", .allowed, "", &said);
    try std.testing.expect(sends > 0);
    camera.close();
    try std.testing.expectEqual(@as(usize, 1), stops);
    try std.testing.expectEqual(@as(usize, 5), releases);
}
