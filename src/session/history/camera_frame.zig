//! The body of a `camera_frame` boundary record: one frame the CEU captured,
//! as the bytes the firmware's buffer got, with the geometry the CEU asked
//! for and the sensor's pixel format at that capture.
//!
//! Layout, little-endian:
//!   u32 width    bytes per line
//!   u32 lines
//!   u8  format
//!   u8  flags    bit 0: the payload is zlib-deflated
//!   u32 raw_len  the pixel bytes after inflating (width * lines)
//!   u32 len      the payload's bytes
//!   payload
//!   u32 crc      CRC-32C over every byte above
//!
//! A reader that finds the CRC wrong or a length that lies refuses the
//! record: replay feeding the guest altered pixels would diverge silently.
const std = @import("std");

const flate = std.compress.flate;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const Error = error{ Truncated, BadValue, BadCrc };

/// The OV5640 output format the capture ran in.
pub const Format = enum(u8) { yuv422 = 0, rgb565 = 1, _ };

pub const Flags = struct {
    const deflated: u8 = 1;
    pub const known: u8 = deflated;
};

/// What a frame is, apart from its pixels.
pub const Meta = struct {
    width: u32,
    lines: u32,
    format: Format,
};

/// Frames at or under this size are stored as they are.
const compress_over: usize = 1024;

const fixed_len: usize = 4 + 4 + 1 + 1 + 4 + 4;
const crc_len: usize = 4;

/// Appends the record for `pixels` (width * lines bytes) to `writer`. The
/// pixels are deflated when that makes the record smaller.
pub fn encode(allocator: std.mem.Allocator, writer: *std.Io.Writer, meta: Meta, pixels: []const u8) !void {
    if (@as(u64, meta.width) * meta.lines != pixels.len) return Error.BadValue;
    var deflated: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer deflated.deinit();
    var payload: []const u8 = pixels;
    var flags: u8 = 0;
    if (pixels.len > compress_over) {
        const window = try allocator.alloc(u8, flate.max_window_len);
        defer allocator.free(window);
        var deflater = try flate.Compress.init(&deflated.writer, window, .zlib, .default);
        try deflater.writer.writeAll(pixels);
        try deflater.finish();
        if (deflated.written().len < pixels.len) {
            payload = deflated.written();
            flags = Flags.deflated;
        }
    }
    var head: [fixed_len]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], meta.width, .little);
    std.mem.writeInt(u32, head[4..8], meta.lines, .little);
    head[8] = @backingInt(meta.format);
    head[9] = flags;
    std.mem.writeInt(u32, head[10..14], @intCast(pixels.len), .little);
    std.mem.writeInt(u32, head[14..18], @intCast(payload.len), .little);
    var crc = Crc32c.init();
    crc.update(&head);
    crc.update(payload);
    try writer.writeAll(&head);
    try writer.writeAll(payload);
    try writer.writeInt(u32, crc.final(), .little);
}

/// Checks `body` and returns its geometry; the pixels are appended to `out`
/// (cleared first), inflated when the record carries them deflated.
pub fn decode(allocator: std.mem.Allocator, body: []const u8, out: *std.ArrayList(u8)) !Meta {
    if (body.len < fixed_len + crc_len) return Error.Truncated;
    const payload_len = std.mem.readInt(u32, body[14..18], .little);
    if (body.len - fixed_len - crc_len != payload_len) return Error.Truncated;
    const covered = body[0 .. body.len - crc_len];
    if (Crc32c.hash(covered) != std.mem.readInt(u32, body[body.len - crc_len ..][0..4], .little)) return Error.BadCrc;
    const meta: Meta = .{
        .width = std.mem.readInt(u32, body[0..4], .little),
        .lines = std.mem.readInt(u32, body[4..8], .little),
        .format = @fromBackingInt(@intCast(body[8])),
    };
    const flags = body[9];
    const raw_len = std.mem.readInt(u32, body[10..14], .little);
    if (flags & ~Flags.known != 0) return Error.BadValue;
    if (@as(u64, meta.width) * meta.lines != raw_len) return Error.BadValue;
    const payload = body[fixed_len..][0..payload_len];
    if (flags & Flags.deflated == 0 and payload.len != raw_len) return Error.BadValue;
    out.clearRetainingCapacity();
    try out.resize(allocator, raw_len);
    if (flags & Flags.deflated == 0) {
        @memcpy(out.items, payload);
        return meta;
    }
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var input: std.Io.Reader = .fixed(payload);
    var inflater: flate.Decompress = .init(&input, .zlib, window);
    inflater.reader.readSliceAll(out.items) catch return Error.BadValue;
    return meta;
}

