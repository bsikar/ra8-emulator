//! A Media Foundation reader as the webcam source's capture (RA8EMU-501):
//! each read takes one sample from the open reader, flattens it, and copies
//! YUY2 through as YUYV or turns RGB32 (B, G, R, X, top-down) into RGB24,
//! so the same Webcam that decodes V4L2 frames decodes these. A gap,
//! the end of the stream, a failed call or a short buffer is a failed read,
//! which the source answers by holding the last frame.
const std = @import("std");

const abi = @import("abi.zig");
const com = @import("com.zig");
const consent = @import("../webcam/consent.zig");
const mf_open = @import("open.zig");
const negotiate = @import("../v4l2/negotiate.zig");
const source = @import("../webcam/input.zig");
const v4l2 = @import("../v4l2/abi.zig");

/// How many empty samples (stream ticks) one read waits through.
const gap_tries = 4;

pub const MfCapture = struct {
    allocator: std.mem.Allocator,
    reader: mf_open.Reader,
    name: [24]u8 = undefined,
    name_len: usize = 0,

    /// Takes the reader; closing the capture closes it.
    pub fn create(allocator: std.mem.Allocator, reader: mf_open.Reader) error{OutOfMemory}!*MfCapture {
        const self = try allocator.create(MfCapture);
        self.* = .{ .allocator = allocator, .reader = reader };
        return self;
    }

    /// Names the camera for the log lines and the source's detail.
    pub fn setName(self: *MfCapture, text: []const u8) void {
        self.name_len = @min(text.len, self.name.len);
        @memcpy(self.name[0..self.name_len], text[0..self.name_len]);
    }

    pub fn named(self: *const MfCapture) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn capture(self: *MfCapture) source.Capture {
        return .{ .ctx = self, .readFn = read, .closeFn = close };
    }

    /// The layout the bytes handed to Webcam have.
    pub fn agreed(self: *const MfCapture) negotiate.Agreed {
        const r = self.reader;
        const pixel: u32 = if (r.subtype == .yuy2) 2 else 3;
        const format = if (r.subtype == .yuy2) v4l2.pix_yuyv else v4l2.pix_rgb24;
        return .{
            .width = r.width,
            .height = r.height,
            .pixelformat = format,
            .bytesperline = r.width * pixel,
            .sizeimage = r.width * pixel * r.height,
            .streaming = true,
        };
    }

    fn read(ctx: *anyopaque, out: []u8) bool {
        const self: *MfCapture = @ptrCast(@alignCast(ctx));
        const sample = self.next() orelse return false;
        defer com.release(sample);
        var buffer: ?*anyopaque = null;
        if (!abi.succeeded(com.toContiguous(sample, &buffer)) or buffer == null) return false;
        defer com.release(buffer.?);
        var bytes: ?[*]u8 = null;
        var length: u32 = 0;
        if (!abi.succeeded(com.lock(buffer.?, &bytes, &length)) or bytes == null) return false;
        defer _ = com.unlock(buffer.?);
        return copy(self.reader.subtype, bytes.?[0..length], out);
    }

    /// The next real sample, waiting through a few gaps; null on an error or the end.
    fn next(self: *MfCapture) ?*anyopaque {
        for (0..gap_tries) |_| {
            var flags: u32 = 0;
            var sample: ?*anyopaque = null;
            if (!abi.succeeded(
                com.readSample(self.reader.reader, abi.first_video_stream, &flags, &sample),
            )) return null;
            if (flags & abi.end_of_stream != 0) {
                if (sample) |s| com.release(s);
                return null;
            }
            if (sample) |s| return s;
        }
        return null;
    }

    fn close(ctx: *anyopaque) void {
        const self: *MfCapture = @ptrCast(@alignCast(ctx));
        self.reader.close();
        if (self.name_len > 0) consent.logStopStderr(self.named());
        self.allocator.destroy(self);
    }
};

/// Fills `out` from one locked frame; false when the frame is too short.
pub fn copy(subtype: mf_open.Subtype, frame: []const u8, out: []u8) bool {
    switch (subtype) {
        .yuy2 => {
            if (frame.len < out.len) return false;
            @memcpy(out, frame[0..out.len]);
        },
        .rgb32 => {
            const pixels = out.len / 3;
            if (frame.len < pixels * 4) return false;
            for (0..pixels) |i| {
                out[i * 3 + 0] = frame[i * 4 + 2];
                out[i * 3 + 1] = frame[i * 4 + 1];
                out[i * 3 + 2] = frame[i * 4 + 0];
            }
        },
    }
    return true;
}

const mf = abi;
const mf_capture = @This();
const input = source;

const Fake = extern struct { vtable: [*]const ?*const anyopaque };

var objects: [8]Fake = undefined;
var made: usize = 0;
var live: i32 = 0;
var gaps: u32 = 0;
var ended = false;
var test_frame: []const u8 = &.{};
var stopped = false;
const table = vtable();

