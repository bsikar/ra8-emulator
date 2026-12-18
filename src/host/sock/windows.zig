//! The Windows arm of the C6 bridge's host sockets (RA8EMU-829): the same
//! nonblocking IPv4 calls as sock.zig, through ws2_32. Winsock has no
//! SIGPIPE, so no per-socket opt-out is needed.
const std = @import("std");

const win32 = @import("../win32.zig");

const Socket = win32.HANDLE;
const Error = @import("sock.zig").Error;

const Address = std.Io.net.Ip4Address;

const af_inet: c_int = 2;
const sock_stream: c_int = 1;
const sock_dgram: c_int = 2;
const sol_socket: c_int = 0xffff;
const so_error: c_int = 0x1007;
const sd_send: c_int = 1;
pub const fionbio: c_long = @bitCast(@as(u32, 0x8004_667E));
pub const socket_error: c_int = -1;

const SockaddrIn = extern struct {
    family: u16 = af_inet,
    port: u16,
    addr: u32,
    zero: [8]u8 = @splat(0),
};

extern "ws2_32" fn WSAStartup(version: u16, data: *[512]u8) callconv(.winapi) c_int;
extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Socket;
extern "ws2_32" fn ioctlsocket(s: Socket, command: c_long, arg: *c_ulong) callconv(.winapi) c_int;
extern "ws2_32" fn connect(s: Socket, name: *const SockaddrIn, len: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn getsockopt(s: Socket, level: c_int, name: c_int, value: [*]u8, len: *c_int) callconv(.winapi) c_int;
extern "ws2_32" fn send(s: Socket, bytes: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn shutdown(s: Socket, how: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn closesocket(s: Socket) callconv(.winapi) c_int;

var started = std.atomic.Value(u8).init(0);

/// Winsock must be started once per process before the first socket.
pub fn start() Error!void {
    while (true) {
        switch (started.load(.acquire)) {
            2 => return,
            0 => {
                if (started.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) continue;
                var data: [512]u8 align(8) = undefined;
                if (WSAStartup(0x0202, &data) == 0) {
                    started.store(2, .release);
                    return;
                }
                started.store(0, .release);
                return error.SystemResources;
            },
            else => std.atomic.spinLoopHint(),
        }
    }
}

/// Enable nonblocking mode on a Winsock socket handle.
pub fn setNonblocking(s: Socket) Error!void {
    var nonblocking: c_ulong = 1;
    if (ioctlsocket(s, fionbio, &nonblocking) == socket_error) return lastError();
}

/// Open a nonblocking Winsock socket for `family` and `kind`.
pub fn openSocket(family: c_int, kind: c_int) Error!Socket {
    try start();
    const s = socket(family, kind, 0);
    if (s == win32.invalid_handle) return lastError();
    errdefer close(s);
    try setNonblocking(s);
    return s;
}

pub fn open(stream: bool) Error!Socket {
    return openSocket(af_inet, if (stream) sock_stream else sock_dgram);
}

/// True when the connect finished at once; WouldBlock means it is pending.
pub fn connectTo(s: Socket, address: Address) Error!void {
    const in: SockaddrIn = .{ .port = std.mem.nativeToBig(u16, address.port), .addr = @bitCast(address.bytes) };
    if (connect(s, &in, @sizeOf(SockaddrIn)) == socket_error) return lastError();
}

pub fn finished(s: Socket) Error!void {
    var code: c_int = 0;
    var len: c_int = @sizeOf(c_int);
    if (getsockopt(s, sol_socket, so_error, @ptrCast(&code), &len) == socket_error) return lastError();
    if (code != 0) return mapCode(code);
}

pub fn sendBytes(s: Socket, bytes: []const u8) Error!usize {
    const len: c_int = @intCast(@min(bytes.len, std.math.maxInt(c_int)));
    const got = send(s, bytes.ptr, len, 0);
    if (got == socket_error) return lastError();
    return @intCast(got);
}

/// Winsock has no MSG_TRUNC: a datagram too big for `out` reports MessageTooBig.
pub fn recvBytes(s: Socket, out: []u8) Error!usize {
    const len: c_int = @intCast(@min(out.len, std.math.maxInt(c_int)));
    const got = win32.recv(s, out.ptr, len, 0);
    if (got == socket_error) return lastError();
    return @intCast(got);
}

pub fn shutdownSend(s: Socket) Error!void {
    if (shutdown(s, sd_send) == socket_error) return lastError();
}

pub fn close(s: Socket) void {
    _ = closesocket(s);
}

/// Poll `s` via `WSAPoll` for `events` up to `timeout_ms`, returning `revents`.
pub fn poll(s: Socket, events: i16, timeout_ms: i32) Error!i16 {
    var fds = [_]win32.PollFd{.{ .fd = s, .events = events, .revents = 0 }};
    const got = win32.WSAPoll(&fds, fds.len, timeout_ms);
    if (got == socket_error) return lastError();
    return fds[0].revents;
}

pub fn readyFor(s: Socket, writable: bool) Error!bool {
    const revents = try poll(s, if (writable) win32.poll_out else win32.poll_in, 0);
    return revents != 0;
}

pub fn lastError() Error {
    return mapCode(win32.WSAGetLastError());
}

/// Winsock error codes onto the bridge's error set.
pub fn mapCode(code: c_int) Error {
    return switch (code) {
        10035, 10036, 10037 => error.WouldBlock,
        10061 => error.ConnectionRefused,
        10053, 10054 => error.ConnectionReset,
        10058 => error.BrokenPipe,
        10050, 10051 => error.NetworkUnreachable,
        10065 => error.HostUnreachable,
        10060 => error.TimedOut,
        10040 => error.MessageTooBig,
        10024, 10055, 10093 => error.SystemResources,
        10013 => error.AccessDenied,
        else => error.Unexpected,
    };
}

const win = @This();

test "winsock codes map onto the bridge's socket errors" {
    try std.testing.expectEqual(error.WouldBlock, win.mapCode(10035));
    try std.testing.expectEqual(error.WouldBlock, win.mapCode(10036));
    try std.testing.expectEqual(error.ConnectionRefused, win.mapCode(10061));
    try std.testing.expectEqual(error.ConnectionReset, win.mapCode(10054));
    try std.testing.expectEqual(error.BrokenPipe, win.mapCode(10058));
    try std.testing.expectEqual(error.HostUnreachable, win.mapCode(10065));
    try std.testing.expectEqual(error.TimedOut, win.mapCode(10060));
    try std.testing.expectEqual(error.MessageTooBig, win.mapCode(10040));
    try std.testing.expectEqual(error.Unexpected, win.mapCode(1));
}
