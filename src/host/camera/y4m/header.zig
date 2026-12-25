//! The YUV4MPEG2 stream header and the size of one frame (RA8EMU-499).
//!
//! A Y4M file is one text header line, then every frame as a "FRAME" line
//! followed by its planes: Y at full size, then U and V at the chroma size
//! the C tag names. Only 8-bit progressive streams are read; an interlaced
//! or deeper stream is refused, not guessed at. With no F tag the rate is
//! taken as 25:1 and with no C tag the chroma as 4:2:0, the Y4M defaults.
const std = @import("std");

const decoded = @import("../decoded_image.zig");

pub const magic = "YUV4MPEG2";

pub const Error = error{ BadHeader, Unsupported, TooLarge };

pub const Chroma = enum { c420, c422, c444, mono };

pub const Header = struct {
    width: u32 = 0,
    height: u32 = 0,
    fps_num: u32 = 25,
    fps_den: u32 = 1,
    chroma: Chroma = .c420,

    /// Width and height of each chroma plane; zero for a mono stream.
    pub fn chromaSize(self: Header) struct { width: u32, height: u32 } {
        const half_w: u32 = @intCast((@as(u64, self.width) + 1) / 2);
        const half_h: u32 = @intCast((@as(u64, self.height) + 1) / 2);
        return switch (self.chroma) {
            .c420 => .{ .width = half_w, .height = half_h },
            .c422 => .{ .width = half_w, .height = self.height },
            .c444 => .{ .width = self.width, .height = self.height },
            .mono => .{ .width = 0, .height = 0 },
        };
    }

    /// Bytes of plane data after each FRAME line, or null on u64 overflow.
    pub fn checkedFrameBytes(self: Header) ?u64 {
        const plane = self.chromaSize();
        const luma = @as(u64, self.width) * @as(u64, self.height);
        const chroma_one = @as(u64, plane.width) * @as(u64, plane.height);
        const chroma_both = std.math.mul(u64, 2, chroma_one) catch return null;
        return std.math.add(u64, luma, chroma_both) catch null;
    }

    /// Bytes of plane data after each FRAME line.
    pub fn frameBytes(self: Header) u64 {
        return self.checkedFrameBytes() orelse std.math.maxInt(u64);
    }
};

/// Read the header line, without its newline.
pub fn parse(line: []const u8) Error!Header {
    var tokens = std.mem.tokenizeScalar(u8, line, ' ');
    const first = tokens.next() orelse return error.BadHeader;
    if (!std.mem.eql(u8, first, magic)) return error.BadHeader;
    var header = Header{};
    while (tokens.next()) |token| {
        try take(&header, token[0], token[1..]);
    }
    if (header.width == 0 or header.height == 0) return error.BadHeader;
    if (header.fps_num == 0 or header.fps_den == 0) return error.BadHeader;
    if (@as(u64, header.width) * header.height > decoded.max_pixels) return error.TooLarge;
    return header;
}

fn take(header: *Header, tag: u8, value: []const u8) Error!void {
    switch (tag) {
        'W' => header.width = number(value) catch return error.BadHeader,
        'H' => header.height = number(value) catch return error.BadHeader,
        'F' => {
            const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadHeader;
            header.fps_num = number(value[0..colon]) catch return error.BadHeader;
            header.fps_den = number(value[colon + 1 ..]) catch return error.BadHeader;
        },
        'C' => header.chroma = try chroma(value),
        'I' => if (!std.mem.eql(u8, value, "p") and !std.mem.eql(u8, value, "?")) return error.Unsupported,
        else => {},
    }
}

fn number(text: []const u8) !u32 {
    return std.fmt.parseInt(u32, text, 10);
}

fn chroma(value: []const u8) Error!Chroma {
    const names = [_]struct { []const u8, Chroma }{
        .{ "420jpeg", .c420 }, .{ "420paldv", .c420 }, .{ "420mpeg2", .c420 },
        .{ "420", .c420 },     .{ "422", .c422 },      .{ "444", .c444 },
        .{ "mono", .mono },
    };
    for (names) |entry| if (std.mem.eql(u8, value, entry[0])) return entry[1];
    return error.Unsupported;
}

const y4m = @This();

test "the size, rate and chroma tags are read" {
    const header = try y4m.parse("YUV4MPEG2 W640 H480 F30000:1001 Ip A1:1 C420jpeg XYSCSS=420JPEG");
    try std.testing.expectEqual(@as(u32, 640), header.width);
    try std.testing.expectEqual(@as(u32, 480), header.height);
    try std.testing.expectEqual(@as(u32, 30000), header.fps_num);
    try std.testing.expectEqual(@as(u32, 1001), header.fps_den);
    try std.testing.expectEqual(y4m.Chroma.c420, header.chroma);
}

test "with no F or C tag the rate is 25:1 and the chroma 4:2:0" {
    const header = try y4m.parse("YUV4MPEG2 W2 H2");
    try std.testing.expectEqual(@as(u32, 25), header.fps_num);
    try std.testing.expectEqual(@as(u32, 1), header.fps_den);
    try std.testing.expectEqual(y4m.Chroma.c420, header.chroma);
}

test "a header that is not Y4M, has no size, or a zero rate is refused" {
    try std.testing.expectError(error.BadHeader, y4m.parse("P6 W2 H2"));
    try std.testing.expectError(error.BadHeader, y4m.parse("YUV4MPEG2 W2"));
    try std.testing.expectError(error.BadHeader, y4m.parse("YUV4MPEG2 W2 H2 F0:1"));
    try std.testing.expectError(error.BadHeader, y4m.parse("YUV4MPEG2 Wx H2"));
}

test "interlaced and deeper-than-8-bit streams are refused, not guessed at" {
    try std.testing.expectError(error.Unsupported, y4m.parse("YUV4MPEG2 W2 H2 It"));
    try std.testing.expectError(error.Unsupported, y4m.parse("YUV4MPEG2 W2 H2 C420p10"));
    try std.testing.expectError(error.Unsupported, y4m.parse("YUV4MPEG2 W2 H2 C444alpha"));
}

test "one frame's bytes follow the chroma layout, odd sizes rounded up" {
    try std.testing.expectEqual(@as(u64, 15 + 2 * 6), (try y4m.parse("YUV4MPEG2 W5 H3 C420")).frameBytes());
    try std.testing.expectEqual(@as(u64, 15 + 2 * 9), (try y4m.parse("YUV4MPEG2 W5 H3 C422")).frameBytes());
    try std.testing.expectEqual(@as(u64, 15 * 3), (try y4m.parse("YUV4MPEG2 W5 H3 C444")).frameBytes());
    try std.testing.expectEqual(@as(u64, 15), (try y4m.parse("YUV4MPEG2 W5 H3 Cmono")).frameBytes());
}

test "y4m header rejects oversized dimensions and avoids u32/u64 overflow in chromaSize/frameBytes" {
    try std.testing.expectError(error.TooLarge, y4m.parse("YUV4MPEG2 W4294967295 H2 C420"));
    try std.testing.expectError(error.TooLarge, y4m.parse("YUV4MPEG2 W5000 H5000 C444"));
    const huge: Header = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32), .chroma = .c420 };
    const cs = huge.chromaSize();
    try std.testing.expectEqual(@as(u32, 0x8000_0000), cs.width);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), cs.height);
    const huge_444: Header = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32), .chroma = .c444 };
    try std.testing.expectEqual(@as(?u64, null), huge_444.checkedFrameBytes());
}
