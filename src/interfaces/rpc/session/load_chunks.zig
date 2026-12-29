//! The chunked load protocol (RA8EMU-1174, hardened in RA8EMU-1503): an image
//! larger than one payload streams in ordered, checksummed chunks and commits
//! through the same session load call a single Load takes. Buffers grow lazily
//! geometrically from 256 KiB instead of pre-allocating upfront, cap at 16 MiB by
//! default (configurable up to 64 MiB), allow 1 in-flight upload per peer, and
//! expire after 30s of inactivity.
const std = @import("std");

const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");

const Ack = handlers.Ack;
const Context = handlers.Context;

/// Default maximum image size for one chunked load (16 MiB; configurable up to 64 MiB).
pub const default_max_image: u64 = 16 * 1024 * 1024;
/// Hard ceiling for configurable image size (64 MiB).
pub const hard_max_image: u64 = 64 * 1024 * 1024;
/// Default cap exported for callers and tests.
pub const max_image: u64 = default_max_image;
/// Lazy backing buffer allocation granularity (256 KiB).
pub const growth_step: usize = 256 * 1024;
/// Upload inactivity timeout before dropping an abandoned transfer (30s).
pub const inactivity_timeout_ns: u64 = 30 * std.time.ns_per_s;

/// Assembles a chunked load between load_begin and load_end (RA8EMU-1174, RA8EMU-1503).
pub const Assembler = struct {
    gpa: std.mem.Allocator = undefined,
    core: proto.Core = .cpu0,
    buffer: []u8 = &.{},
    total_len: usize = 0,
    got: usize = 0,
    checksum: u32 = 0,
    max_bytes: u64 = default_max_image,
    last_activity_ns: u64 = 0,
    has_clock: bool = false,

    /// Configure the per-assembler maximum image cap (1..=64 MiB).
    pub fn setMaxBytes(self: *Assembler, limit: u64) !void {
        if (limit == 0 or limit > hard_max_image) return error.BadArgs;
        self.max_bytes = limit;
    }

    pub fn isActive(self: *const Assembler) bool {
        return self.total_len != 0;
    }

    /// Drop an in-flight upload if inactive for at least `inactivity_timeout_ns`.
    pub fn expireIfIdle(self: *Assembler, now_ns: u64) bool {
        if (!self.isActive() or !self.has_clock) return false;
        if (now_ns < self.last_activity_ns) return false;
        if (now_ns - self.last_activity_ns < inactivity_timeout_ns) return false;
        self.drop();
        return true;
    }

    /// Starts a fresh assembly for cpu0; allocates 0 bytes until chunks arrive.
    pub fn begin(self: *Assembler, gpa: std.mem.Allocator, total_len: u64, checksum: u32) !void {
        return self.beginForAt(gpa, .cpu0, total_len, checksum, null);
    }

    pub fn beginFor(self: *Assembler, gpa: std.mem.Allocator, core: proto.Core, total_len: u64, checksum: u32) !void {
        return self.beginForAt(gpa, core, total_len, checksum, null);
    }

    pub fn beginForAt(
        self: *Assembler,
        gpa: std.mem.Allocator,
        core: proto.Core,
        total_len: u64,
        checksum: u32,
        now_ns: ?u64,
    ) !void {
        if (now_ns) |now| _ = self.expireIfIdle(now);
        if (self.isActive()) return error.UploadInFlight;
        const limit = @min(self.max_bytes, hard_max_image);
        if (total_len == 0 or total_len > limit) return error.BadArgs;
        self.gpa = gpa;
        self.core = core;
        self.buffer = &.{};
        self.total_len = @intCast(total_len);
        self.got = 0;
        self.checksum = checksum;
        self.has_clock = now_ns != null;
        self.last_activity_ns = now_ns orelse 0;
    }

    /// Copies the next chunk. Chunks arrive in order, growing lazily and geometrically from 256 KiB.
    pub fn chunk(self: *Assembler, offset: u64, bytes: []const u8) !void {
        return self.chunkAt(offset, bytes, null);
    }

    pub fn chunkAt(self: *Assembler, offset: u64, bytes: []const u8, now_ns: ?u64) !void {
        if (now_ns) |now| if (self.expireIfIdle(now)) return error.UploadTimeout;
        if (!self.isActive() or offset != self.got or bytes.len == 0) return error.BadArgs;
        if (bytes.len > self.total_len - self.got) return error.BadArgs;
        const needed = self.got + bytes.len;
        try self.ensureCapacity(needed);
        @memcpy(self.buffer[self.got..][0..bytes.len], bytes);
        self.got = needed;
        if (now_ns) |now| {
            self.has_clock = true;
            self.last_activity_ns = now;
        }
    }

    fn ensureCapacity(self: *Assembler, needed: usize) !void {
        if (needed <= self.buffer.len) return;
        const aligned = std.mem.alignForward(usize, needed, growth_step);
        const doubled = self.buffer.len *| 2;
        const next_cap = @min(self.total_len, @max(aligned, doubled));
        self.buffer = if (self.buffer.len == 0)
            try self.gpa.alloc(u8, next_cap)
        else
            try self.gpa.realloc(self.buffer, next_cap);
    }

    /// Verifies and hands the assembled image over. The caller frees it
    /// with the allocator the server was opened with.
    pub fn end(self: *Assembler) ![]u8 {
        return self.endAt(null);
    }

    pub fn endAt(self: *Assembler, now_ns: ?u64) ![]u8 {
        if (now_ns) |now| if (self.expireIfIdle(now)) return error.UploadTimeout;
        if (!self.isActive() or self.got != self.total_len or self.buffer.len != self.total_len) {
            return error.BadArgs;
        }
        if (std.hash.Crc32.hash(self.buffer) != self.checksum) {
            self.drop();
            return error.BadChecksum;
        }
        const image = self.buffer;
        self.resetState();
        return image;
    }

    /// Frees any in-flight assembly; safe when nothing is in flight.
    pub fn drop(self: *Assembler) void {
        if (self.buffer.len != 0) self.gpa.free(self.buffer);
        self.resetState();
    }

    fn resetState(self: *Assembler) void {
        self.buffer = &.{};
        self.total_len = 0;
        self.got = 0;
        self.checksum = 0;
        self.last_activity_ns = 0;
        self.has_clock = false;
    }
};

