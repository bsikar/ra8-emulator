//! PPM (Netpbm portable pixmap): P6 binary and P3 text, one sample per
//! byte (maxval up to 255). Samples are rescaled to 0..255 when maxval is
//! smaller. Header fields are separated by whitespace and `#` comments run
//! to the end of the line, as the Netpbm spec says.
const std = @import("std");

const decoded = @import("decoded_image.zig");

const Image = decoded.Image;

pub fn claims(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 'P' and (bytes[1] == '6' or bytes[1] == '3');
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) decoded.DecodeError!Image {
    if (!claims(bytes)) return error.BadHeader;
    var cursor = Cursor{ .bytes = bytes, .at = 2 };
    const width = try cursor.number();
    const height = try cursor.number();
    const maxval = try cursor.number();
    if (maxval == 0) return error.BadHeader;
    if (maxval > 255) return error.Unsupported;
    var image = try Image.alloc(allocator, width, height);
    errdefer image.deinit(allocator);
    if (bytes[1] == '6') {
        // Exactly one whitespace byte separates maxval from the raster.
        cursor.at += 1;
        const raster = @as(usize, width) * height * 3;
        if (cursor.at > bytes.len or bytes.len - cursor.at < raster) return error.Truncated;
        const samples = bytes[cursor.at..][0..raster];
        // The raster is R, G, B per pixel, the image's own byte order.
        for (image.pixels, samples) |*byte, sample| {
            byte.* = scale(sample, maxval);
        }
    } else {
        for (image.pixels) |*byte| {
            byte.* = try cursor.sample(maxval);
        }
    }
    return image;
}

fn scale(sample: u32, maxval: u32) u8 {
    const clamped = @min(sample, maxval);
    return @intCast((clamped * 255 + maxval / 2) / maxval);
}

const Cursor = struct {
    bytes: []const u8,
    at: usize,

    fn skip(self: *Cursor) void {
        while (self.at < self.bytes.len) {
            const byte = self.bytes[self.at];
            if (byte == '#') {
                while (self.at < self.bytes.len and self.bytes[self.at] != '\n') {
                    self.at += 1;
                }
            } else if (std.ascii.isWhitespace(byte)) {
                self.at += 1;
            } else return;
        }
    }

    fn number(self: *Cursor) decoded.DecodeError!u32 {
        self.skip();
        const start = self.at;
        while (self.at < self.bytes.len and std.ascii.isDigit(self.bytes[self.at])) {
            self.at += 1;
        }
        if (self.at == start) return if (self.at >= self.bytes.len) error.Truncated else error.BadHeader;
        return std.fmt.parseInt(u32, self.bytes[start..self.at], 10) catch error.BadHeader;
    }

    fn sample(self: *Cursor, maxval: u32) decoded.DecodeError!u8 {
        return scale(try self.number(), maxval);
    }
};

const ppm = @This();

const expected = [_]u8{
    255, 0, 0,   0,   255, 0,
    0,   0, 255, 255, 255, 255,
};

test "P6 decodes a 2x2 picture with a comment in the header" {
    const file = "P6\n# a test\n2 2\n255\n" ++ "\xff\x00\x00" ++ "\x00\xff\x00" ++ "\x00\x00\xff" ++ "\xff\xff\xff";
    const image = try ppm.decode(std.testing.allocator, file);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try std.testing.expectEqual(@as(u32, 2), image.height);
    try std.testing.expectEqualSlices(u8, &expected, image.pixels);
}

test "P3 decodes the same picture from text" {
    const file = "P3 2 2 255\n255 0 0  0 255 0\n0 0 255 255 255 255\n";
    const image = try ppm.decode(std.testing.allocator, file);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &expected, image.pixels);
}

test "a maxval below 255 rescales each sample" {
    const image = try ppm.decode(std.testing.allocator, "P3 1 1 15 15 0 7");
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual([3]u8{ 255, 0, 119 }, image.get(0));
}

test "bad, truncated, unsupported and oversized files are refused" {
    try std.testing.expectError(error.Truncated, ppm.decode(std.testing.allocator, "P6 2 2 255\n\xff\x00"));
    try std.testing.expectError(error.Unsupported, ppm.decode(std.testing.allocator, "P6 1 1 65535\n\x00\x00"));
    try std.testing.expectError(error.BadHeader, ppm.decode(std.testing.allocator, "P6 x 1 255\n"));
    try std.testing.expectError(error.BadHeader, ppm.decode(std.testing.allocator, "P5 1 1 255\n\x00"));
    try std.testing.expectError(error.BadHeader, ppm.decode(std.testing.allocator, "P6 0 1 255\n"));
    try std.testing.expectError(error.Truncated, ppm.decode(std.testing.allocator, "P3 1 1 255 7 7"));
    try std.testing.expectError(error.TooLarge, ppm.decode(std.testing.allocator, "P6 5000 5000 255\n"));
}
