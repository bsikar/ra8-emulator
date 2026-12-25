//! Host-free byte and state-file callbacks for `ra8_session` (ADR 0004 D20).
//! `ra8_session` never opens host directories, files, or OS paths; callers pass
//! byte slices directly or wire `ra8_host.session_files` through these hooks.
const std = @import("std");

pub const WriteStreamFn = *const fn (context: *anyopaque, writer: *std.Io.Writer) anyerror!void;

const ReadFn = *const fn (
    context: ?*anyopaque,
    io: std.Io,
    path: []const u8,
    allocator: std.mem.Allocator,
    max_bytes: usize,
) anyerror![]u8;

const WriteFn = *const fn (
    context: ?*anyopaque,
    io: std.Io,
    path: []const u8,
    stream_context: *anyopaque,
    write_stream: WriteStreamFn,
) anyerror!void;

const SaveStateFn = *const fn (
    context: ?*anyopaque,
    io: std.Io,
    dir: ?[]const u8,
    name: []const u8,
    stream_context: *anyopaque,
    write_stream: WriteStreamFn,
) anyerror!void;

const RestoreStateFn = *const fn (
    context: ?*anyopaque,
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: ?[]const u8,
    name: []const u8,
    max_bytes: usize,
) anyerror![]u8;

pub const Reader = struct {
    context: ?*anyopaque = null,
    readFn: ReadFn,

    pub fn readAlloc(
        self: Reader,
        io: std.Io,
        path: []const u8,
        allocator: std.mem.Allocator,
        max_bytes: usize,
    ) anyerror![]u8 {
        return self.readFn(self.context, io, path, allocator, max_bytes);
    }
};

pub const Writer = struct {
    context: ?*anyopaque = null,
    writeFn: WriteFn,

    pub fn writeStream(
        self: Writer,
        io: std.Io,
        path: []const u8,
        stream_context: *anyopaque,
        write_stream: WriteStreamFn,
    ) anyerror!void {
        return self.writeFn(self.context, io, path, stream_context, write_stream);
    }
};

pub const StateStore = struct {
    context: ?*anyopaque = null,
    saveFn: SaveStateFn,
    restoreFn: RestoreStateFn,

    pub fn save(
        self: StateStore,
        io: std.Io,
        dir: ?[]const u8,
        name: []const u8,
        stream_context: *anyopaque,
        write_stream: WriteStreamFn,
    ) anyerror!void {
        return self.saveFn(self.context, io, dir, name, stream_context, write_stream);
    }

    pub fn restore(
        self: StateStore,
        io: std.Io,
        allocator: std.mem.Allocator,
        dir: ?[]const u8,
        name: []const u8,
        max_bytes: usize,
    ) anyerror![]u8 {
        return self.restoreFn(self.context, io, allocator, dir, name, max_bytes);
    }
};

pub const Ops = struct {
    reader: Reader,
    writer: Writer,
    state: StateStore,
};

test "file_ops Reader and Writer forward context, paths, streams, and errors" {
    var state: MockFileOps = .{};
    const r: Reader = .{ .context = &state, .readFn = MockFileOps.readFn };
    const w: Writer = .{ .context = &state, .writeFn = MockFileOps.writeFn };
    const payload = "hello";
    try w.writeStream(std.testing.io, "out.bin", @constCast(payload), MockFileOps.streamFn);
    try std.testing.expectEqualStrings("out.bin", state.last_path);
    try std.testing.expectEqualStrings("hello", state.saved[0..state.saved_len]);
    const got = try r.readAlloc(std.testing.io, "in.bin", std.testing.allocator, 64);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("hello", got);
    try std.testing.expectError(error.StreamTooLong, r.readAlloc(std.testing.io, "in.bin", std.testing.allocator, 2));
}

test "file_ops StateStore forwards dir and name for save and restore" {
    var state: MockFileOps = .{};
    const store: StateStore = .{
        .context = &state,
        .saveFn = MockFileOps.saveFn,
        .restoreFn = MockFileOps.restoreFn,
    };
    const payload = "snap";
    try store.save(std.testing.io, "states", "cp0", @constCast(payload), MockFileOps.streamFn);
    try std.testing.expectEqualStrings("states", state.last_dir.?);
    try std.testing.expectEqualStrings("cp0", state.last_name);
    const bytes = try store.restore(std.testing.io, std.testing.allocator, null, "cp0", 32);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(?[]const u8, null), state.last_dir);
    try std.testing.expectEqualStrings("snap", bytes);
}

const MockFileOps = struct {
    saved: [32]u8 = undefined,
    saved_len: usize = 0,
    last_path: []const u8 = "",
    last_dir: ?[]const u8 = null,
    last_name: []const u8 = "",

    fn streamFn(ctx: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        const s: [*]const u8 = @ptrCast(ctx);
        const len: usize = if (s[0] == 'h') 5 else 4;
        try writer.writeAll(s[0..len]);
    }

    fn readFn(ctx: ?*anyopaque, _: std.Io, path: []const u8, alloc: std.mem.Allocator, max_bytes: usize) anyerror![]u8 {
        const self: *MockFileOps = @ptrCast(@alignCast(ctx.?));
        self.last_path = path;
        if (self.saved_len > max_bytes) return error.StreamTooLong;
        return alloc.dupe(u8, self.saved[0..self.saved_len]);
    }

    fn writeFn(ctx: ?*anyopaque, _: std.Io, path: []const u8, sctx: *anyopaque, write_stream: WriteStreamFn) anyerror!void {
        const self: *MockFileOps = @ptrCast(@alignCast(ctx.?));
        self.last_path = path;
        var out = std.Io.Writer.fixed(&self.saved);
        try write_stream(sctx, &out);
        self.saved_len = out.buffered().len;
    }

    fn saveFn(ctx: ?*anyopaque, _: std.Io, dir: ?[]const u8, name: []const u8, sctx: *anyopaque, write_stream: WriteStreamFn) anyerror!void {
        const self: *MockFileOps = @ptrCast(@alignCast(ctx.?));
        self.last_dir = dir;
        self.last_name = name;
        var out = std.Io.Writer.fixed(&self.saved);
        try write_stream(sctx, &out);
        self.saved_len = out.buffered().len;
    }

    fn restoreFn(ctx: ?*anyopaque, _: std.Io, alloc: std.mem.Allocator, dir: ?[]const u8, name: []const u8, max_bytes: usize) anyerror![]u8 {
        const self: *MockFileOps = @ptrCast(@alignCast(ctx.?));
        self.last_dir = dir;
        self.last_name = name;
        if (self.saved_len > max_bytes) return error.StreamTooLong;
        return alloc.dupe(u8, self.saved[0..self.saved_len]);
    }
};
