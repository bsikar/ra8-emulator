//! Host file and confined state-file operations for `ra8_session` (ADR 0004
//! D20, RA8EMU-1175). `ra8_session` declares structural callback types in
//! `file_ops.zig`; applications and host tests fill them from here so nothing
//! inside `src/session/` touches `std.Io.Dir`, `std.Io.File`, or `std.posix`.
const builtin = @import("builtin");
const std = @import("std");

/// Validate that `path` is a bare file name: non-empty, no `/` or `\`, no drive
/// colon `:`, no NUL byte, and neither `.` nor `..`.
pub fn bareName(path: []const u8) !void {
    if (path.len == 0) return error.BadStatePath;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.BadStatePath;
    }
    if (std.mem.indexOfAny(u8, path, "/\\:") != null) return error.BadStatePath;
    if (std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "..")) return error.BadStatePath;
}

/// Create `dir_path` under `root` and restrict permissions to owner-only
/// (`0o700`) on every POSIX target. Windows has no mode bits and is skipped.
/// The chmod is relative to `root`, and its failure is returned.
pub fn harden(io: std.Io, root: std.Io.Dir, dir_path: []const u8) !void {
    try root.createDirPath(io, dir_path);
    if (comptime builtin.os.tag == .windows or std.posix.mode_t == u0) return;
    try root.setFilePermissions(io, dir_path, .fromMode(0o700), .{});
}

fn dirOf(context: ?*anyopaque) std.Io.Dir {
    if (context) |ptr| {
        const dir: *const std.Io.Dir = @ptrCast(@alignCast(ptr));
        return dir.*;
    }
    return std.Io.Dir.cwd();
}

pub fn readAlloc(
    context: ?*anyopaque,
    io: std.Io,
    path: []const u8,
    allocator: std.mem.Allocator,
    max_bytes: usize,
) anyerror![]u8 {
    return dirOf(context).readFileAlloc(io, path, allocator, .limited(max_bytes));
}

pub fn writeStream(
    context: ?*anyopaque,
    io: std.Io,
    path: []const u8,
    stream_context: *anyopaque,
    write_stream: *const fn (*anyopaque, *std.Io.Writer) anyerror!void,
) anyerror!void {
    var out = try dirOf(context).createFile(io, path, .{});
    defer out.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = out.writer(io, &buffer);
    try write_stream(stream_context, &file_writer.interface);
    try file_writer.interface.flush();
}

pub fn saveState(
    context: ?*anyopaque,
    io: std.Io,
    dir: ?[]const u8,
    name: []const u8,
    stream_context: *anyopaque,
    write_stream: *const fn (*anyopaque, *std.Io.Writer) anyerror!void,
) anyerror!void {
    try bareName(name);
    const root = dirOf(context);
    const gpa = std.heap.page_allocator;
    const full = if (dir) |d| try std.fs.path.join(gpa, &.{ d, name }) else try gpa.dupe(u8, name);
    defer gpa.free(full);
    if (dir) |d| {
        if (d.len == 0) return error.BadStatePath;
        try harden(io, root, d);
    }
    const temp = try std.mem.concat(gpa, u8, &.{ full, ".tmp" });
    defer gpa.free(temp);
    var committed = false;
    defer if (!committed) {
        root.deleteFile(io, temp) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("session_files: failed to remove temp {s}: {t}", .{ temp, err }),
        };
    };
    {
        const perms: std.Io.File.Permissions = if (comptime builtin.os.tag == .windows or std.posix.mode_t == u0)
            .default_file
        else
            .fromMode(0o600);
        var out = try root.createFile(io, temp, .{ .permissions = perms });
        defer out.close(io);
        var buffer: [4096]u8 = undefined;
        var file_writer = out.writer(io, &buffer);
        try write_stream(stream_context, &file_writer.interface);
        try file_writer.interface.flush();
    }
    try root.rename(temp, root, full, io);
    committed = true;
}

pub fn restoreState(
    context: ?*anyopaque,
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: ?[]const u8,
    name: []const u8,
    max_bytes: usize,
) anyerror![]u8 {
    try bareName(name);
    if (dir) |d| if (d.len == 0) return error.BadStatePath;
    const root = dirOf(context);
    const full = if (dir) |d| try std.fs.path.join(allocator, &.{ d, name }) else try allocator.dupe(u8, name);
    defer allocator.free(full);
    return root.readFileAlloc(io, full, allocator, .limited(max_bytes));
}

