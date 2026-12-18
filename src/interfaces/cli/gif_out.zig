//! `--gif-out PATH`: the GIF encoder (ra8_render) over a file this opens.
//! The encoder only produces bytes; this owns the file, syncs it once the
//! last frame is written and closes it.
const std = @import("std");

const gif = @import("ra8_render").gif;

pub const Writer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    /// Heap-held so the interface stays put while the Writer moves.
    sink: *std.Io.File.Writer,
    buffer: []u8,
    encoder: gif.Encoder,

    /// Creates `path`, or truncates it, and writes the GIF header. A frame
    /// size the format cannot hold is refused before the file is touched.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8, width: u32, height: u32) !Writer {
        if (!gif.fits(width, height)) return error.BadShape;
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        errdefer file.close(io);
        const buffer = try allocator.alloc(u8, 8192);
        errdefer allocator.free(buffer);
        const sink = try allocator.create(std.Io.File.Writer);
        errdefer allocator.destroy(sink);
        sink.* = file.writerStreaming(io, buffer);
        const encoder = try gif.Encoder.init(allocator, &sink.interface, width, height);
        return .{ .allocator = allocator, .io = io, .file = file, .sink = sink, .buffer = buffer, .encoder = encoder };
    }

    pub fn record(self: *Writer, width: u32, height: u32, pixels: []const u32, when: u64) !void {
        return self.encoder.record(width, height, pixels, when);
    }

    /// Writes what is pending and the trailer, then syncs the file.
    pub fn finish(self: *Writer) !void {
        try self.encoder.finish();
        try self.file.sync(self.io);
    }

    pub fn deinit(self: *Writer) void {
        self.encoder.deinit();
        self.allocator.destroy(self.sink);
        self.allocator.free(self.buffer);
        self.file.close(self.io);
    }
};

const first = [_]u32{ 0xFF11_2233, 0xFFAA_BBCC };
const second = [_]u32{ 0xFFFF_0000, 0xFF00_FFFF };

fn write(path: []const u8) !void {
    var writer = try Writer.init(std.testing.allocator, std.testing.io, path, 2, 1);
    defer writer.deinit();
    try writer.record(2, 1, &first, 1_000_000);
    try writer.record(2, 1, &second, 31_000_000);
    try writer.finish();
}

test "the file holds exactly what the encoder writes, the same on every run" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path_a = try std.fs.path.join(std.testing.allocator, &.{ root, "a.gif" });
    defer std.testing.allocator.free(path_a);
    const path_b = try std.fs.path.join(std.testing.allocator, &.{ root, "b.gif" });
    defer std.testing.allocator.free(path_b);
    try write(path_a);
    try write(path_b);
    const a = try temp.dir.readFileAlloc(std.testing.io, "a.gif", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(a);
    const b = try temp.dir.readFileAlloc(std.testing.io, "b.gif", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualSlices(u8, a, b);

    var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer expected.deinit();
    var encoder = try gif.Encoder.init(std.testing.allocator, &expected.writer, 2, 1);
    defer encoder.deinit();
    try encoder.record(2, 1, &first, 1_000_000);
    try encoder.record(2, 1, &second, 31_000_000);
    try encoder.finish();
    try std.testing.expectEqualSlices(u8, expected.written(), a);
}

test "a size the format cannot hold is refused and no file is created" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "bad.gif" });
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.BadShape, Writer.init(std.testing.allocator, std.testing.io, path, 0, 1));
    try std.testing.expectError(error.FileNotFound, temp.dir.access(std.testing.io, "bad.gif", .{}));
}