fn nowOf(context: *const Context) ?u64 {
    const clk = context.host_clock orelse return null;
    return clk.nowFn(clk.context);
}

pub fn loadBegin(context: *Context, args: proto.LoadBegin) Ack {
    if ((context.session == null and args.core != .cpu0) or
        (context.session != null and !context.session.?.hasCore(handlers.core(args.core))))
    {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    const gpa = context.gpa orelse return .{ .err = .bad_args };
    context.chunks.beginForAt(gpa, args.core, args.total_len, args.checksum, nowOf(context)) catch {
        return .{ .err = .bad_args };
    };
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn loadChunk(context: *Context, args: proto.LoadChunk) Ack {
    if ((context.session == null and args.core != .cpu0) or
        (context.session != null and !context.session.?.hasCore(handlers.core(args.core))))
    {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    if (context.chunks.isActive() and context.chunks.core != args.core) return .{ .err = .bad_args };
    context.chunks.chunkAt(args.offset, args.bytes, nowOf(context)) catch return .{ .err = .bad_args };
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
    if (context.chunks.isActive() and context.chunks.core != args.core) return .{ .err = .bad_args };
    const image = context.chunks.endAt(nowOf(context)) catch return .{ .err = .bad_args };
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
    try std.testing.expect(!asm2.isActive());

    try asm2.begin(std.testing.allocator, bytes.len, std.hash.Crc32.hash(bytes));
    try std.testing.expectError(error.BadArgs, asm2.chunk(4, bytes[0..]));
    try std.testing.expectError(error.BadArgs, asm2.end());
    asm2.drop();

    try std.testing.expectError(error.BadArgs, asm2.begin(std.testing.allocator, 0, 0));
    try std.testing.expectError(error.BadArgs, asm2.begin(std.testing.allocator, chunk_load.max_image + 1, 0));
}

test "load_begin allocates zero bytes lazily, grows in 256 KiB steps, caps at 16 MiB default, and enforces 1-in-flight + 30s timeout" {
    var asm2 = chunk_load.Assembler{};
    defer asm2.drop();

    try std.testing.expectError(error.BadArgs, asm2.begin(std.testing.allocator, hard_max_image, 0));
    try asm2.setMaxBytes(hard_max_image);
    try std.testing.expectError(error.BadArgs, asm2.setMaxBytes(hard_max_image + 1));

    try asm2.beginForAt(std.testing.failing_allocator, .cpu0, hard_max_image, 0, 1_000);
    try std.testing.expectEqual(@as(usize, 0), asm2.buffer.len);
    try std.testing.expectError(
        error.UploadInFlight,
        asm2.beginForAt(std.testing.allocator, .cpu0, 16, 0, 2_000),
    );
    try std.testing.expectError(
        error.UploadTimeout,
        asm2.chunkAt(0, "a", 1_000 + inactivity_timeout_ns),
    );
    try std.testing.expect(!asm2.isActive());

    const total = growth_step + 100;
    const payload = try std.testing.allocator.alloc(u8, total);
    defer std.testing.allocator.free(payload);
    for (payload, 0..) |*b, i| {
        b.* = @intCast(i % 251);
    }

    try asm2.beginForAt(std.testing.allocator, .cpu0, total, std.hash.Crc32.hash(payload), 10_000);
    try std.testing.expectEqual(@as(usize, 0), asm2.buffer.len);
    try asm2.chunkAt(0, payload[0..1000], 11_000);
    try std.testing.expectEqual(growth_step, asm2.buffer.len);
    try asm2.chunkAt(1000, payload[1000..growth_step], 12_000);
    try std.testing.expectEqual(growth_step, asm2.buffer.len);
    try asm2.chunkAt(growth_step, payload[growth_step..], 13_000);
    try std.testing.expectEqual(total, asm2.buffer.len);
    const assembled = try asm2.endAt(14_000);
    defer std.testing.allocator.free(assembled);
    try std.testing.expectEqualSlices(u8, payload, assembled);
}

test "assembler grows backing buffer geometrically instead of linear 256 KiB steps" {
    const total = 8 * growth_step; // 2 MiB
    const payload = try std.testing.allocator.alloc(u8, total);
    defer std.testing.allocator.free(payload);
    for (payload, 0..) |*b, i| {
        b.* = @intCast((i * 13 + 7) & 0xFF);
    }

    var asm2 = chunk_load.Assembler{};
    defer asm2.drop();
    try asm2.begin(std.testing.allocator, total, std.hash.Crc32.hash(payload));

    var caps: [8]usize = undefined;
    var cap_count: usize = 0;
    var prev_cap: usize = 0;
    const step = growth_step / 2;
    var off: usize = 0;
    while (off < total) : (off += step) {
        try asm2.chunk(off, payload[off .. off + step]);
        if (asm2.buffer.len != prev_cap) {
            caps[cap_count] = asm2.buffer.len;
            cap_count += 1;
            prev_cap = asm2.buffer.len;
        }
    }

    try std.testing.expectEqualSlices(
        usize,
        &.{ growth_step, 2 * growth_step, 4 * growth_step, 8 * growth_step },
        caps[0..cap_count],
    );
    const assembled = try asm2.end();
    defer std.testing.allocator.free(assembled);
    try std.testing.expectEqualSlices(u8, payload, assembled);
}
