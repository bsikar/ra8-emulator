//! Grayscale conversion, diff.box delta cropping, and flate-1 compression (milestone M7).
//!
//! Stored frames use 8-bit grayscale up to 1024x600 pixels (~614 KB full frame).
//! An intra-segment frame stores only the minimal bounding box of differing pixels
//! against the segment keyframe, compressed with std.compress.flate level 1.
const std = @import("std");

const frame_types = @import("frame_types.zig");

pub const Rect = frame_types.Rect;

pub const Error = error{
    BadFrameShape,
    BadCropShape,
    Truncated,
    Corrupt,
    OutOfMemory,
};

/// Convert an ARGB8888 word to 8-bit grayscale using standard CCIR 601 luma.
pub fn argbToGray(argb: u32) u8 {
    const red = (argb >> 16) & 0xFF;
    const green = (argb >> 8) & 0xFF;
    const blue = argb & 0xFF;
    return @intCast((red * 299 + green * 587 + blue * 114 + 500) / 1000);
}

/// Convert a buffer of ARGB8888 pixels into 8-bit grayscale bytes.
pub fn toGray(argb: []const u32, gray: []u8) void {
    std.debug.assert(gray.len == argb.len);
    for (argb, gray) |pixel, *out| {
        out.* = argbToGray(pixel);
    }
}

/// The minimal bounding box covering differing pixels between `before` and `after`.
/// Null when both frames are identical.
pub fn diffBox(before: []const u8, after: []const u8, width: u32) ?Rect {
    if (width == 0 or before.len != after.len or before.len % width != 0) return null;
    const rows = before.len / width;
    var top: usize = 0;
    while (top < rows and firstDiff(before, after, width, top) == null) {
        top += 1;
    }
    if (top == rows) return null;
    var bottom: usize = rows - 1;
    while (firstDiff(before, after, width, bottom) == null) {
        bottom -= 1;
    }
    var left: usize = width;
    var right: usize = 0;
    for (top..bottom + 1) |row| {
        const first = firstDiff(before, after, width, row) orelse continue;
        left = @min(left, first);
        right = @max(right, lastDiff(before, after, width, row));
    }
    return .{
        .x = @intCast(left),
        .y = @intCast(top),
        .width = @intCast(right - left + 1),
        .height = @intCast(bottom - top + 1),
    };
}

fn firstDiff(before: []const u8, after: []const u8, width: u32, row: usize) ?usize {
    const from = row * width;
    const b_row = before[from .. from + width];
    const a_row = after[from .. from + width];
    for (b_row, a_row, 0..) |b, a, col| {
        if (b != a) return col;
    }
    return null;
}

fn lastDiff(before: []const u8, after: []const u8, width: u32, row: usize) usize {
    const from = row * width;
    const b_row = before[from .. from + width];
    const a_row = after[from .. from + width];
    var col: usize = width;
    while (col > 0) {
        col -= 1;
        if (b_row[col] != a_row[col]) return col;
    }
    return 0;
}

/// Extract pixels inside `rect` from `frame` into `out`.
pub fn extractCrop(frame: []const u8, frame_width: u32, rect: Rect, out: []u8) void {
    const expected = @as(usize, rect.width) * rect.height;
    std.debug.assert(out.len == expected);
    var dest_at: usize = 0;
    var r: usize = 0;
    while (r < rect.height) : (r += 1) {
        const src_at = (@as(usize, rect.y) + r) * frame_width + rect.x;
        @memcpy(out[dest_at .. dest_at + rect.width], frame[src_at .. src_at + rect.width]);
        dest_at += rect.width;
    }
}

/// Apply `crop` pixels inside `rect` onto `target` in place.
fn applyCrop(target: []u8, frame_width: u32, rect: Rect, crop: []const u8) void {
    const expected = @as(usize, rect.width) * rect.height;
    std.debug.assert(crop.len == expected);
    var src_at: usize = 0;
    var r: usize = 0;
    while (r < rect.height) : (r += 1) {
        const dest_at = (@as(usize, rect.y) + r) * frame_width + rect.x;
        @memcpy(target[dest_at .. dest_at + rect.width], crop[src_at .. src_at + rect.width]);
        src_at += rect.width;
    }
}

/// Compress an uncompressed byte slice with flate level 1 (raw deflate).
pub fn compress(allocator: std.mem.Allocator, uncompressed: []const u8) ![]u8 {
    if (uncompressed.len == 0) return try allocator.alloc(u8, 0);
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, 1024);
    defer out.deinit();
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var deflater = try std.compress.flate.Compress.init(&out.writer, window, .raw, .level_1);
    try deflater.writer.writeAll(uncompressed);
    try deflater.finish();
    return try allocator.dupe(u8, out.written());
}

