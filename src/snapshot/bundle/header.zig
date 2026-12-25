//! Strict regular-file subset of USTAR; never interpret links or extension headers.
const std = @import("std");

const reader = @import("reader.zig");

pub const Header = struct {
    raw: [@sizeOf(std.tar.Writer.Header)]u8,

    pub fn read(input: *std.Io.Reader) !Header {
        var self: Header = undefined;
        try input.readSliceAll(&self.raw);
        if (self.zero()) return self;
        const bytes = &self.raw;
        var sum: u64 = 0;
        for (bytes, 0..) |byte, index| {
            sum += if (index >= 148 and index < 156) @as(u8, ' ') else byte;
        }
        if (sum != try octal(self.raw[148..156])) return error.BadChecksum;
        if (!std.mem.eql(u8, self.raw[257..263], "ustar\x00") or
            !std.mem.eql(u8, self.raw[263..265], "00")) return error.BadTarFormat;
        if (self.raw[156] != '0') return error.UnsupportedEntry;
        if ((try field(self.raw[157..257])).len != 0) return error.UnsupportedEntry;
        return self;
    }

    pub fn zero(self: *const Header) bool {
        return std.mem.allEqual(u8, &self.raw, 0);
    }

    pub fn path(self: *const Header, buffer: []u8) ![]const u8 {
        const name = try field(self.raw[0..100]);
        const prefix = try field(self.raw[345..500]);
        if (prefix.len == 0) return std.fmt.bufPrint(buffer, "{s}", .{name});
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ prefix, name });
    }

    pub fn size(self: *const Header) !u64 {
        return octal(self.raw[124..136]);
    }
};

fn field(bytes: []const u8) ![]const u8 {
    const end = std.mem.findScalar(u8, bytes, 0) orelse return bytes;
    if (!std.mem.allEqual(u8, bytes[end..], 0)) return error.BadTarField;
    return bytes[0..end];
}

fn octal(bytes: []const u8) !u64 {
    var start: usize = 0;
    while (start < bytes.len and bytes[start] == ' ') : (start += 1) {}
    var end = start;
    while (end < bytes.len and bytes[end] >= '0' and bytes[end] <= '7') : (end += 1) {}
    for (bytes[end..]) |b| {
        if (b != 0 and b != ' ') return error.BadTarNumber;
    }
    if (start == end) return error.BadTarNumber;
    var acc: u64 = 0;
    for (bytes[start..end]) |digit| {
        acc = std.math.mul(u64, acc, 8) catch return error.BadTarNumber;
        acc = std.math.add(u64, acc, digit - '0') catch return error.BadTarNumber;
    }
    return acc;
}

test "links directories and GNU extension headers are rejected before payload interpretation" {
    const kinds = [_]std.tar.Writer.Header.FileType{ .symbolic_link, .directory, .gnu_long_name, .gnu_long_link };
    for (kinds) |kind| {
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        var header = std.tar.Writer.Header.init(kind);
        try header.setPath("", "manifest.json");
        try header.write(&out.writer);
        var input = std.Io.Reader.fixed(out.written());
        try std.testing.expectError(error.UnsupportedEntry, reader.Reader.init(std.testing.allocator, &input, .{}));
    }
}

test "bad checksums and incompatible USTAR magic are rejected" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var header = std.tar.Writer.Header.init(.regular);
    try header.setPath("", "manifest.json");
    try header.write(&out.writer);
    out.written()[0] ^= 1;
    var input = std.Io.Reader.fixed(out.written());
    try std.testing.expectError(error.BadChecksum, reader.Reader.init(std.testing.allocator, &input, .{}));
    header = std.tar.Writer.Header.init(.regular);
    try header.setPath("", "manifest.json");
    header.magic = "ustar!".*;
    out.writer.end = 0;
    try header.write(&out.writer);
    input = std.Io.Reader.fixed(out.written());
    try std.testing.expectError(error.BadTarFormat, reader.Reader.init(std.testing.allocator, &input, .{}));
}

test "octal rejects signs separators empty fields and trailing garbage" {
    try std.testing.expectEqual(@as(u64, 0), try octal("00000000000\x00"));
    try std.testing.expectEqual(@as(u64, 0o12345), try octal(" 012345\x00 "));
    const bad = [_][]const u8{
        "",
        "   \x00\x00",
        "+00010\x00",
        "-00010\x00",
        "00_10\x00",
        "00800\x00",
        "0010\x009",
        "0010 2\x00",
        "77777777777777777777777",
    };
    for (bad) |raw| {
        try std.testing.expectError(error.BadTarNumber, octal(raw));
    }
}
