//! BMP (Windows bitmap): uncompressed (BI_RGB) 24- and 32-bit pictures,
//! bottom-up (positive height) or top-down (negative height). Rows are
//! padded to four bytes and pixels are stored blue, green, red, then an
//! ignored fourth byte at 32 bits. Paletted and compressed files are
//! refused as unsupported rather than guessed at.
const std = @import("std");

const decoded = @import("decoded_image.zig");

const Image = decoded.Image;

/// Offsets into the file header and the BITMAPINFOHEADER after it.
const at = struct {
    const pixel_offset = 10;
    const width = 18;
    const height = 22;
    const bits = 28;
    const compression = 30;
    const header_end = 34;
};

pub fn claims(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 'B' and bytes[1] == 'M';
}

const Layout = struct {
    cols: u32,
    rows: u32,
    bottom_up: bool,
    step: usize,
    stride: usize,
    offset: usize,
};

fn parseLayout(bytes: []const u8) decoded.DecodeError!Layout {
    if (!claims(bytes)) return error.BadHeader;
    if (bytes.len < at.header_end) return error.Truncated;
    const bits = std.mem.readInt(u16, bytes[at.bits..][0..2], .little);
    const compression = std.mem.readInt(u32, bytes[at.compression..][0..4], .little);
    if (compression != 0 or (bits != 24 and bits != 32)) return error.Unsupported;
    const width = std.mem.readInt(i32, bytes[at.width..][0..4], .little);
    const height = std.mem.readInt(i32, bytes[at.height..][0..4], .little);
    if (width <= 0 or height == 0 or height == std.math.minInt(i32)) return error.BadHeader;
    const cols: u32 = @intCast(width);
    const rows: u32 = @intCast(@abs(height));
    if (@as(u64, cols) * rows > decoded.max_pixels) return error.TooLarge;
    const step: usize = bits / 8;
    const stride = ((@as(usize, cols) * step + 3) / 4) * 4;
    const required = std.math.mul(usize, stride, rows) catch return error.Truncated;
    const offset = std.mem.readInt(u32, bytes[at.pixel_offset..][0..4], .little);
    if (offset > bytes.len or bytes.len - offset < required) return error.Truncated;
    return .{ .cols = cols, .rows = rows, .bottom_up = height > 0, .step = step, .stride = stride, .offset = offset };
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) decoded.DecodeError!Image {
    const layout = try parseLayout(bytes);
    var image = try Image.alloc(allocator, layout.cols, layout.rows);
    errdefer image.deinit(allocator);
    const raster = bytes[layout.offset..];
    for (0..layout.rows) |row| {
        // Bottom-up files store the last row first.
        const stored = if (layout.bottom_up) layout.rows - 1 - row else row;
        const line = raster[stored * layout.stride ..][0 .. image.width * layout.step];
        for (0..image.width) |column| {
            const px = line[column * layout.step ..];
            image.set(row * image.width + column, .{ px[2], px[1], px[0] });
        }
    }
    return image;
}

const bmp = @This();

const expected = [_]u8{
    255, 0, 0,   0,   255, 0,
    0,   0, 255, 255, 255, 255,
};

/// A 54-byte header for a width x height picture at `bits` per pixel.
fn header(buffer: []u8, height: i32, bits: u16, compression: u32) void {
    @memset(buffer[0..54], 0);
    buffer[0] = 'B';
    buffer[1] = 'M';
    std.mem.writeInt(u32, buffer[10..14], 54, .little);
    std.mem.writeInt(u32, buffer[14..18], 40, .little);
    std.mem.writeInt(i32, buffer[18..22], 2, .little);
    std.mem.writeInt(i32, buffer[22..26], height, .little);
    std.mem.writeInt(u16, buffer[26..28], 1, .little);
    std.mem.writeInt(u16, buffer[28..30], bits, .little);
    std.mem.writeInt(u32, buffer[30..34], compression, .little);
}

test "24-bit bottom-up stores the last row first, padded to four bytes" {
    var file: [54 + 16]u8 = undefined;
    header(&file, 2, 24, 0);
    // Stored row 0 is the picture's bottom row: blue, white, then 2 pad bytes.
    @memcpy(file[54..62], "\xff\x00\x00\xff\xff\xff\x00\x00");
    @memcpy(file[62..70], "\x00\x00\xff\x00\xff\x00\x00\x00");
    const image = try bmp.decode(std.testing.allocator, &file);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &expected, image.pixels);
}

test "32-bit top-down reads rows in order and ignores the fourth byte" {
    var file: [54 + 16]u8 = undefined;
    header(&file, -2, 32, 0);
    @memcpy(file[54..62], "\x00\x00\xff\x7f\x00\xff\x00\x7f");
    @memcpy(file[62..70], "\xff\x00\x00\x7f\xff\xff\xff\x7f");
    const image = try bmp.decode(std.testing.allocator, &file);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &expected, image.pixels);
}

test "compressed, paletted, truncated and malformed files are refused" {
    var file: [54 + 16]u8 = undefined;
    header(&file, 2, 24, 1);
    try std.testing.expectError(error.Unsupported, bmp.decode(std.testing.allocator, &file));
    header(&file, 2, 8, 0);
    try std.testing.expectError(error.Unsupported, bmp.decode(std.testing.allocator, &file));
    header(&file, 2, 24, 0);
    try std.testing.expectError(error.Truncated, bmp.decode(std.testing.allocator, file[0..60]));
    try std.testing.expectError(error.Truncated, bmp.decode(std.testing.allocator, file[0..20]));
    header(&file, 0, 24, 0);
    try std.testing.expectError(error.BadHeader, bmp.decode(std.testing.allocator, &file));
    try std.testing.expectError(error.BadHeader, bmp.decode(std.testing.allocator, "XX"));
}

test "truncated large-dimension BMP fails before allocating pixels" {
    var file: [54]u8 = undefined;
    header(&file, 4096, 24, 0);
    std.mem.writeInt(i32, file[18..22], 4096, .little);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.Truncated, bmp.decode(failing.allocator(), &file));
}
