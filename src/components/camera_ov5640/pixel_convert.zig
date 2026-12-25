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

/// Fill `out` with destination bytes starting at `(row, column)` for a line
/// `width` bytes wide and `lines` tall. Produces bit-exact output to calling
/// `byteAt` for each offset, avoiding per-byte 64-bit divisions and duplicate
/// pixel/pair color conversions.
pub fn fillRow(frame: Frame, format: Format, row: u32, column: u32, width: u32, lines: u32, out: []u8) void {
    if (out.len == 0) return;
    const pixels = width / Format.bytes_per_pixel;
    if (pixels == 0 or frame.width == 0 or frame.height == 0 or lines == 0) {
        @memset(out, 0);
        return;
    }
    const sy: usize = @intCast(@as(u64, row) * frame.height / lines);
    const src_row = frame.pixels[sy * frame.width * 3 ..][0 .. @as(usize, frame.width) * 3];
    switch (format) {
        .rgb565 => fillRgb565(frame, src_row, row, column, width, lines, pixels, out),
        .yuv422 => fillYuv422(frame, src_row, row, column, width, lines, pixels, out),
    }
}

inline fn rgbAt(src_row: []const u8, sx: usize) Rgb {
    const off = sx * 3;
    return .{ .r = src_row[off], .g = src_row[off + 1], .b = src_row[off + 2] };
}

fn fillRgb565(
    frame: Frame,
    src_row: []const u8,
    row: u32,
    column: u32,
    width: u32,
    lines: u32,
    pixels: u32,
    out: []u8,
) void {
    var i: usize = 0;
    if ((column & 1) != 0) {
        out[0] = byteAt(frame, .rgb565, row, column, width, lines);
        i = 1;
    }
    const x: u32 = (column + @as(u32, @intCast(i))) / 2;
    if (x < pixels) {
        const n_px = @min((out.len - i) / 2, @as(usize, pixels - x));
        const dst_slice = out[i..][0 .. n_px * 2];
        if (frame.width == pixels) {
            fillRgb565Direct(src_row[@as(usize, x) * 3 ..][0 .. n_px * 3], dst_slice, n_px);
        } else {
            fillRgb565Scaled(src_row, frame.width, pixels, x, dst_slice, n_px);
        }
        i += n_px * 2;
    }
    while (i < out.len) : (i += 1) {
        out[i] = byteAt(frame, .rgb565, row, column + @as(u32, @intCast(i)), width, lines);
    }
}

fn fillRgb565Direct(src_slice: []const u8, dst_slice: []u8, n_px: usize) void {
    var s: usize = 0;
    var d: usize = 0;
    for (0..n_px) |_| {
        const val: u16 = (@as(u16, src_slice[s] >> 3) << 11) |
            (@as(u16, src_slice[s + 1] >> 2) << 5) |
            (src_slice[s + 2] >> 3);
        dst_slice[d] = @truncate(val);
        dst_slice[d + 1] = @truncate(val >> 8);
        s += 3;
        d += 2;
    }
}

fn fillRgb565Scaled(src_row: []const u8, frame_width: u32, pixels: u32, x0: u32, dst_slice: []u8, n_px: usize) void {
    const fw: u64 = frame_width;
    const pw: u64 = pixels;
    const num0 = @as(u64, x0) * fw;
    var sx: usize = @intCast(num0 / pw);
    var rem: u64 = num0 % pw;
    const q_step: usize = @intCast(fw / pw);
    const r_step: u64 = fw % pw;
    for (0..n_px) |k| {
        const p = rgb565(rgbAt(src_row, sx));
        dst_slice[k * 2] = p[0];
        dst_slice[k * 2 + 1] = p[1];
        sx += q_step;
        rem += r_step;
        if (rem >= pw) {
            sx += 1;
            rem -= pw;
        }
    }
}

fn fillYuv422(
    frame: Frame,
    src_row: []const u8,
    row: u32,
    column: u32,
    width: u32,
    lines: u32,
    pixels: u32,
    out: []u8,
) void {
    var i: usize = 0;
    while (i < out.len and ((column + @as(u32, @intCast(i))) & 3) != 0) : (i += 1) {
        out[i] = byteAt(frame, .yuv422, row, column + @as(u32, @intCast(i)), width, lines);
    }
    var x: u32 = (column + @as(u32, @intCast(i))) / 2;
    if (frame.width == pixels) {
        while (i + 4 <= out.len and x + 1 < pixels) : ({
            i += 4;
            x += 2;
        }) {
            const pair = yuyv(rgbAt(src_row, x), rgbAt(src_row, x + 1));
            out[i..][0..4].* = pair;
        }
    } else if (x + 1 < pixels) {
        fillYuv422Scaled(src_row, frame.width, pixels, &i, &x, out);
    }
    while (i < out.len) : (i += 1) {
        out[i] = byteAt(frame, .yuv422, row, column + @as(u32, @intCast(i)), width, lines);
    }
}

fn fillYuv422Scaled(src_row: []const u8, frame_width: u32, pixels: u32, i_ptr: *usize, x_ptr: *u32, out: []u8) void {
    const fw: u64 = frame_width;
    const pw: u64 = pixels;
    var i = i_ptr.*;
    var x = x_ptr.*;
    const num0 = @as(u64, x) * fw;
    var sx: usize = @intCast(num0 / pw);
    var rem: u64 = num0 % pw;
    const q_step: usize = @intCast(fw / pw);
    const r_step: u64 = fw % pw;
    while (i + 4 <= out.len and x + 1 < pixels) : ({
        i += 4;
        x += 2;
    }) {
        const left = rgbAt(src_row, sx);
        sx += q_step;
        rem += r_step;
        if (rem >= pw) {
            sx += 1;
            rem -= pw;
        }
        const right = rgbAt(src_row, sx);
        sx += q_step;
        rem += r_step;
        if (rem >= pw) {
            sx += 1;
            rem -= pw;
        }
        out[i..][0..4].* = yuyv(left, right);
    }
    i_ptr.* = i;
    x_ptr.* = x;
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

test "fillRow matches byteAt across 1:1, upscaled, downscaled, unaligned and odd-width spans" {
    var pixels: [13 * 7 * 3]u8 = undefined;
    for (&pixels, 0..) |*b, idx| {
        b.* = @truncate(idx *% 41 +% 17);
    }
    const frame = Frame{ .width = 13, .height = 7, .pixels = &pixels };
    const widths = [_]u32{ 26, 17, 42, 7 };
    const formats = [_]Format{ .rgb565, .yuv422 };
    for (formats) |fmt| {
        for (widths) |w| {
            for ([_]u32{ 0, 1, 2, 3, 5 }) |col| {
                var got: [29]u8 = undefined;
                var ref: [29]u8 = undefined;
                fillRow(frame, fmt, 3, col, w, 9, &got);
                for (0..ref.len) |idx| {
                    ref[idx] = byteAt(frame, fmt, 3, col + @as(u32, @intCast(idx)), w, 9);
                }
                try std.testing.expectEqualSlices(u8, &ref, &got);
            }
        }
    }
}
