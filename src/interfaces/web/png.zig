//! Pure-Zig PNG encoder for the reusable `--web` workbench
//! (`ra8.web.png`, RA8EMU-1607).
//!
//! Encodes packed 4-bit grayscale (`gray4`), 8-bit grayscale (`gray8`),
//! little-endian `RGB565` (as 24-bit RGB), `RGBA8888` (32-bit RGBA), and
//! GLCDC `XRGB8888` `[]const u32` framebuffers with zlib deflate (`.fast`,
//! `.balanced`) or uncompressed RFC 1950 stored blocks (`.stored`).
const std = @import("std");

pub const png_signature: [8]u8 = .{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

pub const Compression = enum {
    /// Fast LZ77 deflate (zlib level 1): lowest latency for live streaming.
    fast,
    /// Balanced LZ77 deflate (zlib level 3): smaller frames on slow links.
    balanced,
    /// Uncompressed RFC 1950 stored zlib blocks (deterministic baseline).
    stored,
};

pub const Error = error{
    InvalidDimensions,
    InputTooSmall,
    BufferTooSmall,
    OutOfMemory,
    WriteFailed,
};

pub fn gray4RowBytes(width: u16) usize {
    return (@as(usize, width) + 1) / 2;
}

pub fn encodeGray4PngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    packed_gray4: []const u8,
) Error![]u8 {
    return encodeGray4PngAllocWithCompression(allocator, width, height, packed_gray4, .fast);
}

pub fn encodeGray4PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    packed_gray4: []const u8,
    compression: Compression,
) Error![]u8 {
    return encodeRawPngAlloc(allocator, width, height, 4, 0, gray4RowBytes(width), packed_gray4, compression);
}

pub fn encodeGray4PngInto(
    allocator: std.mem.Allocator,
    out_buf: []u8,
    width: u16,
    height: u16,
    packed_gray4: []const u8,
    compression: Compression,
) Error![]u8 {
    const encoded = try encodeGray4PngAllocWithCompression(allocator, width, height, packed_gray4, compression);
    defer allocator.free(encoded);
    if (encoded.len > out_buf.len) return Error.BufferTooSmall;
    @memcpy(out_buf[0..encoded.len], encoded);
    return out_buf[0..encoded.len];
}

pub fn encodeGray8PngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    gray8: []const u8,
) Error![]u8 {
    return encodeGray8PngAllocWithCompression(allocator, width, height, gray8, .fast);
}

pub fn encodeGray8PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    gray8: []const u8,
    compression: Compression,
) Error![]u8 {
    return encodeRawPngAlloc(allocator, width, height, 8, 0, @as(usize, width), gray8, compression);
}

pub fn encodeRgb565PngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    rgb565_le: []const u8,
) Error![]u8 {
    return encodeRgb565PngAllocWithCompression(allocator, width, height, rgb565_le, .fast);
}

pub fn encodeRgb565PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    rgb565_le: []const u8,
    compression: Compression,
) Error![]u8 {
    if (width == 0 or height == 0) return Error.InvalidDimensions;
    const pixels = @as(usize, width) * @as(usize, height);
    if (rgb565_le.len < pixels * 2) return Error.InputTooSmall;
    const rgb24 = try allocator.alloc(u8, pixels * 3);
    defer allocator.free(rgb24);
    for (0..pixels) |i| {
        const px = std.mem.readInt(u16, rgb565_le[i * 2 ..][0..2], .little);
        const r5: u8 = @intCast((px >> 11) & 0x1F);
        const g6: u8 = @intCast((px >> 5) & 0x3F);
        const b5: u8 = @intCast(px & 0x1F);
        rgb24[i * 3 + 0] = (r5 << 3) | (r5 >> 2);
        rgb24[i * 3 + 1] = (g6 << 2) | (g6 >> 4);
        rgb24[i * 3 + 2] = (b5 << 3) | (b5 >> 2);
    }
    return encodeRawPngAlloc(allocator, width, height, 8, 2, @as(usize, width) * 3, rgb24, compression);
}

pub fn encodeRgba8888PngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    rgba: []const u8,
) Error![]u8 {
    return encodeRgba8888PngAllocWithCompression(allocator, width, height, rgba, .fast);
}

pub fn encodeRgba8888PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    rgba: []const u8,
    compression: Compression,
) Error![]u8 {
    return encodeRawPngAlloc(allocator, width, height, 8, 6, @as(usize, width) * 4, rgba, compression);
}

