//! PNG: 8-bit greyscale, grey+alpha, RGB, RGBA and palette pictures,
//! non-interlaced, decoded into the camera converter's RGB frame. Alpha is
//! dropped. Every chunk's CRC is checked; IDAT data is inflated with the
//! standard library's zlib and the five scanline filters are undone in place.
const std = @import("std");

const decoded = @import("decoded_image.zig");

const Image = decoded.Image;
const Error = decoded.DecodeError;

pub const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

pub fn claims(bytes: []const u8) bool {
    return bytes.len >= signature.len and std.mem.eql(u8, bytes[0..signature.len], &signature);
}

/// The colour types this decoder takes, by their PNG code.
pub const Colour = enum(u8) { grey = 0, rgb = 2, palette = 3, grey_alpha = 4, rgba = 6 };

const Header = struct {
    width: u32,
    height: u32,
    colour: Colour,

    fn channels(self: Header) usize {
        return switch (self.colour) {
            .grey, .palette => 1,
            .grey_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }

    fn rowBytes(self: Header) usize {
        return @as(usize, self.width) * self.channels();
    }
};

/// What the chunk walk gathered: the header, the palette and every IDAT
/// payload joined in order.
const Parts = struct {
    header: Header,
    palette: [256]decoded.Rgb = undefined,
    palette_len: usize = 0,
    data: std.ArrayListUnmanaged(u8) = .empty,
};

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (!claims(bytes)) return error.BadHeader;
    var parts = try walk(allocator, bytes);
    defer parts.data.deinit(allocator);
    const header = parts.header;
    if (header.colour == .palette and parts.palette_len == 0) return error.BadHeader;
    var image = try Image.alloc(allocator, header.width, header.height);
    errdefer image.deinit(allocator);
    const stride = header.rowBytes() + 1;
    const raw = try allocator.alloc(u8, stride * header.height);
    defer allocator.free(raw);
    try inflate(allocator, parts.data.items, raw);
    try unfilter(raw, header);
    try pixels(image, raw, &parts);
    return image;
}

fn walk(allocator: std.mem.Allocator, bytes: []const u8) Error!Parts {
    var at: usize = signature.len;
    var parts: Parts = .{ .header = try readHeader(bytes, &at) };
    errdefer parts.data.deinit(allocator);
    while (true) {
        const chunk = try nextChunk(bytes, &at);
        if (std.mem.eql(u8, chunk.kind, "IEND")) return parts;
        if (std.mem.eql(u8, chunk.kind, "IDAT")) {
            try parts.data.appendSlice(allocator, chunk.data);
        } else if (std.mem.eql(u8, chunk.kind, "PLTE")) {
            if (chunk.data.len % 3 != 0 or chunk.data.len > 768 or chunk.data.len == 0) return error.BadHeader;
            parts.palette_len = chunk.data.len / 3;
            for (parts.palette[0..parts.palette_len], 0..) |*entry, index| {
                entry.* = chunk.data[index * 3 ..][0..3].*;
            }
        }
    }
}

fn readHeader(bytes: []const u8, at: *usize) Error!Header {
    const chunk = try nextChunk(bytes, at);
    if (!std.mem.eql(u8, chunk.kind, "IHDR") or chunk.data.len != 13) return error.BadHeader;
    const data = chunk.data;
    const depth = data[8];
    const colour = std.enums.fromInt(Colour, data[9]) orelse return error.Unsupported;
    if (data[10] != 0 or data[11] != 0) return error.BadHeader;
    if (data[12] == 1) return error.Interlaced;
    if (data[12] != 0) return error.BadHeader;
    if (depth != 8) return error.Unsupported;
    const width = std.mem.readInt(u32, data[0..4], .big);
    const height = std.mem.readInt(u32, data[4..8], .big);
    if (width == 0 or height == 0) return error.BadHeader;
    if (@as(u64, width) * height > decoded.max_pixels) return error.TooLarge;
    return .{ .width = width, .height = height, .colour = colour };
}

const Chunk = struct { kind: []const u8, data: []const u8 };

