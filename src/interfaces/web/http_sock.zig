//! Socket timeout setup (POSIX + Windows Winsock2), readability polling, and
//! non-blocking SSE peer-close detection for `ra8.web` (`RA8EMU-1654`, `RA8EMU-1752`).
const builtin = @import("builtin");
const std = @import("std");

pub const ReadGuard = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    stopping: *const std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
};

const ws2 = if (builtin.os.tag == .windows) std.os.windows.ws2_32 else void;

const ws2_ext = if (builtin.os.tag == .windows) struct {
    const SocketHandle = std.Io.net.Socket.Handle;
    const poll_rdnorm: i16 = 0x0100;
    const poll_err: i16 = 0x0001;
    const poll_hup: i16 = 0x0002;
    const poll_nval: i16 = 0x0004;

    const WSAPOLLFD = extern struct {
        fd: SocketHandle,
        events: i16,
        revents: i16,
    };

    extern "ws2_32" fn setsockopt(
        s: SocketHandle,
        level: i32,
        optname: i32,
        optval: ?[*]const u8,
        optlen: i32,
    ) callconv(.winapi) i32;

    extern "ws2_32" fn WSAPoll(
        fdArray: [*]WSAPOLLFD,
        fds: u32,
        timeout: i32,
    ) callconv(.winapi) i32;

    extern "ws2_32" fn recv(
        s: SocketHandle,
        buf: [*]u8,
        len: i32,
        flags: i32,
    ) callconv(.winapi) i32;
} else struct {};

pub fn wakeupAddress(bound: std.Io.net.IpAddress) std.Io.net.IpAddress {
    return switch (bound) {
        .ip4 => |v4| if (std.mem.eql(u8, &v4.bytes, &[_]u8{ 0, 0, 0, 0 }))
            .{ .ip4 = .loopback(v4.port) }
        else
            bound,
        .ip6 => |v6| if (std.mem.allEqual(u8, &v6.bytes, 0))
            .{ .ip6 = .loopback(v6.port) }
        else
            bound,
    };
}

pub fn setSocketTimeouts(stream: std.Io.net.Stream, read_timeout_ms: u32, write_timeout_ms: u32) void {
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime builtin.os.tag == .windows) {
        var r_ms: u32 = read_timeout_ms;
        var w_ms: u32 = write_timeout_ms;
        _ = ws2_ext.setsockopt(
            stream.socket.handle,
            ws2.SOL.SOCKET,
            ws2.SO.RCVTIMEO,
            std.mem.asBytes(&r_ms).ptr,
            @sizeOf(u32),
        );
        _ = ws2_ext.setsockopt(
            stream.socket.handle,
            ws2.SOL.SOCKET,
            ws2.SO.SNDTIMEO,
            std.mem.asBytes(&w_ms).ptr,
            @sizeOf(u32),
        );
        return;
    }
    if (comptime !@hasDecl(std.posix, "SOL") or !@hasDecl(std.posix, "SO")) return;
    setPosixTimeouts(stream, read_timeout_ms, write_timeout_ms);
}

fn setPosixTimeouts(stream: std.Io.net.Stream, read_timeout_ms: u32, write_timeout_ms: u32) void {
    if (comptime @hasDecl(std.posix.SO, "RCVTIMEO")) {
        const rtv: std.posix.timeval = .{
            .sec = @intCast(read_timeout_ms / 1000),
            .usec = @intCast((read_timeout_ms % 1000) * 1000),
        };
        std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&rtv),
        ) catch |err| std.log.debug("web setsockopt RCVTIMEO failed: {s}", .{@errorName(err)});
    }
    if (comptime @hasDecl(std.posix.SO, "SNDTIMEO")) {
        const stv: std.posix.timeval = .{
            .sec = @intCast(write_timeout_ms / 1000),
            .usec = @intCast((write_timeout_ms % 1000) * 1000),
        };
        std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDTIMEO,
            std.mem.asBytes(&stv),
        ) catch |err| std.log.debug("web setsockopt SNDTIMEO failed: {s}", .{@errorName(err)});
    }
}

pub fn waitReadable(g: ReadGuard) error{ ReadTimeout, ReadFailed }!void {
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    while (true) {
        if (g.stopping.load(.acquire)) return error.ReadTimeout;
        const rem_ms = std.Io.Clock.awake.now(g.io).durationTo(g.deadline).toMilliseconds();
        if (rem_ms <= 0) return error.ReadTimeout;
        const slice_ms: i32 = @intCast(@min(rem_ms, 50));
        if (try pollReadableOnce(g.stream, slice_ms)) return;
    }
}

fn pollReadableOnce(stream: std.Io.net.Stream, timeout_ms: i32) error{ReadFailed}!bool {
    if (comptime builtin.os.tag == .windows) {
        var pfds = [_]ws2_ext.WSAPOLLFD{.{
            .fd = stream.socket.handle,
            .events = ws2_ext.poll_rdnorm,
            .revents = 0,
        }};
        const rc = ws2_ext.WSAPoll(&pfds, 1, timeout_ms);
        if (rc < 0) return error.ReadFailed;
        return rc > 0;
    }
    var pfds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&pfds, timeout_ms) catch return error.ReadFailed;
    return ready > 0;
}

/// Non-blocking check for whether the peer has closed an idle SSE socket
/// (`RA8EMU-1752`).
pub fn isSocketClosed(stream: std.Io.net.Stream) bool {
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return false;
    if (comptime builtin.os.tag == .windows) {
        var pfds = [_]ws2_ext.WSAPOLLFD{.{
            .fd = stream.socket.handle,
            .events = ws2_ext.poll_rdnorm,
            .revents = 0,
        }};
        const rc = ws2_ext.WSAPoll(&pfds, 1, 0);
        if (rc <= 0) return rc < 0;
        const bad = ws2_ext.poll_hup | ws2_ext.poll_err | ws2_ext.poll_nval;
        if ((pfds[0].revents & bad) != 0) return true;
        if ((pfds[0].revents & ws2_ext.poll_rdnorm) != 0) {
            var b: [1]u8 = undefined;
            return ws2_ext.recv(stream.socket.handle, &b, 1, ws2.MSG.PEEK) == 0;
        }
        return false;
    }
    var pfds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&pfds, 0) catch return true;
    if (ready == 0) return false;
    const bad = std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
    if ((pfds[0].revents & bad) != 0) return true;
    if ((pfds[0].revents & std.posix.POLL.IN) != 0) {
        var b: [1]u8 = undefined;
        const flags: c_int = @intCast(std.posix.MSG.PEEK | std.posix.MSG.DONTWAIT);
        const n = std.c.recv(stream.socket.handle, &b, 1, flags);
        return n == 0;
    }
    return false;
}

test "wakeupAddress rewrites wildcard binds to loopback" {
    const any4 = try std.Io.net.IpAddress.parse("0.0.0.0", 8080);
    const wake4 = wakeupAddress(any4);
    try std.testing.expectEqual(@as(u8, 127), wake4.ip4.bytes[0]);
}
