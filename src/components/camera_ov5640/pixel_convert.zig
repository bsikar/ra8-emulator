//! Turns a source's native pixels into the bytes the firmware asked for.
//!
//! Decoding sources (still image, video, pipe, webcam) hand over one frame
//! of 8-bit RGB at whatever size they have. The firmware programmed the
//! OV5640 and CEU for a pixel format and a size; this file maps one onto
//! the other, so a source only decodes.
//!
//! RGB565 is stored little-endian, the way a Cortex-M halfword read sees
//! it. YUV422 is YUYV (Y0 U Y1 V), BT.601 studio range (Y 16..235), with U
//! and V averaged over the pair. Scaling is nearest-neighbour, which keeps
//! every output byte a pure function of the source frame.
const std = @import("std");

pub const Format = enum {
    rgb565,
    yuv422,

    /// Every supported format packs two bytes per pixel.
    pub const bytes_per_pixel: u32 = 2;
};

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,
};

/// One native frame, row-major, `width * height` pixels of three bytes
/// each (R, G, B): the bytes a host decoder or capture hands over.
pub const Frame = struct {
    width: u32,
    height: u32,
    pixels: []const u8,

    pub fn at(self: Frame, x: u32, y: u32) Rgb {
        const p = self.pixels[(@as(usize, y) * self.width + x) * 3 ..][0..3];
        return .{ .r = p[0], .g = p[1], .b = p[2] };
    }
};

/// The source pixel a destination pixel samples, nearest-neighbour.
pub fn sample(frame: Frame, x: u32, y: u32, out_width: u32, out_lines: u32) Rgb {
    const sx: u32 = @intCast(@as(u64, x) * frame.width / out_width);
    const sy: u32 = @intCast(@as(u64, y) * frame.height / out_lines);
    return frame.at(sx, sy);
}

pub fn rgb565(c: Rgb) [2]u8 {
    const value: u16 = @as(u16, c.r >> 3) << 11 | @as(u16, c.g >> 2) << 5 | (c.b >> 3);
    return .{ @truncate(value), @truncate(value >> 8) };
}

pub fn luma(c: Rgb) u8 {
    return clamp(((66 * @as(i32, c.r) + 129 * @as(i32, c.g) + 25 * @as(i32, c.b) + 128) >> 8) + 16);
}

fn blueDiff(c: Rgb) i32 {
    return ((-38 * @as(i32, c.r) - 74 * @as(i32, c.g) + 112 * @as(i32, c.b) + 128) >> 8) + 128;
}

fn redDiff(c: Rgb) i32 {
    return ((112 * @as(i32, c.r) - 94 * @as(i32, c.g) - 18 * @as(i32, c.b) + 128) >> 8) + 128;
}

/// The four YUYV bytes for a pixel pair.
pub fn yuyv(left: Rgb, right: Rgb) [4]u8 {
    const u = clamp(@divFloor(blueDiff(left) + blueDiff(right), 2));
    const v = clamp(@divFloor(redDiff(left) + redDiff(right), 2));
    return .{ luma(left), u, luma(right), v };
}

fn clamp(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, 255));
}

/// Byte `index` of destination line `row`, for a line `width` bytes wide
/// and a frame `lines` lines tall. A trailing odd byte reads as zero.
pub fn byteAt(frame: Frame, format: Format, row: u32, index: u32, width: u32, lines: u32) u8 {
    const pixels = width / Format.bytes_per_pixel;
    switch (format) {
        .rgb565 => {
            const x = index / 2;
            if (x >= pixels) return 0;
            return rgb565(sample(frame, x, row, pixels, lines))[index % 2];
        },
        .yuv422 => {
            const left = index / 4 * 2;
            if (left >= pixels) return 0;
            const right = @min(left + 1, pixels - 1);
            const pair = yuyv(sample(frame, left, row, pixels, lines), sample(frame, right, row, pixels, lines));
            return pair[index % 4];
        },
    }
}

