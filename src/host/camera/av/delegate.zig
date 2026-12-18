//! The macOS capture delegate's body (RA8EMU-502). AVFoundation calls
//! captureOutput:didOutputSampleBuffer:fromConnection: on its dispatch
//! queue with a CMSampleBuffer; `didOutput` is that method's IMP. It takes
//! the sample's CVPixelBuffer, locks it read-only, and puts the bytes in the
//! active sink's Mailbox. A sample in another pixel format, one that won't
//! lock, or one with no base address is counted as dropped.
//!
//! One webcam runs at a time, so the active sink is one process-wide
//! pointer. The session must stop (stopRunning returns once the queue has
//! no callback in flight) before `detach`, so a callback never sees a sink
//! that is gone.
const builtin = @import("builtin");
const std = @import("std");

const frame = @import("frame.zig");

const lock_read_only: u64 = 1; // kCVPixelBufferLock_ReadOnly

/// The CoreMedia and CoreVideo calls a sample needs.
pub const Media = struct {
    image_buffer: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    lock: *const fn (?*anyopaque, u64) callconv(.c) i32,
    unlock: *const fn (?*anyopaque, u64) callconv(.c) i32,
    base: *const fn (?*anyopaque) callconv(.c) ?[*]const u8,
    stride: *const fn (?*anyopaque) callconv(.c) usize,
    width: *const fn (?*anyopaque) callconv(.c) usize,
    height: *const fn (?*anyopaque) callconv(.c) usize,
    os_type: *const fn (?*anyopaque) callconv(.c) u32,
};

pub const Sink = struct {
    media: Media,
    box: *frame.Mailbox,
    kept: std.atomic.Value(u32) = .init(0),
    dropped: std.atomic.Value(u32) = .init(0),
};

var active: std.atomic.Value(?*Sink) = .init(null);

pub fn attach(sink: *Sink) void {
    active.store(sink, .release);
}

pub fn detach() void {
    active.store(null, .release);
}

/// One sample into `sink`; true when it became the newest frame.
fn onSample(sink: *Sink, sample: ?*anyopaque) bool {
    const kept = keep(sink.media, sink.box, sample);
    _ = if (kept) sink.kept.fetchAdd(1, .monotonic) else sink.dropped.fetchAdd(1, .monotonic);
    return kept;
}

fn keep(media: Media, box: *frame.Mailbox, sample: ?*anyopaque) bool {
    const buffer = media.image_buffer(sample) orelse return false;
    if (frame.pixelOf(media.os_type(buffer)) != box.pixel) return false;
    if (media.lock(buffer, lock_read_only) != 0) return false;
    defer _ = media.unlock(buffer, lock_read_only);
    const base = media.base(buffer) orelse return false;
    const stride = media.stride(buffer);
    const height = media.height(buffer);
    return box.put(base[0 .. stride * height], stride, media.width(buffer), height);
}

/// The delegate method's IMP: (self, _cmd, output, sample, connection).
pub fn didOutput(
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    sample: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const sink = active.load(.acquire) orelse return;
    _ = onSample(sink, sample);
}

pub const coremedia_path = "/System/Library/Frameworks/CoreMedia.framework/CoreMedia";
pub const corevideo_path = "/System/Library/Frameworks/CoreVideo.framework/CoreVideo";

/// This Mac's CoreMedia and CoreVideo; null off macOS or when one is
/// missing. The libraries stay loaded for the life of the process.
pub fn host() ?Media {
    if (builtin.os.tag != .macos) return null;
    var cm = std.DynLib.open(coremedia_path) catch return null;
    var cv = std.DynLib.open(corevideo_path) catch return null;
    return .{
        .image_buffer = cm.lookup(@FieldType(Media, "image_buffer"), "CMSampleBufferGetImageBuffer") orelse return null,
        .lock = cv.lookup(@FieldType(Media, "lock"), "CVPixelBufferLockBaseAddress") orelse return null,
        .unlock = cv.lookup(@FieldType(Media, "unlock"), "CVPixelBufferUnlockBaseAddress") orelse return null,
        .base = cv.lookup(@FieldType(Media, "base"), "CVPixelBufferGetBaseAddress") orelse return null,
        .stride = cv.lookup(@FieldType(Media, "stride"), "CVPixelBufferGetBytesPerRow") orelse return null,
        .width = cv.lookup(@FieldType(Media, "width"), "CVPixelBufferGetWidth") orelse return null,
        .height = cv.lookup(@FieldType(Media, "height"), "CVPixelBufferGetHeight") orelse return null,
        .os_type = cv.lookup(@FieldType(Media, "os_type"), "CVPixelBufferGetPixelFormatType") orelse return null,
    };
}

