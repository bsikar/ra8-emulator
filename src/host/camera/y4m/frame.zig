//! One Y4M frame's planes as 8-bit RGB (RA8EMU-499).
//!
//! The planes are read as BT.601 studio range (Y 16..235, chroma centred on
//! 128), which is what ffmpeg writes to a yuv4mpegpipe by default and the
//! inverse of the YUV422 the converter hands the firmware. Chroma is
//! sampled at the pixel's own position, so 4:2:0 and 4:2:2 repeat each
//! chroma sample over the luma it covers.
const std = @import("std");

const decoded = @import("../decoded_image.zig");
const header = @import("header.zig");

/// Fill `out` (width * height pixels, three bytes each) from `planes`
/// (header.frameBytes()).
pub fn toRgb(h: header.Header, planes: []const u8, out: []u8) void {
    const chroma = h.chromaSize();
    const luma_bytes = @as(usize, h.width) * h.height;
    const chroma_bytes = @as(usize, chroma.width) * chroma.height;
    var y: u32 = 0;
    while (y < h.height) : (y += 1) {
        var x: u32 = 0;
        while (x < h.width) : (x += 1) {
            const luma = planes[@as(usize, y) * h.width + x];
            var u: u8 = 128;
            var v: u8 = 128;
            if (h.chroma != .mono) {
                const cx: u32 = @intCast(@as(u64, x) * chroma.width / h.width);
                const cy: u32 = @intCast(@as(u64, y) * chroma.height / h.height);
                const at = @as(usize, cy) * chroma.width + cx;
                u = planes[luma_bytes + at];
                v = planes[luma_bytes + chroma_bytes + at];
            }
            const pixel = @as(usize, y) * h.width + x;
            out[pixel * 3 ..][0..3].* = rgb(luma, u, v);
        }
    }
}

/// BT.601 studio-range YUV to RGB, in fixed point.
pub fn rgb(luma: u8, u: u8, v: u8) decoded.Rgb {
    const c: i32 = @as(i32, luma) - 16;
    const d: i32 = @as(i32, u) - 128;
    const e: i32 = @as(i32, v) - 128;
    return .{
        clamp((298 * c + 409 * e + 128) >> 8),
        clamp((298 * c - 100 * d - 208 * e + 128) >> 8),
        clamp((298 * c + 516 * d + 128) >> 8),
    };
}

fn clamp(value: i32) u8 {
    return @intCast(@max(0, @min(255, value)));
}

const yuv = @This();
const y4m = header;

test "studio black, white and red come back as full-range RGB" {
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, yuv.rgb(16, 128, 128));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, yuv.rgb(235, 128, 128));
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, yuv.rgb(81, 90, 240));
}

test "a 4:2:0 frame shares one chroma sample over each 2x2 block" {
    const header_val = try y4m.parse("YUV4MPEG2 W2 H2 C420");
    const planes = [_]u8{ 81, 81, 81, 81, 90, 240 };
    var out: [12]u8 = undefined;
    yuv.toRgb(header_val, &planes, &out);
    for (0..4) |i| {
        try std.testing.expectEqual([3]u8{ 255, 0, 0 }, out[i * 3 ..][0..3].*);
    }
}
test "a mono frame is grey, a 4:4:4 frame has chroma per pixel" {
    const mono = try y4m.parse("YUV4MPEG2 W2 H1 Cmono");
    var grey: [6]u8 = undefined;
    yuv.toRgb(mono, &[_]u8{ 16, 235 }, &grey);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, grey[0..3].*);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, grey[3..6].*);
    const full = try y4m.parse("YUV4MPEG2 W2 H1 C444");
    var colour: [6]u8 = undefined;
    yuv.toRgb(full, &[_]u8{ 81, 235, 90, 128, 240, 128 }, &colour);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, colour[0..3].*);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, colour[3..6].*);
}

test "y4m toRgb widens chroma index multiplication to avoid u32 overflow on wide lines" {
    const h: y4m.Header = .{ .width = 70_000, .height = 1, .chroma = .c420 };
    const planes = try std.testing.allocator.alloc(u8, @intCast(h.frameBytes()));
    defer std.testing.allocator.free(planes);
    @memset(planes, 128);
    const out = try std.testing.allocator.alloc(u8, @as(usize, h.width) * 3);
    defer std.testing.allocator.free(out);
    yuv.toRgb(h, planes, out);
    try std.testing.expectEqual(@as(u8, out[0]), out[(h.width - 1) * 3]);
}
