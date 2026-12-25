//! Read one available compiler-output chunk without blocking the control loop.
const builtin = @import("builtin");
const std = @import("std");

const pipe_pair = @import("../pipe_pair.zig");
const windows = @import("../win32.zig");

pub fn read(io: std.Io, file: std.Io.File, bytes: []u8) !?usize {
    var count = bytes.len;
    if (builtin.os.tag == .windows) {
        var available: u32 = 0;
        if (!windows.PeekNamedPipe(file.handle, null, 0, null, &available, null).toBool()) {
            return switch (std.os.windows.GetLastError()) {
                .BROKEN_PIPE, .PIPE_NOT_CONNECTED => 0,
                else => error.OutputReadFailed,
            };
        }
        if (available == 0) return null;
        count = @min(count, available);
    } else if (!try pollPosix(file.handle)) {
        return null;
    }
    var slices = [_][]u8{bytes[0..count]};
    return file.readStreaming(io, &slices) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
}

fn pollPosix(handle: std.posix.fd_t) !bool {
    if (handle < 0) return error.OutputReadFailed;
    var descriptors = [_]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&descriptors, 0) == 0) return false;
    if (descriptors[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) return error.OutputReadFailed;
    return true;
}

const pipe = @This();

test "build output polling distinguishes empty pipes from EOF and preserves bytes" {
    const ends = try pipe_pair.create(.{});
    const input: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    defer input.close(std.testing.io);
    const output: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
    var output_open = true;
    defer if (output_open) output.close(std.testing.io);
    var bytes: [32]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), try pipe.read(std.testing.io, input, &bytes));
    try output.writeStreamingAll(std.testing.io, "output");
    const got = (try pipe.read(std.testing.io, input, &bytes)).?;
    try std.testing.expectEqualStrings("output", bytes[0..got]);
    output.close(std.testing.io);
    output_open = false;
    try std.testing.expectEqual(@as(?usize, 0), try pipe.read(std.testing.io, input, &bytes));
    if (builtin.os.tag != .windows) {
        const bad: std.Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };
        try std.testing.expectError(error.OutputReadFailed, pipe.read(std.testing.io, bad, &bytes));
    }
}
