//! A small deterministic GIF89a encoder for sampled panel frames. It writes
//! to the writer it is given and opens nothing: whoever owns the file opens
//! it, and syncs and closes it after `finish`.
const std = @import("std");

const lzw = @import("lzw.zig");
const lzw_decode = @import("lzw_decode.zig");

/// Whether a frame of this size fits the format's 16-bit screen.
pub fn fits(width: u32, height: u32) bool {
    return width != 0 and height != 0 and width <= std.math.maxInt(u16) and height <= std.math.maxInt(u16);
}

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    /// Where the bytes go. It must stay put for as long as the encoder lives.
    sink: *std.Io.Writer,
    width: u16,
    height: u16,
    pending: ?[]u32 = null,
    pending_when: u64 = 0,
    prior_delay: u16 = 10,
    wrote: usize = 0,

    /// Writes the header and the fixed palette to `sink`.
    pub fn init(allocator: std.mem.Allocator, sink: *std.Io.Writer, width: u32, height: u32) !Encoder {
        if (!fits(width, height)) return error.BadShape;
        var self: Encoder = .{ .allocator = allocator, .sink = sink, .width = @intCast(width), .height = @intCast(height) };
        try self.header();
        return self;
    }

    fn out(self: *Encoder) *std.Io.Writer {
        return self.sink;
    }

    fn word(self: *Encoder, value: u16) !void {
        try self.out().writeByte(@truncate(value));
        try self.out().writeByte(@truncate(value >> 8));
    }

    fn header(self: *Encoder) !void {
        try self.out().writeAll("GIF89a");
        try self.word(self.width);
        try self.word(self.height);
        try self.out().writeAll(&.{ 0xF7, 0, 0 });
        for (0..256) |index| {
            const i: u8 = @intCast(index);
            try self.out().writeAll(&.{
                @intCast(@as(u16, i >> 5) * 255 / 7),
                @intCast(@as(u16, (i >> 2) & 7) * 255 / 7),
                @intCast(@as(u16, i & 3) * 255 / 3),
            });
        }
        try self.out().writeAll(&.{ 0x21, 0xFF, 0x0B });
        try self.out().writeAll("NETSCAPE2.0");
        try self.out().writeAll(&.{ 3, 1, 0, 0, 0 });
    }

    fn delayFor(delta_ns: u64) u16 {
        const centiseconds = (delta_ns +| 5_000_000) / 10_000_000;
        return @intCast(@min(@max(centiseconds, 1), std.math.maxInt(u16)));
    }

    /// The previous frame remains pending until the next timestamp establishes its delay.
    pub fn record(self: *Encoder, width: u32, height: u32, pixels: []const u32, when: u64) !void {
        if (width != self.width or height != self.height or pixels.len != @as(usize, width) * height) return error.BadShape;
        if (self.pending) |previous| {
            self.prior_delay = delayFor(when -| self.pending_when);
            try self.emit(previous, self.prior_delay);
            self.allocator.free(previous);
        }
        self.pending = try self.allocator.dupe(u32, pixels);
        self.pending_when = when;
    }

    fn emit(self: *Encoder, pixels: []const u32, delay: u16) !void {
        try self.out().writeAll(&.{ 0x21, 0xF9, 4, 0x04 });
        try self.word(delay);
        try self.out().writeAll(&.{ 0, 0, 0x2C });
        try self.word(0);
        try self.word(0);
        try self.word(self.width);
        try self.word(self.height);
        try self.out().writeByte(0);
        try self.out().writeByte(lzw.min_code_size);
        const indices = try self.allocator.alloc(u8, pixels.len);
        defer self.allocator.free(indices);
        for (pixels, indices) |pixel, *index| index.* = quantize(pixel);
        var compressed: std.ArrayList(u8) = .empty;
        defer compressed.deinit(self.allocator);
        try lzw.encode(self.allocator, indices, &compressed);
        var offset: usize = 0;
        while (offset < compressed.items.len) {
            const count = @min(255, compressed.items.len - offset);
            try self.out().writeByte(@intCast(count));
            try self.out().writeAll(compressed.items[offset .. offset + count]);
            offset += count;
        }
        try self.out().writeByte(0);
        self.wrote += 1;
    }

    /// RGB 3-3-2 index into the fixed palette written by `header`.
    fn quantize(pixel: u32) u8 {
        return @truncate((pixel >> 16 & 0xE0) | (pixel >> 11 & 0x1C) | (pixel >> 6 & 0x03));
    }

    /// Writes the last pending frame and the trailer, and flushes `sink`.
    pub fn finish(self: *Encoder) !void {
        if (self.pending) |pixels| {
            try self.emit(pixels, if (self.wrote == 0) 10 else self.prior_delay);
            self.allocator.free(pixels);
            self.pending = null;
        }
        try self.out().writeByte(0x3B);
        try self.out().flush();
    }

    pub fn deinit(self: *Encoder) void {
        if (self.pending) |pixels| self.allocator.free(pixels);
    }
};