pub fn reader(comptime R: type) R {
    return .{ .context = null, .readFn = readAlloc };
}

pub fn readerInDir(comptime R: type, dir: *const std.Io.Dir) R {
    return .{ .context = @constCast(dir), .readFn = readAlloc };
}

pub fn writer(comptime W: type) W {
    return .{ .context = null, .writeFn = writeStream };
}

pub fn writerInDir(comptime W: type, dir: *const std.Io.Dir) W {
    return .{ .context = @constCast(dir), .writeFn = writeStream };
}

pub fn cwd(comptime Ops: type) Ops {
    return .{
        .reader = .{ .context = null, .readFn = readAlloc },
        .writer = .{ .context = null, .writeFn = writeStream },
        .state = .{ .context = null, .saveFn = saveState, .restoreFn = restoreState },
    };
}

pub fn inDir(comptime Ops: type, dir: *const std.Io.Dir) Ops {
    return .{
        .reader = .{ .context = @constCast(dir), .readFn = readAlloc },
        .writer = .{ .context = @constCast(dir), .writeFn = writeStream },
        .state = .{ .context = @constCast(dir), .saveFn = saveState, .restoreFn = restoreState },
    };
}

fn writeLiteral(ctx: *anyopaque, out: *std.Io.Writer) anyerror!void {
    const text: *const []const u8 = @ptrCast(@alignCast(ctx));
    try out.writeAll(text.*);
}

fn writeFail(_: *anyopaque, out: *std.Io.Writer) anyerror!void {
    try out.writeAll("partial");
    return error.InjectedWriteFailure;
}

test "bareName rejects path separators, dot entries, NUL, and control characters" {
    try bareName("snapshot.bin");
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "c:foo", "bad\x00name", "line\nfeed", "tab\tchar", "del\x7f" }) |bad| {
        try std.testing.expectError(error.BadStatePath, bareName(bad));
    }
}

test "saveState and restoreState enforce atomic rename, permissions, caps, and temp cleanup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ctx: *anyopaque = @ptrCast(&tmp.dir);
    var first: []const u8 = "state-v1";
    try saveState(ctx, std.testing.io, "sub/state", "snap.bin", @ptrCast(&first), writeLiteral);

    const restored = try restoreState(ctx, std.testing.io, std.testing.allocator, "sub/state", "snap.bin", 64);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("state-v1", restored);

    try std.testing.expectError(
        error.StreamTooLong,
        restoreState(ctx, std.testing.io, std.testing.allocator, "sub/state", "snap.bin", 4),
    );
    try std.testing.expectError(
        error.BadStatePath,
        saveState(ctx, std.testing.io, "", "snap.bin", @ptrCast(&first), writeLiteral),
    );
    try std.testing.expectError(
        error.BadStatePath,
        restoreState(ctx, std.testing.io, std.testing.allocator, "", "snap.bin", 64),
    );

    if (comptime builtin.os.tag != .windows and std.posix.mode_t != u0) {
        const dstat = try tmp.dir.statFile(std.testing.io, "sub/state", .{});
        try std.testing.expectEqual(@as(u32, 0o700), @backingInt(dstat.permissions) & 0o777);
        const fstat = try tmp.dir.statFile(std.testing.io, "sub/state/snap.bin", .{});
        try std.testing.expectEqual(@as(u32, 0o600), @backingInt(fstat.permissions) & 0o777);
    }

    // Failing stream must remove .tmp and preserve the previously committed snapshot.
    try std.testing.expectError(
        error.InjectedWriteFailure,
        saveState(ctx, std.testing.io, "sub/state", "snap.bin", @ptrCast(&first), writeFail),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "sub/state/snap.bin.tmp", .{}));
    const preserved = try restoreState(ctx, std.testing.io, std.testing.allocator, "sub/state", "snap.bin", 64);
    defer std.testing.allocator.free(preserved);
    try std.testing.expectEqualStrings("state-v1", preserved);
}

test "writeStream and readAlloc round-trip relative to dir context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ctx: *anyopaque = @ptrCast(&tmp.dir);
    var payload: []const u8 = "hello-session";
    try writeStream(ctx, std.testing.io, "blob.dat", @ptrCast(&payload), writeLiteral);
    const got = try readAlloc(ctx, std.testing.io, "blob.dat", std.testing.allocator, 64);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("hello-session", got);
}
