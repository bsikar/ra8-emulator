//! Host handles as the byte sources the board's models read (ADR 0004):
//! the CLI opens them through the host library and hands each model only
//! the interface it declares.
const std = @import("std");

const ByteSource = @import("ra8_chip").periph.byte_source.ByteSource;
const host_read = @import("ra8_host").read;
const ra8_host = @import("ra8_host");

/// The byte source that reads `handle` without waiting.
pub fn of(handle: host_read.Handle) ByteSource {
    return .{ .context = host_read.word(handle), .readFn = host_read.readWord };
}

/// The process's own stdin, for `--console`.
pub fn stdin() ByteSource {
    return of(host_read.stdin());
}

/// PATH, a file or a FIFO, opened without blocking, so a FIFO with no
/// writer yet does not hold up the run. `flag` leads the complaint.
pub fn open(io: std.Io, flag: []const u8, path: []const u8) !ByteSource {
    const handle = host_read.open(io, path) catch |err| {
        std.debug.print("{s}{s}: {s}\n", .{ flag, path, @errorName(err) });
        return err;
    };
    return of(handle);
}

test "a host pipe read through its byte source" {
    const ends = try ra8_host.pipe_pair.create(.{ .nonblocking = true });
    defer ra8_host.read.close(ends[0]);
    const source = of(ends[0]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), source.read(&bytes));
    const end: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
    try end.writeStreamingAll(std.testing.io, "ok");
    try std.testing.expectEqual(@as(?usize, 2), source.read(&bytes));
    try std.testing.expectEqualStrings("ok", bytes[0..2]);
    ra8_host.read.close(ends[1]);
    try std.testing.expectEqual(@as(?usize, 0), source.read(&bytes));
}

test "a missing touch file is refused at open" {
    try std.testing.expectError(error.FileNotFound, open(std.testing.io, "--touch @", "/nonexistent/ra8-touch"));
}
