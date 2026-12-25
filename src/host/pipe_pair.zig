//! Anonymous byte pipes for host transports and their test fixtures.
const builtin = @import("builtin");
const std = @import("std");

const read = @import("read.zig");
const win32 = @import("win32.zig");

pub const Options = struct { nonblocking: bool = false };

/// Returns the read end followed by the write end; close both with read.close.
/// POSIX can mark the handles nonblocking. Windows callers poll through
/// read.read or a transport's readiness check before reading the pipe.
pub fn create(options: Options) ![2]std.posix.fd_t {
    if (builtin.os.tag != .windows) {
        return std.Io.Threaded.pipe2(.{ .NONBLOCK = options.nonblocking, .CLOEXEC = true });
    }
    var ends: [2]std.posix.fd_t = undefined;
    if (!win32.CreatePipe(&ends[0], &ends[1], null, 0).toBool()) return error.PipeFailed;
    return ends;
}

const pipe_pair = @This();

test "a pipe pair starts idle, delivers bytes and ends when its writer closes" {
    const ends = try pipe_pair.create(.{ .nonblocking = true });
    defer read.close(ends[0]);
    var writer_open = true;
    defer if (writer_open) read.close(ends[1]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), read.read(ends[0], &bytes));
    const writer: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
    try writer.writeStreamingAll(std.testing.io, "pipe");
    try std.testing.expectEqual(@as(?usize, 4), read.read(ends[0], &bytes));
    try std.testing.expectEqualStrings("pipe", bytes[0..4]);
    read.close(ends[1]);
    writer_open = false;
    try std.testing.expectEqual(@as(?usize, 0), read.read(ends[0], &bytes));
    if (builtin.os.tag != .windows) {
        const flags = std.c.fcntl(ends[0], std.c.F.GETFD);
        try std.testing.expect(flags >= 0 and (flags & std.c.FD_CLOEXEC) != 0);
    }
}