const red = Rgb{ .r = 255, .g = 0, .b = 0 };
const white = Rgb{ .r = 255, .g = 255, .b = 255 };
const black = Rgb{ .r = 0, .g = 0, .b = 0 };
const blue = Rgb{ .r = 0, .g = 0, .b = 255 };

test "RGB565 packs 5-6-5 little-endian" {
    try std.testing.expectEqual([2]u8{ 0x00, 0xF8 }, rgb565(red));
    try std.testing.expectEqual([2]u8{ 0xFF, 0xFF }, rgb565(white));
    try std.testing.expectEqual([2]u8{ 0x00, 0x00 }, rgb565(black));
    try std.testing.expectEqual([2]u8{ 0x1F, 0x00 }, rgb565(blue));
    try std.testing.expectEqual([2]u8{ 0xE0, 0x07 }, rgb565(.{ .r = 0, .g = 255, .b = 0 }));
}

test "YUYV uses BT.601 studio range" {
    try std.testing.expectEqual([4]u8{ 235, 128, 235, 128 }, yuyv(white, white));
    try std.testing.expectEqual([4]u8{ 16, 128, 16, 128 }, yuyv(black, black));
    try std.testing.expectEqual([4]u8{ 82, 90, 82, 240 }, yuyv(red, red));
}

test "YUYV averages chroma over the pair and keeps each luma" {
    const pair = yuyv(red, blue);
    try std.testing.expectEqual(@as(u8, 82), pair[0]);
    try std.testing.expectEqual(luma(blue), pair[2]);
    const u = @divFloor(blueDiff(red) + blueDiff(blue), 2);
    try std.testing.expectEqual(@as(u8, @intCast(u)), pair[1]);
}

const quad = [_]u8{ 255, 0, 0, 255, 255, 255, 0, 0, 0, 0, 0, 255 };
const two_by_two = Frame{ .width = 2, .height = 2, .pixels = &quad };

test "scaling up repeats each source pixel" {
    try std.testing.expectEqual(red, sample(two_by_two, 0, 0, 4, 4));
    try std.testing.expectEqual(red, sample(two_by_two, 1, 1, 4, 4));
    try std.testing.expectEqual(white, sample(two_by_two, 2, 0, 4, 4));
    try std.testing.expectEqual(black, sample(two_by_two, 1, 2, 4, 4));
    try std.testing.expectEqual(blue, sample(two_by_two, 3, 3, 4, 4));
}

test "scaling down picks the nearest source pixel" {
    try std.testing.expectEqual(red, sample(two_by_two, 0, 0, 1, 1));
    const wide = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0, 0, 255 };
    const strip = Frame{ .width = 8, .height = 1, .pixels = &wide };
    try std.testing.expectEqual(red, sample(strip, 0, 0, 4, 1));
    try std.testing.expectEqual(white, sample(strip, 1, 0, 4, 1));
    try std.testing.expectEqual(black, sample(strip, 2, 0, 4, 1));
    try std.testing.expectEqual(blue, sample(strip, 3, 0, 4, 1));
}

test "byteAt walks a line in the programmed format" {
    // 2 pixels wide (4 bytes), 2 lines; the frame is 2x2, so no scaling.
    try std.testing.expectEqual(@as(u8, 0x00), byteAt(two_by_two, .rgb565, 0, 0, 4, 2));
    try std.testing.expectEqual(@as(u8, 0xF8), byteAt(two_by_two, .rgb565, 0, 1, 4, 2));
    try std.testing.expectEqual(@as(u8, 0xFF), byteAt(two_by_two, .rgb565, 0, 2, 4, 2));
    try std.testing.expectEqual(@as(u8, 0x1F), byteAt(two_by_two, .rgb565, 1, 2, 4, 2));
    try std.testing.expectEqual(@as(u8, 16), byteAt(two_by_two, .yuv422, 1, 0, 4, 2));
    try std.testing.expectEqual(@as(u8, 0), byteAt(two_by_two, .rgb565, 0, 4, 5, 2));
}
