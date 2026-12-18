//! Agrees a capture format with a V4L2 device (RA8EMU-506).
//!
//! The device is reached through a small ioctl seam so the negotiation runs
//! against a mock in host tests and against a real /dev/videoN at run time.
//! A node must capture video and offer streaming or read I/O. The webcam is
//! asked for YUYV at the size the sensor is programmed for, then RGB565;
//! the driver may adjust the size, and the format it settles on is what
//! the source converts from.
const builtin = @import("builtin");
const std = @import("std");

const abi = @import("abi.zig");

/// One ioctl on an open device: 0 on success, otherwise the errno.
pub const Device = struct {
    ctx: *anyopaque,
    ioctlFn: *const fn (ctx: *anyopaque, request: u32, arg: *anyopaque) u16,

    pub fn ioctl(self: Device, request: u32, arg: *anyopaque) u16 {
        return self.ioctlFn(self.ctx, request, arg);
    }
};

pub const Error = error{ QueryFailed, NotCapture, NoIo, NoUsableFormat };

/// Pixel formats the source can convert, most preferred first.
pub const preferred = [_]u32{ abi.pix_yuyv, abi.pix_rgb565 };

/// What the device agreed to deliver.
pub const Agreed = struct {
    width: u32,
    height: u32,
    pixelformat: u32,
    bytesperline: u32,
    sizeimage: u32,
    streaming: bool,
    /// The node takes read() I/O, which the first webcam source uses.
    read_io: bool = false,
};

/// Checks the node can capture, then sets the first preferred format the
/// driver accepts, asking for `width` x `height`.
pub fn negotiate(dev: Device, width: u32, height: u32) Error!Agreed {
    var cap: abi.Capability = .{};
    if (dev.ioctl(abi.vidioc_querycap, &cap) != 0) return error.QueryFailed;
    const node = cap.node();
    if (node & abi.cap_video_capture == 0) return error.NotCapture;
    const streaming = node & abi.cap_streaming != 0;
    if (!streaming and node & abi.cap_readwrite == 0) return error.NoIo;
    for (preferred) |pixelformat| {
        var fmt: abi.Format = .{};
        fmt.fmt.pix = .{ .width = width, .height = height, .pixelformat = pixelformat, .field = abi.field_none };
        if (dev.ioctl(abi.vidioc_s_fmt, &fmt) != 0) continue;
        const pix = fmt.fmt.pix;
        if (pix.pixelformat != pixelformat or pix.width == 0 or pix.height == 0) continue;
        return .{
            .width = pix.width,
            .height = pix.height,
            .pixelformat = pix.pixelformat,
            .bytesperline = pix.bytesperline,
            .sizeimage = pix.sizeimage,
            .streaming = streaming,
            .read_io = node & abi.cap_readwrite != 0,
        };
    }
    return error.NoUsableFormat;
}

const self_mod = @This();

/// A webcam that offers `formats` at one fixed size, like a UVC camera
/// that rounds every request to its nearest mode.
const Mock = struct {
    caps: u32 = abi.cap_video_capture | abi.cap_streaming,
    formats: []const u32 = &.{abi.pix_yuyv},
    width: u32 = 640,
    height: u32 = 480,
    querycap_errno: u16 = 0,
    calls: u32 = 0,

    fn ioctl(ctx: *anyopaque, request: u32, arg: *anyopaque) u16 {
        const self: *Mock = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (request == abi.vidioc_querycap) {
            const cap: *abi.Capability = @ptrCast(@alignCast(arg));
            cap.capabilities = self.caps;
            return self.querycap_errno;
        }
        if (request != abi.vidioc_s_fmt) return 25;
        const fmt: *abi.Format = @ptrCast(@alignCast(arg));
        const pix = &fmt.fmt.pix;
        if (std.mem.indexOfScalar(u32, self.formats, pix.pixelformat) == null) pix.pixelformat = self.formats[0];
        pix.width = self.width;
        pix.height = self.height;
        pix.bytesperline = self.width * 2;
        pix.sizeimage = self.width * self.height * 2;
        return 0;
    }

    fn device(self: *Mock) self_mod.Device {
        return .{ .ctx = self, .ioctlFn = ioctl };
    }
};

test "the ABI matches videodev2.h on a 64-bit host" {
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(abi.Capability));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(abi.PixFormat));
    try std.testing.expectEqual(@as(u32, 0x80685600), abi.vidioc_querycap);
    if (@sizeOf(usize) == 8) {
        try std.testing.expectEqual(@as(usize, 208), @sizeOf(abi.Format));
        try std.testing.expectEqual(@as(u32, 0xC0D05605), abi.vidioc_s_fmt);
        try std.testing.expectEqual(@as(u32, 0xC0D05604), abi.vidioc_g_fmt);
    }
    try std.testing.expectEqual(@as(u32, 0x56595559), abi.pix_yuyv);
}

test "a YUYV webcam agrees YUYV at the size it rounds to" {
    var mock: Mock = .{};
    const got = try self_mod.negotiate(mock.device(), 320, 240);
    try std.testing.expectEqual(abi.pix_yuyv, got.pixelformat);
    try std.testing.expectEqual(@as(u32, 640), got.width);
    try std.testing.expectEqual(@as(u32, 480), got.height);
    try std.testing.expectEqual(@as(u32, 1280), got.bytesperline);
    try std.testing.expect(got.streaming);
}

test "a webcam without YUYV falls back to RGB565" {
    var mock: Mock = .{ .formats = &.{abi.pix_rgb565} };
    const got = try self_mod.negotiate(mock.device(), 320, 240);
    try std.testing.expectEqual(abi.pix_rgb565, got.pixelformat);
}

test "a webcam with neither format is refused" {
    var mock: Mock = .{ .formats = &.{abi.fourcc("MJPG")} };
    try std.testing.expectError(error.NoUsableFormat, self_mod.negotiate(mock.device(), 320, 240));
}

test "a node that cannot capture, or has no I/O, is refused before any format" {
    var output: Mock = .{ .caps = 0x2 | abi.cap_streaming };
    try std.testing.expectError(error.NotCapture, self_mod.negotiate(output.device(), 320, 240));
    try std.testing.expectEqual(@as(u32, 1), output.calls);
    var no_io: Mock = .{ .caps = abi.cap_video_capture };
    try std.testing.expectError(error.NoIo, self_mod.negotiate(no_io.device(), 320, 240));
}

test "device_caps wins when the driver reports it" {
    var mock: Mock = .{ .caps = abi.cap_device_caps | abi.cap_video_capture | abi.cap_readwrite };
    var cap: abi.Capability = .{ .capabilities = mock.caps, .device_caps = abi.cap_readwrite };
    try std.testing.expectEqual(abi.cap_readwrite, cap.node());
    try std.testing.expectError(error.NotCapture, self_mod.negotiate(mock.device(), 320, 240));
}

test "a failed QUERYCAP refuses" {
    var mock: Mock = .{ .querycap_errno = 13 };
    try std.testing.expectError(error.QueryFailed, self_mod.negotiate(mock.device(), 320, 240));
    _ = builtin;
}
