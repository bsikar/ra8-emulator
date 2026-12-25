//! Nonblocking host sockets for the C6 bridge (RA8EMU-850). Zig 0.17's
//! std.Io.net connects and reads blocking, and the bridge is polled on every
//! emulator tick, so these calls go to the OS through std.posix.system.
//! Windows goes through ws2_32 in sock/windows.zig (RA8EMU-829).
const builtin = @import("builtin");
const std = @import("std");

const win32 = @import("../win32.zig");

const posix = std.posix;
const system = posix.system;
const darwin = builtin.os.tag.isDarwin();
const on_windows = builtin.os.tag == .windows;
pub const afd = @import("afd.zig");
pub const path = @import("path.zig");
const posix_connect = @import("posix_connect.zig");
pub const ready = @import("ready.zig");
const socket_flags = @import("../socket_flags.zig");
pub const unix = @import("unix.zig");
pub const windows = @import("windows.zig");

pub const Fd = posix.socket_t;
pub const invalid: Fd = if (on_windows) win32.invalid_handle else -1;
pub const Address = std.Io.net.Ip4Address;
pub const Kind = enum { stream, datagram };
pub const Connect = enum { done, pending };
pub const Want = enum { readable, writable };
/// The receive flag that reports a datagram's whole size when it did not
/// fit the buffer. Winsock has none: it fails the receive instead.
pub const whole_datagram: u32 = if (on_windows) 0 else posix.MSG.TRUNC;

pub const Error = error{
    WouldBlock,
    ConnectionRefused,
    ConnectionReset,
    BrokenPipe,
    NetworkUnreachable,
    HostUnreachable,
    TimedOut,
    MessageTooBig,
    SystemResources,
    AccessDenied,
    Unexpected,
};

/// An IPv4 socket with no blocking calls and no SIGPIPE.
pub fn open(kind: Kind) Error!Fd {
    if (on_windows) return windows.open(kind == .stream);
    const base: u32 = if (kind == .stream) posix.SOCK.STREAM else posix.SOCK.DGRAM;
    const extra: u32 = if (darwin) 0 else posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC;
    const fd: Fd = @intCast(try check(system.socket(posix.AF.INET, base | extra, 0)));
    errdefer close(fd);
    if (darwin) try darwinFlags(fd);
    if (comptime @hasDecl(posix.SO, "NOSIGPIPE")) {
        const enabled: c_int = 1;
        posix.setsockopt(
            fd,
            posix.SOL.SOCKET,
            posix.SO.NOSIGPIPE,
            std.mem.asBytes(
                &enabled,
            ),
        ) catch return error.Unexpected;
    }
    return fd;
}

/// Starts a connect; `.pending` means poll for writable, then `finished`.
pub fn connect(fd: Fd, address: Address) Error!Connect {
    if (on_windows) {
        windows.connectTo(fd, address) catch |err| switch (err) {
            error.WouldBlock => return .pending,
            else => return err,
        };
        return .done;
    }
    var in: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, address.port),
        .addr = @bitCast(address.bytes),
    };
    const rc = system.connect(fd, @ptrCast(&in), @sizeOf(posix.sockaddr.in));
    return connectOutcome(posix.errno(rc));
}

fn connectOutcome(e: posix.E) Error!Connect {
    return switch (e) {
        .SUCCESS, .ISCONN => .done,
        // POSIX connect(2): EINTR leaves the handshake completing asynchronously,
        // so poll writable and call finished() rather than retrying connect().
        .INTR, .INPROGRESS, .ALREADY, .AGAIN => .pending,
        else => mapErrno(e),
    };
}

/// The outcome of a pending connect once the socket polls writable.
pub fn finished(fd: Fd) Error!void {
    if (on_windows) return windows.finished(fd);
    var code: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    _ = try check(system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&code), &len));
    if (code != 0) return mapErrno(@fromBackingInt(@intCast(code)));
}

/// Sends without raising SIGPIPE when the peer has closed. The flag covers
/// the hosts with no per-socket opt-out; `open` sets that where there is one.
pub fn send(fd: Fd, bytes: []const u8) Error!usize {
    if (on_windows) return windows.sendBytes(fd, bytes);
    while (true) {
        const rc = system.sendto(fd, @ptrCast(bytes.ptr), bytes.len, socket_flags.nosignal, null, 0);
        if (posix.errno(rc) == .INTR) continue;
        return check(rc);
    }
}

