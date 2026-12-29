//! Non-blocking host socket accumulator and bounded writer for the USB/IP bridge.
const builtin = @import("builtin");
const std = @import("std");

const session = @import("session.zig");
const sock_ready = @import("ra8_host").sock.ready;
const wire = @import("wire.zig");

pub const Phase = enum { op, urb };
pub const ReadOutcome = union(enum) { bytes: usize, would_block, eof, err };

/// Non-blocking accumulator for one accepted host, kept from the operation
/// phase into the URB phase so any pipelined bytes stay intact.
pub const Conn = struct {
    stream: std.Io.net.Stream,
    phase: Phase = .op,
    accepted_ms: i64,
    peer_eof: bool = false,
    in_len: usize = 0,
    discard_left: u32 = 0,
    discard_seq: ?u32 = null,
    in_buf: [buffer_len]u8 = undefined,
    wbuf: [buffer_len]u8 = undefined,

    /// Room for a header and the largest URB's data.
    pub const buffer_len = 2 * session.max_length;

    pub fn consume(self: *Conn, count: usize) void {
        const rest = self.in_len - count;
        if (rest > 0) std.mem.copyForwards(u8, self.in_buf[0..rest], self.in_buf[count..self.in_len]);
        self.in_len = rest;
    }

    pub fn drainDiscard(self: *Conn, writer: *std.Io.Writer) bool {
        const drop = @min(self.in_len, @as(usize, self.discard_left));
        if (drop > 0) {
            self.consume(drop);
            self.discard_left -= @intCast(drop);
        }
        if (self.discard_left != 0) return true;
        if (self.discard_seq) |seq| {
            var out: [wire.basic_len]u8 = undefined;
            wire.retSubmit(&out, seq, session.emsgsize, 0);
            writer.writeAll(&out) catch return false;
            self.discard_seq = null;
        }
        return true;
    }
};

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
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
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

fn finishWindowsRead(total: usize, fallback: ReadOutcome) ReadOutcome {
    return if (total > 0) .{ .bytes = total } else fallback;
}

fn readNonBlockingWindows(io: std.Io, handle: std.posix.socket_t, dst: []u8) ReadOutcome {
    var total: usize = 0;
    while (total < dst.len) {
        const ready = sock_ready.wait(io, handle, 0) catch return finishWindowsRead(total, .err);
        if (!ready.any()) return finishWindowsRead(total, .would_block);
        var byte: [1]u8 = undefined;
        const got = sock_ready.takeByte(io, handle, &byte, false) orelse return finishWindowsRead(total, .err);
        if (got == 0) return finishWindowsRead(total, .eof);
        dst[total] = byte[0];
        total += 1;
    }
    return .{ .bytes = total };
}

fn readNonBlockingPosix(handle: std.posix.socket_t, dst: []u8) ReadOutcome {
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

pub fn readNonBlocking(io: std.Io, handle: std.posix.socket_t, dst: []u8) ReadOutcome {
    if (dst.len == 0) return .would_block;
    if (builtin.os.tag == .windows) return readNonBlockingWindows(io, handle, dst);
    return readNonBlockingPosix(handle, dst);
}
