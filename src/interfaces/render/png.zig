//! A PNG writer for the board view (RA8EMU-73): 8-bit RGBA, one IDAT,
//! filter type 0 on every row, deflated by the standard library. Pure Zig,
//! so a frame can leave the emulator without pulling in a C image library.
const std = @import("std");

/// The eight bytes every PNG opens with.
pub const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

/// Colour type 6: truecolour with alpha, 8 bits per channel.
const colour_rgba: u8 = 6;
pub const bytes_per_pixel: usize = 4;

pub const Error = error{ BadShape, EmptyImage };

/// Write one chunk: big-endian length, type, data, then the CRC-32 over
/// the type and data.
fn chunk(writer: anytype, kind: *const [4]u8, data: []const u8) !void {
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, crc.final(), .big);
}

/// The 13-byte IHDR body for a width x height RGBA image.
fn header(width: u32, height: u32) [13]u8 {
    var body: [13]u8 = undefined;
    std.mem.writeInt(u32, body[0..4], width, .big);
    std.mem.writeInt(u32, body[4..8], height, .big);
    body[8] = 8; // bit depth
    body[9] = colour_rgba;
    body[10] = 0; // deflate
    body[11] = 0; // adaptive filtering, type 0 used throughout
    body[12] = 0; // no interlace
    return body;
}

/// Encode `rgba` (row-major, width*height*4 bytes, no padding) as a PNG.
pub fn encode(allocator: std.mem.Allocator, writer: anytype, width: u32, height: u32, rgba: []const u8) !void {
    if (width == 0 or height == 0) return Error.EmptyImage;
    const row = std.math.mul(usize, width, bytes_per_pixel) catch return Error.BadShape;
    const expected = std.math.mul(usize, row, height) catch return Error.BadShape;
    if (rgba.len != expected) return Error.BadShape;
    var idat: std.Io.Writer.Allocating = try .initCapacity(allocator, 64);
    defer idat.deinit();
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var deflater = try std.compress.flate.Compress.init(&idat.writer, window, .zlib, .default);
    for (0..height) |y| {
        try deflater.writer.writeByte(0);
        try deflater.writer.writeAll(rgba[y * row ..][0..row]);
    }
    try deflater.finish();
    try writer.writeAll(&signature);
    try chunk(writer, "IHDR", &header(width, height));
    try chunk(writer, "IDAT", idat.written());
    try chunk(writer, "IEND", "");
}

/// Unpack ARGB8888 words, the GLCDC's composited format, into RGBA bytes.
/// `out` must hold four bytes per pixel.
pub fn fromArgb(pixels: []const u32, out: []u8) Error!void {
    const expected = std.math.mul(usize, pixels.len, bytes_per_pixel) catch return Error.BadShape;
    if (out.len != expected) return Error.BadShape;
    for (pixels, 0..) |argb, index| {
        const at = out[index * bytes_per_pixel ..][0..bytes_per_pixel];
        at[0] = @truncate(argb >> 16);
        at[1] = @truncate(argb >> 8);
        at[2] = @truncate(argb);
        at[3] = @truncate(argb >> 24);
    }
}

const TestChunk = struct { kind: []const u8, data: []const u8 };

/// Split an encoded image into chunks, checking each CRC on the way.
fn chunks(bytes: []const u8, out: []TestChunk) !usize {
    try std.testing.expectEqualSlices(u8, &signature, bytes[0..8]);
    var at: usize = 8;
    var count: usize = 0;
    while (at < bytes.len) : (count += 1) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        const kind = bytes[at + 4 ..][0..4];
        const data = bytes[at + 8 ..][0..len];
        var crc = std.hash.Crc32.init();
        crc.update(kind);
        crc.update(data);
        try std.testing.expectEqual(crc.final(), std.mem.readInt(u32, bytes[at + 8 + len ..][0..4], .big));
        out[count] = .{ .kind = kind, .data = data };
        at += 12 + len;
    }
    return count;
}

test "an RGBA image encodes as IHDR, IDAT and IEND with filtered rows inside" {
    const rgba = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try encode(std.testing.allocator, &out.writer, 2, 2, &rgba);
    var found: [4]TestChunk = undefined;
    try std.testing.expectEqual(@as(usize, 3), try chunks(out.written(), &found));
    try std.testing.expectEqualStrings("IHDR", found[0].kind);
    try std.testing.expectEqualSlices(u8, &header(2, 2), found[0].data);
    try std.testing.expectEqualStrings("IDAT", found[1].kind);
    try std.testing.expectEqualStrings("IEND", found[2].kind);
    try std.testing.expectEqual(@as(usize, 0), found[2].data.len);

    var stream: std.Io.Reader = .fixed(found[1].data);
    var raw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer raw.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&stream, .zlib, &window);
    _ = try inflate.reader.streamRemaining(&raw.writer);
    const rows = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 0, 9, 10, 11, 12, 13, 14, 15, 16 };
    try std.testing.expectEqualSlices(u8, &rows, raw.written());
}

test "the header names 8-bit RGBA, deflate, no interlace, big-endian size" {
    const body = header(800, 480);
    try std.testing.expectEqual(@as(u32, 800), std.mem.readInt(u32, body[0..4], .big));
    try std.testing.expectEqual(@as(u32, 480), std.mem.readInt(u32, body[4..8], .big));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 8, 6, 0, 0, 0 }, body[8..13]);
}

test "a wrong-sized buffer or an empty image is refused before anything is written" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const three = [_]u8{ 0, 0, 0 };
    try std.testing.expectError(Error.BadShape, encode(std.testing.allocator, &out.writer, 1, 1, &three));
    try std.testing.expectError(Error.EmptyImage, encode(std.testing.allocator, &out.writer, 0, 1, &three));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "ARGB8888 words unpack to R, G, B, A bytes" {
    const pixels = [_]u32{ 0x80FF_4020, 0x0000_00FF };
    var out: [8]u8 = undefined;
    try fromArgb(&pixels, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0x40, 0x20, 0x80, 0, 0, 0xFF, 0 }, &out);
    var short: [4]u8 = undefined;
    try std.testing.expectError(Error.BadShape, fromArgb(&pixels, &short));
}

test "overflowing dimensions are refused with BadShape before writing" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const max_u32 = std.math.maxInt(u32);
    try std.testing.expectError(Error.BadShape, encode(std.testing.allocator, &out.writer, max_u32, max_u32, &.{}));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}
