//! Whether a socket has bytes waiting or its peer hung up (RA8EMU-828).
//! POSIX uses poll; Windows uses native AFD operations on std.Io.net handles.
const builtin = @import("builtin");
const std = @import("std");

const afd = @import("afd.zig");
const socket_flags = @import("../socket_flags.zig");

pub const Handle = std.posix.fd_t;

pub const Ready = struct {
    readable: bool = false,
    hung_up: bool = false,

    /// True when a read will not block.
    pub fn any(self: Ready) bool {
        return self.readable or self.hung_up;
    }
};

/// Wait up to `ms` (0 checks without waiting) for `handle` to turn ready.
pub fn wait(io: std.Io, handle: Handle, ms: i32) error{SystemResources}!Ready {
    if (builtin.os.tag == .windows) {
        const got = afd.wait(io, handle, ms) catch return error.SystemResources;
        return .{ .readable = got.readable, .hung_up = got.hung_up };
    }
    const posix = std.posix;
    if (handle < 0) return .{ .readable = false, .hung_up = true };
    var fds = [_]posix.pollfd{.{ .fd = handle, .events = posix.POLL.IN, .revents = 0 }};
    _ = posix.poll(&fds, ms) catch return error.SystemResources;
    const got = fds[0].revents;
    const closed = posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL;
    return .{ .readable = got & posix.POLL.IN != 0, .hung_up = got & closed != 0 };
}

/// Reads (or with `peek`, looks at) one byte without consuming more; null
/// when the receive fails, 0 when the peer hung up (RA8EMU-943).
pub fn takeByte(io: std.Io, handle: Handle, byte: *[1]u8, peek: bool) ?usize {
    if (builtin.os.tag == .windows) {
        return afd.receive(
            io,
            handle,
            byte,
            peek,
            .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } },
        ) catch null;
    }
    const flags = @as(c_int, if (peek) @intCast(std.posix.MSG.PEEK) else 0) |
        @as(c_int, @intCast(std.posix.MSG.DONTWAIT));
    while (true) {
        const got = std.c.recv(handle, byte, byte.len, flags);
        if (got >= 0) return @intCast(got);
        if (std.c.errno(got) == .INTR) continue;
        return null;
    }
}

/// Sends a whole reply within one deadline, including all partial writes.
/// A timeout drops the connection: a prefix may already have been sent.
pub fn sendAll(io: std.Io, handle: Handle, bytes: []const u8, ms: u32) !void {
    const timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
    var at: usize = 0;
    while (at < bytes.len) {
        if (timeout.toDurationFromNow(io).?.raw.toMilliseconds() <= 0) return error.Timeout;
        const got = if (builtin.os.tag == .windows)
            try afd.send(io, handle, bytes[at..], timeout)
        else
            try sendPosix(io, handle, bytes[at..], timeout);
        if (got == 0) return error.BrokenPipe;
        at += got;
    }
}

/// Darwin's send ignores MSG_DONTWAIT (RA8EMU-727), so the socket itself is
/// nonblocking for the call and goes back to its own flags after.
fn sendPosix(io: std.Io, handle: Handle, bytes: []const u8, timeout: std.Io.Timeout) !usize {
    const was = std.c.fcntl(handle, std.c.F.GETFL);
    if (was < 0) return error.Unexpected;
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (was & nonblock == 0 and std.c.fcntl(handle, std.c.F.SETFL, was | nonblock) < 0) return error.Unexpected;
    defer if (was & nonblock == 0) {
        _ = std.c.fcntl(handle, std.c.F.SETFL, was);
    };
    while (true) {
        const remaining = timeout.toDurationFromNow(io).?.raw.toMilliseconds();
        if (remaining <= 0) return error.Timeout;
        var fds = [_]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.OUT, .revents = 0 }};
        if (try std.posix.poll(&fds, @intCast(@min(remaining, std.math.maxInt(i32)))) == 0) return error.Timeout;
        const got = std.c.send(handle, bytes.ptr, bytes.len, @intCast(socket_flags.nosignal | std.posix.MSG.DONTWAIT));
        if (got >= 0) return @intCast(got);
        const err = std.c.errno(got);
        if (err != .AGAIN and err != .INTR) return error.BrokenPipe;
    }
}

const sock_ready = @This();

fn pair() ![2]std.Io.net.Stream {
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    try std.testing.expect(!(try sock_ready.wait(std.testing.io, listener.socket.handle, 0)).any());
    const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
    errdefer client.close(std.testing.io);
    try std.testing.expect((try sock_ready.wait(std.testing.io, listener.socket.handle, 1000)).readable);
    return .{ try listener.accept(std.testing.io), client };
}

/// True when a read on the pipe would find no bytes (FIONREAD is zero). Zig
/// 0.17's std names the request for Linux; Darwin's <sys/filio.h> gives
/// _IOR('f', 127, int). Windows pipes are asked through `win32.pipeWaiting`.
pub fn pipeDrained(pipe: std.posix.fd_t) bool {
    if (builtin.os.tag == .windows) return false;
    const request: c_int = if (builtin.os.tag.isDarwin()) 0x4004667f else std.posix.T.FIONREAD;
    var waiting: c_int = 0;
    if (std.c.ioctl(pipe, request, &waiting) != 0) return false;
    return waiting == 0;
}