/// Bytes received; with `whole_datagram` on a datagram it is the full size.
pub fn recv(fd: Fd, out: []u8, flags: u32) Error!usize {
    if (on_windows) return windows.recvBytes(fd, out);
    while (true) {
        const rc = system.recvfrom(fd, @ptrCast(out.ptr), out.len, flags, null, null);
        if (posix.errno(rc) == .INTR) continue;
        return check(rc);
    }
}

pub fn shutdownSend(fd: Fd) Error!void {
    if (on_windows) return windows.shutdownSend(fd);
    _ = try check(system.shutdown(fd, posix.SHUT.WR));
}

pub fn close(fd: Fd) void {
    if (on_windows) return windows.close(fd);
    _ = system.close(fd);
}

/// True when `fd` is ready now for what `want` names.
pub fn readyFor(fd: Fd, want: Want) Error!bool {
    if (on_windows) return windows.readyFor(fd, want == .writable);
    if (fd < 0) return error.Unexpected;
    const events: i16 = if (want == .writable) posix.POLL.OUT else posix.POLL.IN;
    var descriptors = [_]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const count = posix.poll(&descriptors, 0) catch return error.SystemResources;
    if (count == 0) return false;
    if (descriptors[0].revents & posix.POLL.NVAL != 0) return error.Unexpected;
    return true;
}

fn darwinFlags(fd: Fd) Error!void {
    const got = std.c.fcntl(fd, std.c.F.GETFL);
    if (got < 0) return error.Unexpected;
    var flags: std.c.O = @bitCast(@as(u32, @intCast(got)));
    flags.NONBLOCK = true;
    if (std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @bitCast(flags))) < 0) return error.Unexpected;
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.Unexpected;
}

fn check(rc: anytype) Error!usize {
    const e = posix.errno(rc);
    if (e == .SUCCESS) return @intCast(rc);
    return mapErrno(e);
}

fn mapErrno(e: posix.E) Error {
    return switch (e) {
        .AGAIN, .INPROGRESS, .ALREADY => error.WouldBlock,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionReset,
        .PIPE => error.BrokenPipe,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .TIMEDOUT => error.TimedOut,
        .MSGSIZE => error.MessageTooBig,
        .NOBUFS, .NOMEM, .MFILE, .NFILE => error.SystemResources,
        .ACCES, .PERM => error.AccessDenied,
        else => error.Unexpected,
    };
}

const host_sock = @This();

fn pair() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    return fds;
}

test "sent bytes arrive, and an idle socket would block" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fds = try pair();
    defer for (fds) |fd| {
        host_sock.close(fd);
    };
    var out: [8]u8 = undefined;
    try std.testing.expect(!try host_sock.readyFor(fds[1], .readable));
    try std.testing.expectError(error.WouldBlock, host_sock.recv(fds[1], &out, std.posix.MSG.DONTWAIT));
    try std.testing.expectEqual(@as(usize, 3), try host_sock.send(fds[0], "abc"));
    try std.testing.expect(try host_sock.readyFor(fds[1], .readable));
    try std.testing.expectEqual(@as(usize, 3), try host_sock.recv(fds[1], &out, 0));
    try std.testing.expectEqualStrings("abc", out[0..3]);
}

test "a send to a closed peer is BrokenPipe" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fds = try pair();
    defer host_sock.close(fds[0]);
    host_sock.close(fds[1]);
    try std.testing.expectError(error.BrokenPipe, host_sock.send(fds[0], "x"));
}

test "a send after the write side is shut is BrokenPipe, and the peer reads the end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fds = try pair();
    defer for (fds) |fd| {
        host_sock.close(fd);
    };
    try host_sock.shutdownSend(fds[0]);
    try std.testing.expectError(error.BrokenPipe, host_sock.send(fds[0], "x"));
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try host_sock.recv(fds[1], &out, 0));
    try std.testing.expectError(error.Unexpected, host_sock.readyFor(host_sock.invalid, .readable));
}

test "connectOutcome treats EINTR and EALREADY as pending and EISCONN as done" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectEqual(Connect.done, try connectOutcome(.SUCCESS));
    try std.testing.expectEqual(Connect.done, try connectOutcome(.ISCONN));
    try std.testing.expectEqual(Connect.pending, try connectOutcome(.INTR));
    try std.testing.expectEqual(Connect.pending, try connectOutcome(.INPROGRESS));
    try std.testing.expectEqual(Connect.pending, try connectOutcome(.ALREADY));
    try std.testing.expectEqual(Connect.pending, try connectOutcome(.AGAIN));
    try std.testing.expectError(error.ConnectionRefused, connectOutcome(.CONNREFUSED));
}

test {
    _ = afd;
    _ = path;
    _ = posix_connect;
    _ = ready;
    _ = unix;
    _ = windows;
}