const delegate = @This();

var pixels = [_]u8{ 10, 20, 30, 255, 0xEE, 0xEE, 0xEE, 0xEE };
var fake_buffer: u8 = 0;
var has_buffer = true;
var has_base = true;
var lock_result: i32 = 0;
var os_type: u32 = frame.cv_bgra;
var locks: u32 = 0;
var unlocks: u32 = 0;

fn reset() void {
    has_buffer = true;
    has_base = true;
    lock_result = 0;
    os_type = frame.cv_bgra;
    locks = 0;
    unlocks = 0;
}

fn imageBuffer(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    return if (has_buffer) &fake_buffer else null;
}
fn lock(_: ?*anyopaque, flags: u64) callconv(.c) i32 {
    std.debug.assert(flags == delegate.lock_read_only);
    locks += 1;
    return lock_result;
}
fn unlock(_: ?*anyopaque, _: u64) callconv(.c) i32 {
    unlocks += 1;
    return 0;
}
fn testBase(_: ?*anyopaque) callconv(.c) ?[*]const u8 {
    return if (has_base) &pixels else null;
}
fn testStride(_: ?*anyopaque) callconv(.c) usize {
    return 8;
}
fn one(_: ?*anyopaque) callconv(.c) usize {
    return 1;
}
fn osType(_: ?*anyopaque) callconv(.c) u32 {
    return os_type;
}

const test_media: delegate.Media = .{
    .image_buffer = imageBuffer,
    .lock = lock,
    .unlock = unlock,
    .base = testBase,
    .stride = testStride,
    .width = one,
    .height = one,
    .os_type = osType,
};

test "a good sample becomes the newest frame and is unlocked" {
    reset();
    var box = try frame.Mailbox.init(std.testing.allocator, .bgra, 1, 1);
    defer box.deinit();
    var sink: delegate.Sink = .{ .media = test_media, .box = &box };
    try std.testing.expect(delegate.onSample(&sink, null));
    var out: [3]u8 = undefined;
    try std.testing.expect(box.take(&out));
    try std.testing.expectEqualSlices(u8, &.{ 30, 20, 10 }, &out);
    try std.testing.expectEqual(@as(u32, 1), locks);
    try std.testing.expectEqual(@as(u32, 1), unlocks);
    try std.testing.expectEqual(@as(u32, 1), sink.kept.load(.monotonic));
}

test "unusable samples are dropped and never left locked" {
    reset();
    var box = try frame.Mailbox.init(std.testing.allocator, .bgra, 1, 1);
    defer box.deinit();
    var sink: delegate.Sink = .{ .media = test_media, .box = &box };
    has_buffer = false;
    try std.testing.expect(!delegate.onSample(&sink, null));
    has_buffer = true;
    os_type = frame.cv_2vuy;
    try std.testing.expect(!delegate.onSample(&sink, null));
    os_type = frame.cv_bgra;
    lock_result = -6660;
    try std.testing.expect(!delegate.onSample(&sink, null));
    lock_result = 0;
    has_base = false;
    try std.testing.expect(!delegate.onSample(&sink, null));
    try std.testing.expectEqual(@as(u32, 4), sink.dropped.load(.monotonic));
    try std.testing.expectEqual(locks, unlocks + 1);
}

test "the IMP feeds only an attached sink" {
    reset();
    var box = try frame.Mailbox.init(std.testing.allocator, .bgra, 1, 1);
    defer box.deinit();
    var sink: delegate.Sink = .{ .media = test_media, .box = &box };
    var out: [3]u8 = undefined;
    delegate.didOutput(null, null, null, null, null);
    try std.testing.expect(!box.take(&out));
    delegate.attach(&sink);
    delegate.didOutput(null, null, null, null, null);
    delegate.detach();
    try std.testing.expect(box.take(&out));
    delegate.didOutput(null, null, null, null, null);
    try std.testing.expectEqual(@as(u32, 1), sink.kept.load(.monotonic));
}

test "off macOS there is no CoreMedia" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    try std.testing.expect(delegate.host() == null);
}