fn nextChunk(bytes: []const u8, at: *usize) Error!Chunk {
    if (bytes.len - at.* < 12) return error.Truncated;
    const len: usize = std.mem.readInt(u32, bytes[at.*..][0..4], .big);
    if (bytes.len - at.* - 12 < len) return error.Truncated;
    const body = bytes[at.* + 4 ..][0 .. 4 + len];
    const crc = std.mem.readInt(u32, bytes[at.* + 8 + len ..][0..4], .big);
    if (std.hash.Crc32.hash(body) != crc) return error.BadCrc;
    at.* += 12 + len;
    return .{ .kind = body[0..4], .data = body[4..] };
}

/// The window lives on the heap: 64 KiB is too much for a camera worker's
/// stack, and it only lives for one decode.
fn inflate(allocator: std.mem.Allocator, data: []const u8, raw: []u8) Error!void {
    const flate = std.compress.flate;
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var input: std.Io.Reader = .fixed(data);
    var inflater: flate.Decompress = .init(&input, .zlib, window);
    inflater.reader.readSliceAll(raw) catch |err| return switch (err) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => error.Corrupt,
    };
}

/// Undo each row's filter in place. A row's "previous" bytes are the row
/// above after its own filter was undone, which in-place order gives us.
fn unfilter(raw: []u8, header: Header) Error!void {
    const bpp = header.channels();
    const len = header.rowBytes();
    const stride = len + 1;
    var row: usize = 0;
    while (row < header.height) : (row += 1) {
        const line = raw[row * stride + 1 ..][0..len];
        const above: ?[]const u8 = if (row == 0) null else raw[(row - 1) * stride + 1 ..][0..len];
        try unfilterRow(line, above, raw[row * stride], bpp);
    }
}

