//! Non-blocking socket read and bounded-deadline buffered write helpers for
//! `src/interfaces/usbip/bridge.zig`.
const builtin = @import("builtin");
const std = @import("std");

const sock_ready = @import("ra8_host").sock.ready;

pub const ReadOutcome = union(enum) { bytes: usize, would_block, eof, err };

/// Buffered writer over a host socket with a finite send deadline per flush.
pub const SocketWriter = struct {
    io: std.Io,
    handle: std.posix.socket_t,
    timeout_ms: u32,
    writer: std.Io.Writer,

    pub fn init(io: std.Io, handle: std.posix.socket_t, buffer: []u8, timeout_ms: u32) SocketWriter {
        return .{
            .io = io,
            .handle = handle,
            .timeout_ms = timeout_ms,
            .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } },
        };
    }

    fn send(self: *const SocketWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        sock_ready.sendAll(self.io, self.handle, bytes, self.timeout_ms) catch return error.WriteFailed;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SocketWriter = @fieldParentPtr("writer", writer);
        try self.send(writer.buffered());
        writer.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |part| {
            try self.send(part);
            written += part.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.send(last);
            written += last.len;
        }
        return written;
    }
};

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

pub fn readable(io: std.Io, handle: std.posix.socket_t) bool {
    const ready = sock_ready.wait(io, handle, 0) catch return false;
    return ready.any();
}

pub fn readNonBlocking(io: std.Io, handle: std.posix.socket_t, dst: []u8) ReadOutcome {
    if (dst.len == 0) return .would_block;
    if (builtin.os.tag == .windows) return readWindows(io, handle, dst);
    const flags: c_int = @intCast(std.posix.MSG.DONTWAIT);
    while (true) {
        const got = std.c.recv(handle, dst.ptr, dst.len, flags);
        if (got > 0) return .{ .bytes = @intCast(got) };
        if (got == 0) return .eof;
        const err = std.c.errno(got);
        if (err == .INTR) continue;
        return if (err == .AGAIN) .would_block else .err;
    }
}

fn finishWindows(total: usize, fallback: ReadOutcome) ReadOutcome {
    return if (total > 0) .{ .bytes = total } else fallback;
}

fn readWindows(io: std.Io, handle: std.posix.socket_t, dst: []u8) ReadOutcome {
    var total: usize = 0;
    while (total < dst.len) {
        const ready = sock_ready.wait(io, handle, 0) catch return finishWindows(total, .err);
        if (!ready.any()) return finishWindows(total, .would_block);
        var byte: [1]u8 = undefined;
        const got = sock_ready.takeByte(io, handle, &byte, false) orelse return finishWindows(total, .err);
        if (got == 0) return finishWindows(total, .eof);
        dst[total] = byte[0];
        total += 1;
    }
    return .{ .bytes = total };
}