test "native listener and stream idle, data, peek, take and EOF" {
    const streams = try pair();
    defer streams[0].close(std.testing.io);
    defer streams[1].close(std.testing.io);
    const fd = streams[0].socket.handle;
    for (0..32) |_| {
        try std.testing.expect(!(try sock_ready.wait(std.testing.io, fd, 0)).any());
    }
    try sock_ready.sendAll(std.testing.io, streams[1].socket.handle, "\x03y", 1000);
    try std.testing.expect((try sock_ready.wait(std.testing.io, fd, 1000)).readable);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 1), sock_ready.takeByte(std.testing.io, fd, &byte, true));
    try std.testing.expectEqual(@as(u8, 3), byte[0]);
    try std.testing.expectEqual(@as(?usize, 1), sock_ready.takeByte(std.testing.io, fd, &byte, false));
    try std.testing.expectEqual(@as(u8, 3), byte[0]);
    try streams[1].shutdown(std.testing.io, .send);
    try std.testing.expect((try sock_ready.wait(std.testing.io, fd, 1000)).any());
    try std.testing.expectEqual(@as(?usize, 1), sock_ready.takeByte(std.testing.io, fd, &byte, false));
    try std.testing.expectEqual(@as(u8, 'y'), byte[0]);
    try std.testing.expect((try sock_ready.wait(std.testing.io, fd, 1000)).any());
    try std.testing.expectEqual(@as(?usize, 0), sock_ready.takeByte(std.testing.io, fd, &byte, true));
    try sock_ready.sendAll(std.testing.io, fd, "r", 1000);
    try std.testing.expect((try sock_ready.wait(std.testing.io, streams[1].socket.handle, 1000)).readable);
    try std.testing.expectEqual(
        @as(?usize, 1),
        sock_ready.takeByte(
            std.testing.io,
            streams[1].socket.handle,
            &byte,
            false,
        ),
    );
    try std.testing.expectEqual(@as(u8, 'r'), byte[0]);
}

test "native streams repeatedly reconnect and close" {
    for (0..16) |_| {
        const streams = try pair();
        defer streams[0].close(std.testing.io);
        streams[1].close(std.testing.io);
        try std.testing.expect((try sock_ready.wait(std.testing.io, streams[0].socket.handle, 1000)).any());
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(
            @as(?usize, 0),
            sock_ready.takeByte(
                std.testing.io,
                streams[0].socket.handle,
                &byte,
                false,
            ),
        );
    }
}

test "native send to a slow peer has one finite deadline" {
    const streams = try pair();
    defer for (streams) |stream| {
        stream.close(std.testing.io);
    };
    if (builtin.os.tag != .windows) {
        const size: u32 = 4096;
        try std.posix.setsockopt(
            streams[0].socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDBUF,
            std.mem.asBytes(&size),
        );
    }
    const bytes = try std.testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 0x65);
    const start = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    var timed_out = false;
    for (0..16) |_| {
        sock_ready.sendAll(std.testing.io, streams[0].socket.handle, bytes, 20) catch |err| {
            try std.testing.expectEqual(error.Timeout, err);
            timed_out = true;
            break;
        };
    }
    try std.testing.expect(timed_out);
    try std.testing.expect(std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - start < 2000);
}

test "native send leaves the socket's own blocking mode as it found it" {
    const streams = try pair();
    defer for (streams) |stream| {
        stream.close(std.testing.io);
    };
    const fd = streams[0].socket.handle;
    if (builtin.os.tag != .windows) {
        const before = std.c.fcntl(fd, std.c.F.GETFL);
        try sock_ready.sendAll(std.testing.io, fd, "b", 1000);
        try std.testing.expectEqual(before, std.c.fcntl(fd, std.c.F.GETFL));
    }
}

test "native connect to a closed loopback port is refused" {
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    const address = listener.socket.address;
    listener.deinit(std.testing.io);
    try std.testing.expectError(error.ConnectionRefused, address.connect(std.testing.io, .{ .mode = .stream }));
}

test "expired send deadline sends no bytes to a writable native stream" {
    const streams = try pair();
    defer for (streams) |stream| {
        stream.close(std.testing.io);
    };
    const sender = streams[0].socket.handle;
    const peer = streams[1].socket.handle;
    try sock_ready.sendAll(std.testing.io, sender, "c", 1000);
    try std.testing.expect((try sock_ready.wait(std.testing.io, peer, 1000)).readable);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 1), sock_ready.takeByte(std.testing.io, peer, &byte, false));
    try std.testing.expectEqual(@as(u8, 'c'), byte[0]);
    const result = sock_ready.sendAll(std.testing.io, sender, "forbidden", 0);
    try streams[0].shutdown(std.testing.io, .send);
    try std.testing.expect((try sock_ready.wait(std.testing.io, peer, 1000)).any());
    // EOF proves the peer received no prefix, even if sendAll reports Timeout.
    try std.testing.expectEqual(@as(?usize, 0), sock_ready.takeByte(std.testing.io, peer, &byte, true));
    try std.testing.expectError(error.Timeout, result);
}

test "pipeDrained is true for an empty pipe and false once bytes are waiting" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.SkipZigTest;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    try std.testing.expect(pipeDrained(fds[0]));
    _ = std.c.write(fds[1], "x", 1);
    try std.testing.expect(!pipeDrained(fds[0]));
    const invalid = try sock_ready.wait(std.testing.io, -1, 0);
    try std.testing.expect(invalid.hung_up);
}