fn unfilterRow(line: []u8, above: ?[]const u8, kind: u8, bpp: usize) Error!void {
    for (line, 0..) |*byte, index| {
        const a: u8 = if (index >= bpp) line[index - bpp] else 0;
        const b: u8 = if (above) |up| up[index] else 0;
        const c: u8 = if (above != null and index >= bpp) above.?[index - bpp] else 0;
        byte.* +%= switch (kind) {
            0 => 0,
            1 => a,
            2 => b,
            3 => @intCast((@as(u16, a) + b) / 2),
            4 => fixture.paeth(a, b, c),
            else => return error.Corrupt,
        };
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn pixels(image: Image, raw: []const u8, parts: *const Parts) Error!void {
    const header = parts.header;
    const channels = header.channels();
    const stride = header.rowBytes() + 1;
    for (0..@as(usize, image.width) * image.height) |index| {
        const row = index / header.width;
        const column = index % header.width;
        const s = raw[row * stride + 1 + column * channels ..][0..channels];
        image.set(index, switch (header.colour) {
            .grey, .grey_alpha => .{ s[0], s[0], s[0] },
            .rgb, .rgba => s[0..3].*,
            .palette => if (s[0] < parts.palette_len) parts.palette[s[0]] else return error.BadHeader,
        });
    }
}

const fixture = struct {
    pub const Spec = struct {
        width: u32,
        height: u32,
        colour: u8,
        pixels: []const u8,
        filters: []const u8,
        palette: ?[]const u8 = null,
        depth: u8 = 8,
        interlace: u8 = 0,
        split_idat: bool = false,
        /// Leave the IDAT empty, for refusals that must fire before inflating.
        no_data: bool = false,
    };

    fn channels(colour: u8) usize {
        return switch (colour) {
            2 => 3,
            4 => 2,
            6 => 4,
            else => 1,
        };
    }

    pub fn build(allocator: std.mem.Allocator, spec: Spec) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' });
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], spec.width, .big);
        std.mem.writeInt(u32, ihdr[4..8], spec.height, .big);
        ihdr[8..13].* = .{ spec.depth, spec.colour, 0, 0, spec.interlace };
        try chunk(allocator, &out, "IHDR", &ihdr);
        if (spec.palette) |palette| try chunk(allocator, &out, "PLTE", palette);
        const data = try compressed(allocator, spec);
        defer allocator.free(data);
        if (spec.split_idat and data.len > 2) {
            try chunk(allocator, &out, "IDAT", data[0 .. data.len / 2]);
            try chunk(allocator, &out, "IDAT", data[data.len / 2 ..]);
        } else {
            try chunk(allocator, &out, "IDAT", data);
        }
        try chunk(allocator, &out, "IEND", "");
        return out.toOwnedSlice(allocator);
    }

    fn chunk(allocator: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @intCast(data.len), .big);
        try out.appendSlice(allocator, &word);
        const start = out.items.len;
        try out.appendSlice(allocator, kind);
        try out.appendSlice(allocator, data);
        std.mem.writeInt(u32, &word, std.hash.Crc32.hash(out.items[start..]), .big);
        try out.appendSlice(allocator, &word);
    }

    fn compressed(allocator: std.mem.Allocator, spec: Spec) ![]u8 {
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);
        if (!spec.no_data) try filtered(allocator, &raw, spec);
        // Compress.init needs a few bytes of output buffer up front.
        var out: std.Io.Writer.Allocating = try .initCapacity(allocator, 64);
        errdefer out.deinit();
        const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
        defer allocator.free(window);
        var deflater = try std.compress.flate.Compress.init(&out.writer, window, .zlib, .default);
        try deflater.writer.writeAll(raw.items);
        try deflater.finish();
        return out.toOwnedSlice();
    }

    fn filterByte(spec: Spec, kind: u8, row: usize, index: usize, bpp: usize, len: usize) u8 {
        const line = spec.pixels[row * len ..][0..len];
        const a: u8 = if (index >= bpp) line[index - bpp] else 0;
        const b: u8 = if (row > 0) spec.pixels[(row - 1) * len + index] else 0;
        const c: u8 = if (row > 0 and index >= bpp) spec.pixels[(row - 1) * len + index - bpp] else 0;
        const predicted: u8 = switch (kind) {
            1 => a,
            2 => b,
            3 => @intCast((@as(u16, a) + b) / 2),
            4 => fixture.paeth(a, b, c),
            else => 0,
        };
        return line[index] -% predicted;
    }

    fn filtered(allocator: std.mem.Allocator, raw: *std.ArrayList(u8), spec: Spec) !void {
        const bpp = channels(spec.colour);
        const len = @as(usize, spec.width) * bpp;
        for (spec.filters, 0..) |kind, row| {
            try raw.append(allocator, kind);
            for (0..len) |index| {
                try raw.append(allocator, filterByte(spec, kind, row, index, bpp, len));
            }
        }
    }

    fn paeth(a: u8, b: u8, c: u8) u8 {
        const p: i16 = @as(i16, a) + b - c;
        const pa = @abs(p - a);
        const pb = @abs(p - b);
        const pc = @abs(p - c);
        return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
    }
};

/// A 2x2 RGB picture (red, green / blue, white) written by Python's zlib,
/// so the inflate and chunk walk are checked against another encoder.
const foreign = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x02, 0x00, 0x00, 0x00, 0xFD, 0xD4, 0x9A,
    0x73, 0x00, 0x00, 0x00, 0x12, 0x49, 0x44, 0x41, 0x54, 0x78, 0xDA, 0x63, 0xF8, 0xCF, 0xC0, 0xC0,
    0x00, 0xC2, 0x0C, 0xFF, 0x81, 0x00, 0x00, 0x1F, 0xEE, 0x05, 0xFB, 0xF1, 0xAB, 0xBA, 0x77, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
};

/// A 3x3 RGB picture whose bytes differ row to row and column to column,
/// so every filter's predictor actually contributes.
const rgb_rows = [_]u8{
    10,  200, 30,  250, 5,  60,  128, 128, 0,
    90,  15,  255, 33,  77, 140, 0,   1,   2,
    255, 254, 253, 60,  70, 80,  199, 3,   47,
};