const Decoded = struct {
    pixels: []u8,
    delay: u16,
};

fn decodeFrame(bytes: []const u8, allocator: std.mem.Allocator, requested: usize) !Decoded {
    try std.testing.expectEqualStrings("GIF89a", bytes[0..6]);
    var cursor: usize = 13 + 256 * 3 + 19;
    var frame: usize = 0;
    while (cursor < bytes.len and bytes[cursor] != 0x3B) {
        try std.testing.expectEqual(@as(u8, 0x21), bytes[cursor]);
        try std.testing.expectEqual(@as(u8, 0xF9), bytes[cursor + 1]);
        const delay = std.mem.readInt(u16, bytes[cursor + 4 ..][0..2], .little);
        cursor += 8;
        try std.testing.expectEqual(@as(u8, 0x2C), bytes[cursor]);
        cursor += 10;
        try std.testing.expectEqual(@as(u8, 8), bytes[cursor]);
        cursor += 1;

        var compressed: std.ArrayList(u8) = .empty;
        defer compressed.deinit(allocator);
        while (bytes[cursor] != 0) {
            const count = bytes[cursor];
            cursor += 1;
            try compressed.appendSlice(allocator, bytes[cursor .. cursor + count]);
            cursor += count;
        }
        cursor += 1;

        const decoded = try lzw_decode.decode(allocator, compressed.items);
        if (frame == requested) return .{ .pixels = decoded, .delay = delay };
        allocator.free(decoded);
        frame += 1;
    }
    return error.NoFrame;
}

/// Both frames through a fresh encoder, as the bytes it wrote.
fn encoded(out: *std.Io.Writer.Allocating, first: []const u32, second: []const u32) !void {
    var encoder = try Encoder.init(std.testing.allocator, &out.writer, 2, 1);
    defer encoder.deinit();
    try encoder.record(2, 1, first, 1_000_000);
    try encoder.record(2, 1, second, 31_000_000);
    try encoder.finish();
}

test "GIF sequence round-trips both frames with emulated delay and deterministic bytes" {
    const first = [_]u32{ 0xFF11_2233, 0xFFAA_BBCC };
    const second = [_]u32{ 0xFFFF_0000, 0xFF00_FFFF };
    var out_a = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out_a.deinit();
    var out_b = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out_b.deinit();
    try encoded(&out_a, &first, &second);
    try encoded(&out_b, &first, &second);
    const a = out_a.written();
    try std.testing.expectEqualSlices(u8, a, out_b.written());
    try std.testing.expectEqual(@as(u8, 0x3B), a[a.len - 1]);
    const first_frame = try decodeFrame(a, std.testing.allocator, 0);
    defer std.testing.allocator.free(first_frame.pixels);
    const second_frame = try decodeFrame(a, std.testing.allocator, 1);
    defer std.testing.allocator.free(second_frame.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0xB7 }, first_frame.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0xE0, 0x1F }, second_frame.pixels);
    try std.testing.expectEqual(@as(u16, 3), first_frame.delay);
    try std.testing.expectEqual(@as(u16, 3), second_frame.delay);
    try std.testing.expectError(error.NoFrame, decodeFrame(a, std.testing.allocator, 2));
}

test "a frame of another size, or a size the format cannot hold, is refused" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(fits(1, 1));
    try std.testing.expect(fits(65535, 65535));
    try std.testing.expect(!fits(0, 4));
    try std.testing.expect(!fits(65536, 4));
    try std.testing.expectError(error.BadShape, Encoder.init(std.testing.allocator, &out.writer, 0, 4));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    var encoder = try Encoder.init(std.testing.allocator, &out.writer, 2, 1);
    defer encoder.deinit();
    try std.testing.expectError(error.BadShape, encoder.record(2, 2, &.{ 0, 0, 0, 0 }, 0));
}

test "delayFor clamps zero and maxInt(u64) deltas without overflow" {
    try std.testing.expectEqual(@as(u16, 1), Encoder.delayFor(0));
    try std.testing.expectEqual(@as(u16, 1), Encoder.delayFor(4_999_999));
    try std.testing.expectEqual(@as(u16, 1), Encoder.delayFor(5_000_000));
    try std.testing.expectEqual(@as(u16, 2), Encoder.delayFor(15_000_000));
    try std.testing.expectEqual(std.math.maxInt(u16), Encoder.delayFor(std.math.maxInt(u64)));
}

test {
    _ = lzw;
    _ = lzw_decode;
}