/// Encode GLCDC `0xAARRGGBB` / `0x00RRGGBB` `u32` pixels as an opaque 24-bit RGB PNG.
pub fn encodeXrgb8888PngAllocWithCompression(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    xrgb: []const u32,
    compression: Compression,
) Error![]u8 {
    if (width == 0 or height == 0) return Error.InvalidDimensions;
    const pixels = @as(usize, width) * @as(usize, height);
    if (xrgb.len < pixels) return Error.InputTooSmall;
    const rgb24 = try allocator.alloc(u8, pixels * 3);
    defer allocator.free(rgb24);
    for (0..pixels) |i| {
        const px = xrgb[i];
        rgb24[i * 3 + 0] = @truncate(px >> 16);
        rgb24[i * 3 + 1] = @truncate(px >> 8);
        rgb24[i * 3 + 2] = @truncate(px);
    }
    return encodeRawPngAlloc(allocator, width, height, 8, 2, @as(usize, width) * 3, rgb24, compression);
}

fn encodeRawPngAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    bit_depth: u8,
    color_type: u8,
    row_bytes: usize,
    pixels: []const u8,
    compression: Compression,
) Error![]u8 {
    if (width == 0 or height == 0 or row_bytes == 0) return Error.InvalidDimensions;
    const need_bytes = row_bytes * @as(usize, height);
    if (pixels.len < need_bytes) return Error.InputTooSmall;

    const idat = try compressScanlinesZlib(allocator, row_bytes, height, pixels[0..need_bytes], compression);
    defer allocator.free(idat);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(allocator);
    try png.ensureTotalCapacity(allocator, 8 + 25 + 12 + idat.len + 12);

    try png.appendSlice(allocator, &png_signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(&png, allocator, "IHDR", &ihdr);
    try appendPngChunk(&png, allocator, "IDAT", idat);
    try appendPngChunk(&png, allocator, "IEND", &.{});
    return png.toOwnedSlice(allocator);
}

fn appendPngChunk(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    chunk_type: *const [4]u8,
    data: []const u8,
) Error!void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len_be);
    try out.appendSlice(allocator, chunk_type);
    try out.appendSlice(allocator, data);

    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(allocator, &crc_be);
}

fn compressScanlinesZlib(
    allocator: std.mem.Allocator,
    row_bytes: usize,
    height: u16,
    pixels: []const u8,
    compression: Compression,
) Error![]u8 {
    if (compression == .stored) return buildStoredZlibScanlines(allocator, row_bytes, height, pixels);
    return compressDeflateScanlines(allocator, row_bytes, height, pixels, compression);
}

fn compressDeflateScanlines(
    allocator: std.mem.Allocator,
    row_bytes: usize,
    height: u16,
    pixels: []const u8,
    compression: Compression,
) Error![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, 4096);
    errdefer out.deinit();

    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);

    const opt: std.compress.flate.Compress.Options = switch (compression) {
        .fast => .level_1,
        .balanced => .level_3,
        .stored => unreachable,
    };
    var comp = std.compress.flate.Compress.init(&out.writer, window, .zlib, opt) catch return Error.WriteFailed;

    for (0..height) |y| {
        const row = pixels[y * row_bytes .. (y + 1) * row_bytes];
        comp.writer.writeByte(0) catch return Error.WriteFailed;
        comp.writer.writeAll(row) catch return Error.WriteFailed;
    }
    comp.finish() catch return Error.WriteFailed;
    return out.toOwnedSlice();
}

fn buildStoredZlibScanlines(
    allocator: std.mem.Allocator,
    row_bytes: usize,
    height: u16,
    pixels: []const u8,
) Error![]u8 {
    const raw_len = (row_bytes + 1) * @as(usize, height);
    const raw = try allocator.alloc(u8, raw_len);
    defer allocator.free(raw);

    for (0..height) |y| {
        const dst_off = y * (row_bytes + 1);
        raw[dst_off] = 0;
        @memcpy(raw[dst_off + 1 .. dst_off + 1 + row_bytes], pixels[y * row_bytes .. (y + 1) * row_bytes]);
    }

    const max_block: usize = 65_535;
    const block_count = if (raw.len == 0) 1 else (raw.len + max_block - 1) / max_block;
    var zlib: std.ArrayList(u8) = .empty;
    errdefer zlib.deinit(allocator);
    try zlib.ensureTotalCapacity(allocator, 2 + raw.len + block_count * 5 + 4);
    try zlib.appendSlice(allocator, &.{ 0x78, 0x01 });

    var pos: usize = 0;
    while (pos < raw.len) {
        const chunk_len = @min(max_block, raw.len - pos);
        const is_final: u8 = if (pos + chunk_len == raw.len) 1 else 0;
        const len16: u16 = @intCast(chunk_len);
        try zlib.append(allocator, is_final);
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], len16, .little);
        std.mem.writeInt(u16, hdr[2..4], ~len16, .little);
        try zlib.appendSlice(allocator, &hdr);
        try zlib.appendSlice(allocator, raw[pos .. pos + chunk_len]);
        pos += chunk_len;
    }

    var adler: std.hash.Adler32 = .{};
    adler.update(raw);
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler.adler, .big);
    try zlib.appendSlice(allocator, &adler_be);
    return zlib.toOwnedSlice(allocator);
}

