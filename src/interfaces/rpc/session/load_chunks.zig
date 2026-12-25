//! The chunked load protocol (RA8EMU-1174): an image larger than one
//! payload streams in ordered, checksummed chunks and commits through the
//! same session load call a single Load takes, so the loaded semantics
//! (the loaded event, paused at reset) do not change. Images within one
//! payload keep the single Load wire format.

const std = @import("std");

const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");

const Ack = handlers.Ack;
const Context = handlers.Context;

/// The largest image one chunked load carries. The board's own plug cap,
/// for the same reason.
pub const max_image: u64 = 64 * 1024 * 1024;

/// Assembles a chunked load between load_begin and load_end (RA8EMU-1174).
pub const Assembler = struct {
    gpa: std.mem.Allocator = undefined,
    core: proto.Core = .cpu0,
    buffer: []u8 = &.{},
    got: usize = 0,
    checksum: u32 = 0,

    /// Starts a fresh assembly, dropping any in-flight one.
    pub fn begin(self: *Assembler, gpa: std.mem.Allocator, total_len: u64, checksum: u32) !void {
        return self.beginFor(gpa, .cpu0, total_len, checksum);
    }

    pub fn beginFor(self: *Assembler, gpa: std.mem.Allocator, core: proto.Core, total_len: u64, checksum: u32) !void {
        self.drop();
        if (total_len == 0 or total_len > max_image) return error.BadArgs;
        self.gpa = gpa;
        self.core = core;
        self.buffer = try gpa.alloc(u8, @intCast(total_len));
        self.got = 0;
        self.checksum = checksum;
    }

    /// Copies the next chunk. Chunks arrive in order, with no gaps.
    pub fn chunk(self: *Assembler, offset: u64, bytes: []const u8) !void {
        if (self.buffer.len == 0 or offset != self.got or bytes.len == 0) return error.BadArgs;
        if (bytes.len > self.buffer.len - self.got) return error.BadArgs;
        @memcpy(self.buffer[self.got..][0..bytes.len], bytes);
        self.got += bytes.len;
    }

    /// Verifies and hands the assembled image over. The caller frees it
    /// with the allocator the server was opened with.
    pub fn end(self: *Assembler) ![]u8 {
        if (self.buffer.len == 0 or self.got != self.buffer.len) return error.BadArgs;
        if (std.hash.Crc32.hash(self.buffer) != self.checksum) return error.BadChecksum;
        const image = self.buffer;
        self.buffer = &.{};
        self.got = 0;
        self.checksum = 0;
        return image;
    }

    /// Frees any in-flight assembly; safe when nothing is in flight.
    pub fn drop(self: *Assembler) void {
        if (self.buffer.len != 0) self.gpa.free(self.buffer);
        self.buffer = &.{};
        self.got = 0;
        self.checksum = 0;
    }
};