/// Decompress raw flate data into caller-supplied `uncompressed` buffer.
pub fn decompress(allocator: std.mem.Allocator, compressed: []const u8, uncompressed: []u8) !void {
    if (compressed.len == 0 and uncompressed.len == 0) return;
    if (compressed.len == 0 and uncompressed.len > 0) return Error.Truncated;
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var reader: std.Io.Reader = .fixed(compressed);
    var inflater: std.compress.flate.Decompress = .init(&reader, .raw, window);
    inflater.reader.readSliceAll(uncompressed) catch |err| return mapInflateError(err, inflater.err);
    _ = inflater.reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => {},
        else => return Error.Corrupt,
    };
    if (reader.seek < reader.end) return Error.Corrupt;
}

fn mapInflateError(err: anytype, inner: anytype) Error {
    return switch (err) {
        error.EndOfStream => Error.Truncated,
        error.ReadFailed => if (inner) |ie|
            (if (ie == error.EndOfStream) Error.Truncated else Error.Corrupt)
        else
            Error.Corrupt,
    };
}

/// Reconstruct a full frame by copying `keyframe`, decompressing delta crop,
/// and applying it inside `rect`.
pub fn reconstruct(
    allocator: std.mem.Allocator,
    keyframe: []const u8,
    frame_width: u32,
    rect: Rect,
    compressed_crop: []const u8,
) ![]u8 {
    if (frame_width == 0) return Error.BadFrameShape;
    if (@as(usize, rect.x) + rect.width > frame_width) return Error.BadCropShape;
    const max_y = @as(usize, rect.y) + rect.height;
    if (max_y * frame_width > keyframe.len) return Error.BadCropShape;

    const full = try allocator.dupe(u8, keyframe);
    errdefer allocator.free(full);
    const crop_len = @as(usize, rect.width) * rect.height;
    if (crop_len == 0) return full;
    const crop_buf = try allocator.alloc(u8, crop_len);
    defer allocator.free(crop_buf);
    try decompress(allocator, compressed_crop, crop_buf);
    applyCrop(full, frame_width, rect, crop_buf);
    return full;
}

const test_self = @This();

const test_crop = test_self;

test "argbToGray matches CCIR 601 luma formula" {
    // Pure black
    try std.testing.expectEqual(@as(u8, 0), test_crop.argbToGray(0xFF000000));
    // Pure white
    try std.testing.expectEqual(@as(u8, 255), test_crop.argbToGray(0xFFFFFFFF));
    // Red: 255 * 0.299 = ~76
    try std.testing.expectEqual(@as(u8, 76), test_crop.argbToGray(0xFFFF0000));
    // Green: 255 * 0.587 = ~150
    try std.testing.expectEqual(@as(u8, 150), test_crop.argbToGray(0xFF00FF00));
    // Blue: 255 * 0.114 = ~29
    try std.testing.expectEqual(@as(u8, 29), test_crop.argbToGray(0xFF0000FF));
}

test "diffBox finds exact bounding box of changed pixels" {
    const width: u32 = 100;
    const height: u32 = 50;
    const count = width * height;
    var before: [count]u8 = undefined;
    var after: [count]u8 = undefined;
    @memset(&before, 10);
    @memset(&after, 10);

    // Identical frames produce null diffBox
    try std.testing.expectEqual(@as(?test_crop.Rect, null), test_crop.diffBox(&before, &after, width));

    // Change a single pixel at (20, 15)
    after[15 * width + 20] = 50;
    const single = test_crop.diffBox(&before, &after, width).?;
    try std.testing.expectEqual(@as(u16, 20), single.x);
    try std.testing.expectEqual(@as(u16, 15), single.y);
    try std.testing.expectEqual(@as(u16, 1), single.width);
    try std.testing.expectEqual(@as(u16, 1), single.height);

    // Change a 10x5 block from (30, 20) to (39, 24)
    var r: usize = 20;
    while (r <= 24) : (r += 1) {
        var c: usize = 30;
        while (c <= 39) : (c += 1) {
            after[r * width + c] = 80;
        }
    }
    const box = test_crop.diffBox(&before, &after, width).?;
    // Leftmost is still 20 from previous change, rightmost is 39
    try std.testing.expectEqual(@as(u16, 20), box.x);
    try std.testing.expectEqual(@as(u16, 15), box.y);
    try std.testing.expectEqual(@as(u16, 20), box.width); // [20..39] = 20 cols
    try std.testing.expectEqual(@as(u16, 10), box.height); // [15..24] = 10 rows
}

test "flate-1 compress and decompress round-trip" {
    const allocator = std.testing.allocator;
    const sample = "The quick brown fox jumps over the lazy dog. 1234567890 repeating pattern ";
    var data_buf: [sample.len * 20]u8 = undefined;
    for (0..20) |i| {
        @memcpy(data_buf[i * sample.len .. (i + 1) * sample.len], sample);
    }
    const data = &data_buf;

    const compressed = try test_crop.compress(allocator, data);
    defer allocator.free(compressed);

    // Compressed is smaller than uncompressed
    try std.testing.expect(compressed.len < data.len);

    const decompressed = try allocator.alloc(u8, data.len);
    defer allocator.free(decompressed);

    try test_crop.decompress(allocator, compressed, decompressed);
    try std.testing.expectEqualStrings(data, decompressed);
}