fn expectRgb(image: decoded.Image, samples: []const u8, step: usize) !void {
    for (0..image.pixels.len / 3) |index| {
        const s = samples[index * step ..];
        try std.testing.expectEqual([3]u8{ s[0], s[1], s[2] }, image.get(index));
    }
}

test "a PNG from another encoder decodes pixel for pixel" {
    const image = try decode(std.testing.allocator, &foreign);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try expectRgb(image, &.{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 }, 3);
}

test "each scanline filter, alone and mixed, undoes to the same RGB picture" {
    const plans = [_][3]u8{
        .{ 0, 0, 0 },
        .{ 1, 1, 1 },
        .{ 2, 2, 2 },
        .{ 3, 3, 3 },
        .{ 4, 4, 4 },
        .{ 4, 1, 3 },
        .{ 2, 3, 4 },
    };
    for (plans) |plan| {
        const bytes = try fixture.build(
            std.testing.allocator,
            .{
                .width = 3,
                .height = 3,
                .colour = 2,
                .pixels = &rgb_rows,
                .filters = &plan,
            },
        );
        defer std.testing.allocator.free(bytes);
        const image = try decode(std.testing.allocator, bytes);
        defer image.deinit(std.testing.allocator);
        try expectRgb(image, &rgb_rows, 3);
    }
}

test "greyscale and grey+alpha spread the grey level over r, g and b" {
    const grey = [_]u8{ 0, 64, 128, 255 };
    const bytes = try fixture.build(
        std.testing.allocator,
        .{
            .width = 2,
            .height = 2,
            .colour = 0,
            .pixels = &grey,
            .filters = &.{ 4, 2 },
        },
    );
    defer std.testing.allocator.free(bytes);
    const image = try decode(std.testing.allocator, bytes);
    defer image.deinit(std.testing.allocator);
    for (grey, 0..) |level, index| {
        try std.testing.expectEqual([3]u8{ level, level, level }, image.get(index));
    }

    const pairs = [_]u8{ 7, 0, 99, 255, 180, 1, 33, 128 };
    const ga = try fixture.build(
        std.testing.allocator,
        .{
            .width = 2,
            .height = 2,
            .colour = 4,
            .pixels = &pairs,
            .filters = &.{ 1, 3 },
        },
    );
    defer std.testing.allocator.free(ga);
    const second = try decode(std.testing.allocator, ga);
    defer second.deinit(std.testing.allocator);
    for (0..second.pixels.len / 3) |index| {
        const level = pairs[index * 2];
        try std.testing.expectEqual([3]u8{ level, level, level }, second.get(index));
    }
}

test "RGBA drops alpha and keeps the colour" {
    const rgba = [_]u8{ 1, 2, 3, 0, 250, 251, 252, 255, 9, 8, 7, 128, 40, 50, 60, 1 };
    const bytes = try fixture.build(
        std.testing.allocator,
        .{
            .width = 2,
            .height = 2,
            .colour = 6,
            .pixels = &rgba,
            .filters = &.{ 4, 4 },
        },
    );
    defer std.testing.allocator.free(bytes);
    const image = try decode(std.testing.allocator, bytes);
    defer image.deinit(std.testing.allocator);
    try expectRgb(image, &rgba, 4);
}

test "palette pictures look each index up in PLTE" {
    const palette = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    const indices = [_]u8{ 2, 0, 1, 2 };
    const bytes = try fixture.build(
        std.testing.allocator,
        .{
            .width = 2,
            .height = 2,
            .colour = 3,
            .pixels = &indices,
            .filters = &.{ 0, 2 },
            .palette = &palette,
        },
    );
    defer std.testing.allocator.free(bytes);
    const image = try decode(std.testing.allocator, bytes);
    defer image.deinit(std.testing.allocator);
    try expectRgb(image, &.{ 0, 0, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255 }, 3);
}

test "IDAT data split across chunks is joined before inflating" {
    const bytes = try fixture.build(
        std.testing.allocator,
        .{
            .width = 3,
            .height = 3,
            .colour = 2,
            .pixels = &rgb_rows,
            .filters = &.{ 1, 2, 4 },
            .split_idat = true,
        },
    );
    defer std.testing.allocator.free(bytes);
    const image = try decode(std.testing.allocator, bytes);
    defer image.deinit(std.testing.allocator);
    try expectRgb(image, &rgb_rows, 3);
}