pub fn loadBegin(context: *Context, args: proto.LoadBegin) Ack {
    if ((context.session == null and args.core != .cpu0) or
        (context.session != null and !context.session.?.hasCore(handlers.core(args.core))))
    {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    const gpa = context.gpa orelse return .{ .err = .bad_args };
    context.chunks.beginFor(gpa, args.core, args.total_len, args.checksum) catch return .{ .err = .bad_args };
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn loadChunk(context: *Context, args: proto.LoadChunk) Ack {
    if ((context.session == null and args.core != .cpu0) or
        (context.session != null and !context.session.?.hasCore(handlers.core(args.core))))
    {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    if (context.chunks.buffer.len != 0 and context.chunks.core != args.core) return .{ .err = .bad_args };
    context.chunks.chunk(args.offset, args.bytes) catch return .{ .err = .bad_args };
    return .{ .ok = .{ .accepted = 1 } };
}

/// Commits the assembly through the same call one Load takes, so the
/// semantics are identical by construction (RA8EMU-1174).
pub fn loadEnd(context: *Context, args: proto.CoreOnly) Ack {
    // Checked first, so a refused end leaves another core's assembly in flight.
    if ((context.session == null and args.core != .cpu0) or
        (context.session != null and !context.session.?.hasCore(handlers.core(args.core))))
    {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    if (context.chunks.buffer.len != 0 and context.chunks.core != args.core) return .{ .err = .bad_args };
    const image = context.chunks.end() catch |err| {
        if (err == error.BadChecksum) context.chunks.drop();
        return .{ .err = .bad_args };
    };
    defer if (context.gpa) |gpa| gpa.free(image);
    return handlers.load(context, .{ .core = args.core, .image = image });
}

/// Sends one image over `client.call(Reply, Args, method, args)` (the ctl
/// client): images within one payload keep the single Load wire format;
/// larger ones stream ordered, checksummed chunks (RA8EMU-1174).
pub fn loadImageCall(client: anytype, core: proto.Core, image: []const u8) !proto.Ack {
    if (image.len <= proto.max_payload) {
        return client.call(proto.Ack, proto.Load, .load, .{ .core = core, .image = image });
    }
    if (image.len > max_image) return error.Oversize;
    _ = try client.call(proto.Ack, proto.LoadBegin, .load_begin, .{
        .core = core,
        .total_len = image.len,
        .checksum = std.hash.Crc32.hash(image),
    });
    var offset: usize = 0;
    while (offset < image.len) : (offset += proto.max_payload) {
        const stop = @min(offset + proto.max_payload, image.len);
        _ = try client.call(proto.Ack, proto.LoadChunk, .load_chunk, .{
            .core = core,
            .offset = offset,
            .bytes = image[offset..stop],
        });
    }
    return client.call(proto.Ack, proto.CoreOnly, .load_end, .{ .core = core });
}

/// Sends one image over `send(Args, method, args)` (the gui link), whose
/// response comes back by pump: same formats as loadImageCall.
fn loadImageSend(link: anytype, core: proto.Core, image: []const u8) !u32 {
    if (image.len <= proto.max_payload) {
        return link.send(proto.Load, .load, .{ .core = core, .image = image });
    }
    if (image.len > max_image) return error.Oversize;
    _ = try link.send(proto.LoadBegin, .load_begin, .{
        .core = core,
        .total_len = image.len,
        .checksum = std.hash.Crc32.hash(image),
    });
    var offset: usize = 0;
    while (offset < image.len) : (offset += proto.max_payload) {
        const stop = @min(offset + proto.max_payload, image.len);
        _ = try link.send(proto.LoadChunk, .load_chunk, .{
            .core = core,
            .offset = offset,
            .bytes = image[offset..stop],
        });
    }
    return link.send(proto.CoreOnly, .load_end, .{ .core = core });
}

const chunk_load = @This();

/// Records the calls loadImageCall makes, whatever their argument shape.
const CallMock = struct {
    seen: [64]proto.Method = undefined,
    n: usize = 0,
    total: u64 = 0,
    checksum: u32 = 0,
    offsets: [256]u64 = undefined,
    on: usize = 0,
    bytes_total: usize = 0,
    image_len: usize = 0,

    pub fn call(self: *CallMock, comptime Reply: type, comptime Args: type, method: proto.Method, args: Args) !Reply {
        self.seen[self.n] = method;
        self.n += 1;
        if (comptime @hasField(Args, "total_len")) {
            self.total = args.total_len;
            self.checksum = args.checksum;
        }
        if (comptime @hasField(Args, "offset")) {
            self.offsets[self.on] = args.offset;
            self.on += 1;
        }
        if (comptime @hasField(Args, "bytes")) self.bytes_total += args.bytes.len;
        if (comptime @hasField(Args, "image")) self.image_len = args.image.len;
        return if (Reply == proto.Ack) .{ .accepted = 1 } else undefined;
    }
};

/// Records the sends loadImageSend makes, matching the gui link's shape.
const SendMock = struct {
    seen: [64]proto.Method = undefined,
    n: usize = 0,
    total: u64 = 0,
    checksum: u32 = 0,
    offsets: [256]u64 = undefined,
    on: usize = 0,
    bytes_total: usize = 0,
    image_len: usize = 0,
    next_id: u32 = 100,

    pub fn send(self: *SendMock, comptime Args: type, comptime method: proto.Method, args: Args) !u32 {
        self.seen[self.n] = method;
        self.n += 1;
        if (comptime @hasField(Args, "total_len")) {
            self.total = args.total_len;
            self.checksum = args.checksum;
        }
        if (comptime @hasField(Args, "offset")) {
            self.offsets[self.on] = args.offset;
            self.on += 1;
        }
        if (comptime @hasField(Args, "bytes")) self.bytes_total += args.bytes.len;
        if (comptime @hasField(Args, "image")) self.image_len = args.image.len;
        self.next_id += 1;
        return self.next_id;
    }
};

test "a small image keeps the single Load wire format" {
    var mock = CallMock{};
    const ack = try chunk_load.loadImageCall(&mock, .cpu0, "hello");
    try std.testing.expectEqual(@as(u8, 1), ack.accepted);
    try std.testing.expectEqual(@as(usize, 1), mock.n);
    try std.testing.expectEqual(proto.Method.load, mock.seen[0]);
    try std.testing.expectEqual(@as(usize, 5), mock.image_len);
}

test "a small image over the gui link keeps the single Load wire format" {
    var mock = SendMock{};
    const id = try chunk_load.loadImageSend(&mock, .cpu1, "hello");
    try std.testing.expectEqual(@as(u32, 101), id);
    try std.testing.expectEqual(@as(usize, 1), mock.n);
    try std.testing.expectEqual(proto.Method.load, mock.seen[0]);
}

test "a large image streams ordered checksummed chunks and commits with load_end" {
    const image = try std.testing.allocator.alloc(u8, proto.max_payload + 1000);
    defer std.testing.allocator.free(image);
    for (image, 0..) |*byte, i| {
        byte.* = @intCast(i % 251);
    }
    var mock = CallMock{};
    const ack = try chunk_load.loadImageCall(&mock, .cpu0, image);
    try std.testing.expectEqual(@as(u8, 1), ack.accepted);
    try std.testing.expectEqual(@as(usize, 4), mock.n);
    try std.testing.expectEqual(proto.Method.load_begin, mock.seen[0]);
    try std.testing.expectEqual(proto.Method.load_chunk, mock.seen[1]);
    try std.testing.expectEqual(proto.Method.load_chunk, mock.seen[2]);
    try std.testing.expectEqual(proto.Method.load_end, mock.seen[3]);
    try std.testing.expectEqual(image.len, mock.total);
    try std.testing.expectEqual(std.hash.Crc32.hash(image), mock.checksum);
    try std.testing.expectEqual(@as(u64, 0), mock.offsets[0]);
    try std.testing.expectEqual(@as(u64, proto.max_payload), mock.offsets[1]);
    try std.testing.expectEqual(image.len, mock.bytes_total);
}

test "a large image over the gui link streams the same chunks" {
    const image = try std.testing.allocator.alloc(u8, proto.max_payload + 1);
    defer std.testing.allocator.free(image);
    @memset(image, 7);
    var mock = SendMock{};
    const id = try chunk_load.loadImageSend(&mock, .cpu0, image);
    try std.testing.expectEqual(@as(u32, 104), id);
    try std.testing.expectEqual(@as(usize, 4), mock.n);
    try std.testing.expectEqual(proto.Method.load_begin, mock.seen[0]);
    try std.testing.expectEqual(proto.Method.load_end, mock.seen[3]);
    try std.testing.expectEqual(image.len, mock.bytes_total);
}

test "an image beyond the plug cap is refused before anything is sent" {
    const image = try std.testing.allocator.alloc(u8, chunk_load.max_image + 1);
    defer std.testing.allocator.free(image);
    var mock = CallMock{};
    try std.testing.expectError(error.Oversize, chunk_load.loadImageCall(&mock, .cpu0, image));
    try std.testing.expectEqual(@as(usize, 0), mock.n);
}

test "the assembler puts the streamed chunks back together" {
    const bytes = "an image in pieces";
    var asm2 = chunk_load.Assembler{};
    try asm2.begin(std.testing.allocator, bytes.len, std.hash.Crc32.hash(bytes));
    try asm2.chunk(0, bytes[0..6]);
    try asm2.chunk(6, bytes[6..]);
    const image = try asm2.end();
    defer std.testing.allocator.free(image);
    try std.testing.expectEqualStrings(bytes, image);
    asm2.drop();
}

test "the assembler refuses a wrong checksum, out-of-order or short stream" {
    const bytes = "checksum me";
    var asm2 = chunk_load.Assembler{};
    try asm2.begin(std.testing.allocator, bytes.len, std.hash.Crc32.hash(bytes) ^ 1);
    try asm2.chunk(0, bytes);
    try std.testing.expectError(error.BadChecksum, asm2.end());
    asm2.drop();

    try asm2.begin(std.testing.allocator, bytes.len, std.hash.Crc32.hash(bytes));
    try std.testing.expectError(error.BadArgs, asm2.chunk(4, bytes[0..]));
    try std.testing.expectError(error.BadArgs, asm2.end());
    asm2.drop();

    try std.testing.expectError(error.BadArgs, asm2.begin(std.testing.allocator, 0, 0));
    try std.testing.expectError(error.BadArgs, asm2.begin(std.testing.allocator, chunk_load.max_image + 1, 0));
}
