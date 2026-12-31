//! A read of a host handle that never holds up the run (RA8EMU-725).
//!
//! Host stdin under `--console` and the `--touch @PATH` source are polled at
//! board boundaries, so a read with nothing waiting has to come back at once.
//! On POSIX that is poll() with a zero timeout ahead of the read. Windows has
//! no poll() for pipes or files, so there the handle goes through the camera
//! pipe's reader (camera/pipe/windows.zig): PeekNamedPipe for a pipe, and a plain
//! read for a file, which never waits. An interactive Windows console is
//! neither, and goes through console.zig (RA8EMU-723).
const builtin = @import("builtin");
const std = @import("std");

const host_console = @import("console.zig");
const pipe_pair = @import("pipe_pair.zig");
const pipe_windows = @import("camera/pipe/windows.zig");

pub const Handle = std.posix.fd_t;
const is_windows = builtin.os.tag == .windows;

/// Standard input's handle, asked for at run time: on Windows it is a
/// HANDLE the process inherits, not descriptor 0.
pub fn stdin() Handle {
    return std.Io.File.stdin().handle;
}

/// Open PATH, a file or a FIFO, for reading. On POSIX the open does not
/// block, so a FIFO with no writer yet does not hold up the run; std.Io
/// has no non-blocking open, so POSIX goes to open(2) directly.
pub fn open(io: std.Io, path: []const u8) !Handle {
    if (is_windows) {
        return (try std.Io.Dir.cwd().openFile(io, path, .{})).handle;
    } else return openNonBlocking(path);
}

/// Open PATH for non-blocking reading only when it refers to a POSIX FIFO.
/// Rejects regular files and devices via fstat/statx to prevent host file reads.
pub fn openFifo(path: []const u8) !Handle {
    if (is_windows) return error.Unsupported;
    const fd = try openNonBlocking(path);
    errdefer close(fd);
    if (!isFifo(fd)) return error.NotAFifo;
    return fd;
}

/// True when `handle` is a POSIX FIFO or anonymous pipe (`S_ISFIFO`).
pub fn isFifo(handle: Handle) bool {
    if (is_windows) return false;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS) {
            return false;
        }
        return (st.mode & linux.S.IFMT) == linux.S.IFIFO;
    }
    var st: std.posix.Stat = undefined;
    if (std.c.fstat(handle, &st) != 0) return false;
    return (st.mode & std.posix.S.IFMT) == std.posix.S.IFIFO;
}

fn openNonBlocking(path: []const u8) !Handle {
    const z = try std.posix.toPosixPath(path);
    while (true) {
        const rc = std.posix.system.open(&z, .{ .NONBLOCK = true, .CLOEXEC = true }, @as(c_uint, 0));
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            .ISDIR => return error.IsDir,
            else => return error.OpenFailed,
        }
    }
}

/// A handle as the one word a model's byte source carries (ADR 0004): the
/// application pairs it with readWord, so no model holds a host type.
pub fn word(handle: Handle) usize {
    return if (is_windows) @intFromPtr(handle) else @as(u32, @bitCast(handle));
}

/// read() for a handle given as word(): a byte source's read function.
pub fn readWord(context: usize, into: []u8) ?usize {
    const handle: Handle = if (is_windows) @ptrFromInt(context) else @bitCast(@as(u32, @truncate(context)));
    return read(handle, into);
}

/// Close a handle from open() or a pipe. 0.17 has no std.posix.close;
/// libc is always linked, so POSIX calls close(2) directly.
pub fn close(handle: Handle) void {
    if (is_windows) {
        std.os.windows.CloseHandle(handle);
    } else _ = std.c.close(handle);
}

/// Read what is waiting on `handle` into `into`. Null means nothing is
/// waiting (or the read failed) and the caller asks again next boundary;
/// 0 means end of input; anything else is the count read.
pub fn read(handle: Handle, into: []u8) ?usize {
    if (is_windows) {
        if (host_console.isConsole(handle)) return host_console.read(handle, into);
        return pipe_windows.readNow(handle, true, into) catch null;
    } else return readPosix(handle, into);
}

fn readPosix(handle: Handle, into: []u8) ?usize {
    var fds = [_]std.posix.pollfd{
        .{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const ready = std.posix.poll(&fds, 0) catch return null;
    // A pipe whose writer has gone reports HUP, not IN; the read then
    // returns 0 so the caller can stop polling.
    const wake = std.posix.POLL.IN | std.posix.POLL.HUP;
    if (ready == 0 or fds[0].revents & wake == 0) return null;
    return std.posix.read(handle, into) catch null;
}

const self_mod = @This();

/// Writes all of `bytes` to a pipe end, as the host side of the test.
fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
    const end: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try end.writeStreamingAll(std.testing.io, bytes);
}

test "an idle pipe reads as nothing waiting, not as the end" {
    const ends = try pipe_pair.create(.{});
    defer self_mod.close(ends[0]);
    defer self_mod.close(ends[1]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), self_mod.read(ends[0], &bytes));
}

test "bytes waiting on a pipe are read, then its closed writer reads as the end" {
    const ends = try pipe_pair.create(.{});
    defer self_mod.close(ends[0]);
    try send(ends[1], "ok");
    self_mod.close(ends[1]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 2), self_mod.read(ends[0], &bytes));
    try std.testing.expectEqualStrings("ok", bytes[0..2]);
    try std.testing.expectEqual(@as(?usize, 0), self_mod.read(ends[0], &bytes));
}

test "a file opened by path reads its contents and then the end" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "touch.txt", .data = "1,2\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try dir.dir.realPathFile(std.testing.io, "touch.txt", &path_buf)];
    const handle = try self_mod.open(std.testing.io, path);
    defer self_mod.close(handle);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 4), self_mod.read(handle, &bytes));
    try std.testing.expectEqual(@as(?usize, 0), self_mod.read(handle, &bytes));
}

test "openFifo rejects regular files and isFifo accepts POSIX pipes" {
    if (is_windows) return error.SkipZigTest;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "regular.txt", .data = "secret" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try dir.dir.realPathFile(std.testing.io, "regular.txt", &path_buf)];
    try std.testing.expectError(error.NotAFifo, self_mod.openFifo(path));

    const ends = try pipe_pair.create(.{});
    defer self_mod.close(ends[0]);
    defer self_mod.close(ends[1]);
    try std.testing.expect(self_mod.isFifo(ends[0]));
}