test "crop round trip is byte-exact on 1024x600 panel" {
    const allocator = std.testing.allocator;
    const width: u32 = 1024;
    const height: u32 = 600;
    const total_pixels = width * height;

    const keyframe = try allocator.alloc(u8, total_pixels);
    defer allocator.free(keyframe);
    const current = try allocator.alloc(u8, total_pixels);
    defer allocator.free(current);

    // Fill keyframe with deterministic gradient pattern
    for (keyframe, 0..) |*p, i| {
        p.* = @truncate((i * 17) ^ (i / width));
    }
    @memcpy(current, keyframe);

    // Modify a rectangular patch on current: (x=100, y=50, width=200, height=150)
    const patch_x: usize = 100;
    const patch_y: usize = 50;
    const patch_w: usize = 200;
    const patch_h: usize = 150;

    var y: usize = 0;
    while (y < patch_h) : (y += 1) {
        var x: usize = 0;
        while (x < patch_w) : (x += 1) {
            const idx = (patch_y + y) * width + (patch_x + x);
            current[idx] = @truncate(current[idx] +% 123);
        }
    }

    // Compute diff box
    const diff = test_crop.diffBox(keyframe, current, width).?;
    try std.testing.expectEqual(@as(u16, patch_x), diff.x);
    try std.testing.expectEqual(@as(u16, patch_y), diff.y);
    try std.testing.expectEqual(@as(u16, patch_w), diff.width);
    try std.testing.expectEqual(@as(u16, patch_h), diff.height);

    // Extract crop
    const crop_size = @as(usize, diff.width) * diff.height;
    const crop_pixels = try allocator.alloc(u8, crop_size);
    defer allocator.free(crop_pixels);
    test_crop.extractCrop(current, width, diff, crop_pixels);

    // Compress crop with flate level 1
    const compressed_crop = try test_crop.compress(allocator, crop_pixels);
    defer allocator.free(compressed_crop);

    // Reconstruct full frame from keyframe + delta
    const reconstructed = try test_crop.reconstruct(allocator, keyframe, width, diff, compressed_crop);
    defer allocator.free(reconstructed);

    // Byte-exact assertion
    try std.testing.expectEqualSlices(u8, current, reconstructed);
}

test "reconstruct rejects out-of-bounds crop rect" {
    const allocator = std.testing.allocator;
    const keyframe = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }; // 4x3 frame
    const width: u32 = 4;

    // x + width > frame_width (2 + 3 = 5 > 4)
    const bad_x = test_crop.Rect{ .x = 2, .y = 0, .width = 3, .height = 1 };
    try std.testing.expectError(
        test_crop.Error.BadCropShape,
        test_crop.reconstruct(allocator, &keyframe, width, bad_x, &.{}),
    );

    // (y + height) * width > keyframe.len ((2 + 2) * 4 = 16 > 12)
    const bad_y = test_crop.Rect{ .x = 0, .y = 2, .width = 2, .height = 2 };
    try std.testing.expectError(
        test_crop.Error.BadCropShape,
        test_crop.reconstruct(allocator, &keyframe, width, bad_y, &.{}),
    );

    // frame_width == 0
    const zero_w = test_crop.Rect{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try std.testing.expectError(
        test_crop.Error.BadFrameShape,
        test_crop.reconstruct(allocator, &keyframe, 0, zero_w, &.{}),
    );
}

test "decompress handles truncated and corrupt streams" {
    const allocator = std.testing.allocator;
    const plain = "Testing decompression error handling budgets in frame codec";
    const compressed = try test_crop.compress(allocator, plain);
    defer allocator.free(compressed);

    var out: [plain.len]u8 = undefined;

    // Truncated: only first half of compressed data
    const half = compressed[0 .. compressed.len / 2];
    try std.testing.expectError(test_crop.Error.Truncated, test_crop.decompress(allocator, half, &out));

    // Empty compressed buffer when output is non-empty
    try std.testing.expectError(test_crop.Error.Truncated, test_crop.decompress(allocator, &.{}, &out));

    // Corrupt: bit-flipped header/payload
    var corrupt_buf: [128]u8 = undefined;
    @memcpy(corrupt_buf[0..compressed.len], compressed);
    corrupt_buf[1] ^= 0xFF;
    corrupt_buf[2] ^= 0xAA;
    try std.testing.expectError(
        test_crop.Error.Corrupt,
        test_crop.decompress(allocator, corrupt_buf[0..compressed.len], &out),
    );
}

test "decompress rejects trailing bytes after stream" {
    const allocator = std.testing.allocator;
    const plain = "Valid payload before trailing garbage";
    const compressed = try test_crop.compress(allocator, plain);
    defer allocator.free(compressed);

    var out: [plain.len]u8 = undefined;

    // Append 4 garbage bytes
    var with_trailing = try allocator.alloc(u8, compressed.len + 4);
    defer allocator.free(with_trailing);
    @memcpy(with_trailing[0..compressed.len], compressed);
    @memcpy(with_trailing[compressed.len..], &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF });

    try std.testing.expectError(test_crop.Error.Corrupt, test_crop.decompress(allocator, with_trailing, &out));
}