test "refusals are named" {
    try std.testing.expectError(error.BadHeader, decode(std.testing.allocator, "P6 1 1 255\n"));
    try std.testing.expectError(error.Truncated, decode(std.testing.allocator, foreign[0 .. foreign.len - 20]));

    var flipped = foreign;
    flipped[40] ^= 0xFF; // inside the IDAT payload, so its CRC no longer holds
    try std.testing.expectError(error.BadCrc, decode(std.testing.allocator, &flipped));

    const cases = [_]struct { spec: fixture.Spec, err: anyerror }{
        .{
            .spec = .{
                .width = 1,
                .height = 1,
                .colour = 2,
                .pixels = &.{ 1, 2, 3 },
                .filters = &.{0},
                .interlace = 1,
            },
            .err = error.Interlaced,
        },
        .{
            .spec = .{
                .width = 1,
                .height = 1,
                .colour = 2,
                .pixels = &.{ 1, 2, 3 },
                .filters = &.{0},
                .depth = 16,
            },
            .err = error.Unsupported,
        },
        .{
            .spec = .{
                .width = 1,
                .height = 1,
                .colour = 1,
                .pixels = &.{1},
                .filters = &.{0},
            },
            .err = error.Unsupported,
        },
        .{
            .spec = .{
                .width = 1,
                .height = 1,
                .colour = 2,
                .pixels = &.{ 1, 2, 3 },
                .filters = &.{7},
            },
            .err = error.Corrupt,
        },
        .{
            .spec = .{
                .width = 1,
                .height = 1,
                .colour = 3,
                .pixels = &.{0},
                .filters = &.{0},
            },
            .err = error.BadHeader,
        },
        .{
            .spec = .{
                .width = 1,
                .height = 1,
                .colour = 3,
                .pixels = &.{5},
                .filters = &.{0},
                .palette = &.{ 1, 2, 3 },
            },
            .err = error.BadHeader,
        },
        .{
            .spec = .{
                .width = 0,
                .height = 1,
                .colour = 2,
                .pixels = &.{},
                .filters = &.{0},
            },
            .err = error.BadHeader,
        },
        .{
            .spec = .{
                .width = 5000,
                .height = 5000,
                .colour = 0,
                .pixels = &.{},
                .filters = &.{},
                .no_data = true,
            },
            .err = error.TooLarge,
        },
    };
    for (cases) |case| {
        const bytes = try fixture.build(std.testing.allocator, case.spec);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(case.err, decode(std.testing.allocator, bytes));
    }
}

test "paeth picks the nearest of left, up and up-left" {
    try std.testing.expectEqual(@as(u8, 10), paeth(10, 20, 20));
    try std.testing.expectEqual(@as(u8, 20), paeth(10, 20, 10));
    try std.testing.expectEqual(@as(u8, 150), paeth(200, 100, 150));
}

test "png_decode rejects oversized or zero-dimension IHDR before reading IDAT chunks" {
    var huge = try fixture.build(std.testing.allocator, .{
        .width = 5000,
        .height = 5000,
        .colour = 2,
        .pixels = &.{},
        .filters = &.{},
        .no_data = true,
    });
    defer std.testing.allocator.free(huge);
    // Truncate right after IHDR to prove TooLarge fires before walking IDAT/IEND.
    try std.testing.expectError(error.TooLarge, decode(std.testing.allocator, huge[0 .. 8 + 12 + 13]));

    var zero = try fixture.build(std.testing.allocator, .{
        .width = 0,
        .height = 10,
        .colour = 2,
        .pixels = &.{},
        .filters = &.{},
        .no_data = true,
    });
    defer std.testing.allocator.free(zero);
    try std.testing.expectError(error.BadHeader, decode(std.testing.allocator, zero[0 .. 8 + 12 + 13]));
}