const test_self = @This();

const codec = test_self;

fn encoded(gpa: std.mem.Allocator, meta: codec.Meta, pixels: []const u8) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try codec.encode(gpa, &out.writer, meta, pixels);
    return out.toArrayList();
}

test "a small frame round-trips raw" {
    const gpa = std.testing.allocator;
    const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var body = try encoded(gpa, .{ .width = 4, .lines = 2, .format = .rgb565 }, &pixels);
    defer body.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), body.items[9]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const meta = try codec.decode(gpa, body.items, &out);
    try std.testing.expectEqual(@as(u32, 4), meta.width);
    try std.testing.expectEqual(@as(u32, 2), meta.lines);
    try std.testing.expectEqual(codec.Format.rgb565, meta.format);
    try std.testing.expectEqualSlices(u8, &pixels, out.items);
}

test "a large flat frame is deflated and round-trips" {
    const gpa = std.testing.allocator;
    var pixels: [4096]u8 = undefined;
    for (&pixels, 0..) |*byte, i| {
        byte.* = @truncate(i / 64);
    }
    var body = try encoded(gpa, .{ .width = 64, .lines = 64, .format = .yuv422 }, &pixels);
    defer body.deinit(gpa);
    try std.testing.expectEqual(codec.Flags.deflated, body.items[9]);
    try std.testing.expect(body.items.len < pixels.len);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const meta = try codec.decode(gpa, body.items, &out);
    try std.testing.expectEqual(codec.Format.yuv422, meta.format);
    try std.testing.expectEqualSlices(u8, &pixels, out.items);
}

test "a corrupt byte fails the CRC, in either encoding" {
    const gpa = std.testing.allocator;
    var flat: [4096]u8 = undefined;
    for (&flat, 0..) |*byte, i| {
        byte.* = @truncate(i / 64);
    }
    const small = [_]u8{ 9, 8, 7, 6 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const cases = [_]struct { w: u32, l: u32, pixels: []const u8 }{
        .{ .w = 64, .l = 64, .pixels = &flat },
        .{ .w = 2, .l = 2, .pixels = &small },
    };
    for (cases) |case| {
        var body = try encoded(gpa, .{ .width = case.w, .lines = case.l, .format = .yuv422 }, case.pixels);
        defer body.deinit(gpa);
        for ([_]usize{ 0, 9, 20, body.items.len - 5, body.items.len - 1 }) |at| {
            body.items[at] ^= 0x40;
            try std.testing.expectError(codec.Error.BadCrc, codec.decode(gpa, body.items, &out));
            body.items[at] ^= 0x40;
        }
        _ = try codec.decode(gpa, body.items, &out);
    }
}

test "a short body and a wrong geometry are refused" {
    const gpa = std.testing.allocator;
    const pixels = [_]u8{ 1, 2, 3, 4 };
    var body = try encoded(gpa, .{ .width = 2, .lines = 2, .format = .yuv422 }, &pixels);
    defer body.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try std.testing.expectError(codec.Error.Truncated, codec.decode(gpa, body.items[0..10], &out));
    try std.testing.expectError(codec.Error.Truncated, codec.decode(gpa, body.items[0 .. body.items.len - 1], &out));
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try std.testing.expectError(
        codec.Error.BadValue,
        codec.encode(gpa, &sink.writer, .{ .width = 3, .lines = 2, .format = .yuv422 }, &pixels),
    );
}