fn reset(bytes: []const u8) void {
    made = 0;
    live = 0;
    gaps = 0;
    ended = false;
    test_frame = bytes;
    stopped = false;
}

fn make() *anyopaque {
    objects[made] = .{ .vtable = &table };
    made += 1;
    live += 1;
    return &objects[made - 1];
}

fn release(_: *anyopaque) callconv(mf.cc) u32 {
    live -= 1;
    return 0;
}

fn readSample(
    _: *anyopaque,
    _: u32,
    _: u32,
    _: ?*u32,
    flags: *u32,
    _: ?*i64,
    out: *?*anyopaque,
) callconv(mf.cc) mf.HRESULT {
    flags.* = if (ended) mf.end_of_stream else 0;
    if (ended or gaps > 0) {
        if (gaps > 0) gaps -= 1;
        out.* = null;
        return 0;
    }
    out.* = make();
    return 0;
}

fn toContiguous(_: *anyopaque, out: *?*anyopaque) callconv(mf.cc) mf.HRESULT {
    out.* = make();
    return 0;
}

fn lock(_: *anyopaque, bytes: *?[*]u8, _: ?*u32, length: *u32) callconv(mf.cc) mf.HRESULT {
    bytes.* = @constCast(test_frame.ptr);
    length.* = @intCast(test_frame.len);
    return 0;
}

fn unlock(_: *anyopaque) callconv(mf.cc) mf.HRESULT {
    return 0;
}

fn shutdown(_: *anyopaque) callconv(mf.cc) mf.HRESULT {
    return 0;
}

fn vtable() [42]?*const anyopaque {
    var entries: [42]?*const anyopaque = @splat(null);
    entries[mf.slot.release] = @ptrCast(&release);
    entries[mf.slot.reader_read_sample] = @ptrCast(&readSample);
    entries[mf.slot.sample_to_contiguous] = @ptrCast(&toContiguous);
    entries[mf.slot.buffer_lock] = @ptrCast(&lock);
    entries[mf.slot.buffer_unlock] = @ptrCast(&unlock);
    entries[mf.slot.shutdown_object] = @ptrCast(&shutdown);
    return entries;
}

fn ok() mf.HRESULT {
    return 0;
}

fn stop() void {
    stopped = true;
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

const calls = mf_open.Calls{
    .startup = ok,
    .shutdown = stop,
    .create_attributes = none,
    .create_media_type = none,
    .enum_devices = noDevices,
    .create_reader = noReader,
    .free = free,
};

fn open(subtype: mf_open.Subtype) !*mf_capture.MfCapture {
    const reader = mf_open.Reader{
        .calls = calls,
        .reader = make(),
        .activator = make(),
        .subtype = subtype,
        .width = 2,
        .height = 1,
    };
    return mf_capture.MfCapture.create(std.testing.allocator, reader);
}

test "YUY2 frames are copied through as YUYV" {
    reset(&.{ 10, 20, 30, 40 });
    const self = try open(.yuy2);
    const agreed = self.agreed();
    try std.testing.expectEqual(v4l2.pix_yuyv, agreed.pixelformat);
    try std.testing.expectEqual(@as(u32, 4), agreed.bytesperline);
    var out: [4]u8 = undefined;
    const cap = self.capture();
    try std.testing.expect(cap.readFn(cap.ctx, &out));
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, &out);
    try std.testing.expectEqual(@as(i32, 2), live);
    cap.closeFn(cap.ctx);
    try std.testing.expectEqual(@as(i32, 0), live);
    try std.testing.expect(stopped);
}

test "RGB32 frames become RGB24 after waiting through gaps" {
    reset(&.{ 3, 2, 1, 0, 6, 5, 4, 0 });
    gaps = mf_capture.gap_tries - 1;
    const self = try open(.rgb32);
    try std.testing.expectEqual(v4l2.pix_rgb24, self.agreed().pixelformat);
    try std.testing.expectEqual(input.rawFormat(v4l2.pix_rgb24).?, .rgb24);
    var out: [6]u8 = undefined;
    const cap = self.capture();
    try std.testing.expect(cap.readFn(cap.ctx, &out));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, &out);
    cap.closeFn(cap.ctx);
    try std.testing.expectEqual(@as(i32, 0), live);
}

test "the end of the stream, endless gaps and short frames are failed reads" {
    var out: [4]u8 = undefined;
    reset(&.{ 1, 2, 3, 4 });
    ended = true;
    var self = try open(.yuy2);
    var cap = self.capture();
    try std.testing.expect(!cap.readFn(cap.ctx, &out));
    ended = false;
    gaps = mf_capture.gap_tries;
    try std.testing.expect(!cap.readFn(cap.ctx, &out));
    test_frame = &.{ 1, 2 };
    try std.testing.expect(!cap.readFn(cap.ctx, &out));
    cap.closeFn(cap.ctx);
    try std.testing.expectEqual(@as(i32, 0), live);
    self = undefined;
}