test "png encodes gray4, gray8, RGB565, RGBA8888, and XRGB8888 with valid IHDR and zlib round-trip" {
    const gpa = std.testing.allocator;

    // 1. Gray4 across all compression modes
    const g4 = [_]u8{ 0x0F, 0x3C, 0x78, 0xA5 };
    inline for (.{ Compression.fast, Compression.balanced, Compression.stored }) |mode| {
        const png = try encodeGray4PngAllocWithCompression(gpa, 4, 2, &g4, mode);
        defer gpa.free(png);
        try std.testing.expectEqualSlices(u8, &png_signature, png[0..8]);
        try std.testing.expectEqual(@as(u8, 4), png[24]);
        try std.testing.expectEqual(@as(u8, 0), png[25]);
        const idat_len = std.mem.readInt(u32, png[33..37], .big);
        var reader: std.Io.Reader = .fixed(png[41 .. 41 + idat_len]);
        const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(win);
        var decomp = std.compress.flate.Decompress.init(&reader, .zlib, win);
        var out: [6]u8 = undefined;
        try decomp.reader.readSliceAll(&out);
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x0F, 0x3C, 0x00, 0x78, 0xA5 }, &out);
    }

    // 2. Gray8
    const g8 = [_]u8{ 0x00, 0x55, 0xAA, 0xFF };
    const png8 = try encodeGray8PngAlloc(gpa, 2, 2, &g8);
    defer gpa.free(png8);
    try std.testing.expectEqual(@as(u8, 8), png8[24]);
    try std.testing.expectEqual(@as(u8, 0), png8[25]);

    // 3. RGB565 (pure red 0xF800, pure green 0x07E0, pure blue 0x001F, white 0xFFFF)
    var rgb565: [8]u8 = undefined;
    std.mem.writeInt(u16, rgb565[0..2], 0xF800, .little);
    std.mem.writeInt(u16, rgb565[2..4], 0x07E0, .little);
    std.mem.writeInt(u16, rgb565[4..6], 0x001F, .little);
    std.mem.writeInt(u16, rgb565[6..8], 0xFFFF, .little);
    const png565 = try encodeRgb565PngAlloc(gpa, 2, 2, &rgb565);
    defer gpa.free(png565);
    try std.testing.expectEqual(@as(u8, 8), png565[24]);
    try std.testing.expectEqual(@as(u8, 2), png565[25]);
    const idat565_len = std.mem.readInt(u32, png565[33..37], .big);
    var r565: std.Io.Reader = .fixed(png565[41 .. 41 + idat565_len]);
    const win565 = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(win565);
    var d565 = std.compress.flate.Decompress.init(&r565, .zlib, win565);
    var out565: [14]u8 = undefined;
    try d565.reader.readSliceAll(&out565);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255 },
        &out565,
    );

    // 4. RGBA8888 & XRGB8888
    const rgba = [_]u8{ 0x11, 0x22, 0x33, 0xFF, 0x44, 0x55, 0x66, 0x80 };
    const png_rgba = try encodeRgba8888PngAlloc(gpa, 2, 1, &rgba);
    defer gpa.free(png_rgba);
    try std.testing.expectEqual(@as(u8, 8), png_rgba[24]);
    try std.testing.expectEqual(@as(u8, 6), png_rgba[25]);

    const xrgb = [_]u32{ 0x00112233, 0xFF445566 };
    const png_xrgb = try encodeXrgb8888PngAllocWithCompression(gpa, 2, 1, &xrgb, .stored);
    defer gpa.free(png_xrgb);
    try std.testing.expectEqual(@as(u8, 8), png_xrgb[24]);
    try std.testing.expectEqual(@as(u8, 2), png_xrgb[25]);
}
