//! The host network the C6 bridge opens sockets on (RA8EMU-1010). The
//! application fills it from its host socket layer with `Net.of`, so the
//! C6 model never touches a host socket itself. With none, a live or
//! recording run opens no socket and the guest sees the connect fail; a
//! replay needs none.
const std = @import("std");

const sock_mod = @import("sock.zig");
const tape = @import("tape/tape.zig");

/// One host socket, opaque to the C6.
pub const Handle = enum(usize) { _ };
pub const Address = std.Io.net.Ip4Address;
pub const Kind = enum { stream, datagram };
pub const Connect = enum { done, pending };
/// What a receive reports: the bytes it copied into `out`, or a datagram's
/// whole size even when `out` was too small to hold it.
pub const Receive = enum { copied, whole_datagram };

pub const Net = struct {
    open: *const fn (kind: Kind) anyerror!Handle,
    connect: *const fn (socket: Handle, address: Address) anyerror!Connect,
    /// True once the socket can be written, so a pending connect is over.
    writable: *const fn (socket: Handle) anyerror!bool,
    /// The outcome of a connect that was pending; an error means it failed.
    finished: *const fn (socket: Handle) anyerror!void,
    /// Never raises a signal when the peer has closed; the host sees to that.
    send: *const fn (socket: Handle, bytes: []const u8) anyerror!usize,
    recv: *const fn (socket: Handle, out: []u8, how: Receive) anyerror!usize,
    shutdownSend: *const fn (socket: Handle) anyerror!void,
    close: *const fn (socket: Handle) void,

    /// The Net over a host socket namespace: `Fd`, `Kind`, `Connect` and
    /// `Want` types, `open`, `connect`, `readyFor`, `finished`, `send`,
    /// `recv`, `shutdownSend` and `close` functions over an `Fd`, and
    /// `whole_datagram`, the host's receive flag for a datagram's whole size.
    pub fn of(comptime Host: type) Net {
        return .{
            .open = Over(Host).open,
            .connect = Over(Host).connect,
            .writable = Over(Host).writable,
            .finished = Over(Host).finished,
            .send = Over(Host).send,
            .recv = Over(Host).recv,
            .shutdownSend = Over(Host).shutdownSend,
            .close = Over(Host).close,
        };
    }
};

fn Over(comptime Host: type) type {
    return struct {
        fn open(kind: Kind) anyerror!Handle {
            return handleOf(try Host.open(switch (kind) {
                inline else => |tag| @field(Host.Kind, @tagName(tag)),
            }));
        }
        fn connect(socket: Handle, address: Address) anyerror!Connect {
            return switch (try Host.connect(fdOf(socket), address)) {
                inline else => |tag| @field(Connect, @tagName(tag)),
            };
        }
        fn writable(socket: Handle) anyerror!bool {
            return Host.readyFor(fdOf(socket), .writable);
        }
        fn finished(socket: Handle) anyerror!void {
            return Host.finished(fdOf(socket));
        }
        fn send(socket: Handle, bytes: []const u8) anyerror!usize {
            return Host.send(fdOf(socket), bytes);
        }
        fn recv(socket: Handle, out: []u8, how: Receive) anyerror!usize {
            return Host.recv(fdOf(socket), out, switch (how) {
                .copied => 0,
                .whole_datagram => Host.whole_datagram,
            });
        }
        fn shutdownSend(socket: Handle) anyerror!void {
            return Host.shutdownSend(fdOf(socket));
        }
        fn close(socket: Handle) void {
            Host.close(fdOf(socket));
        }

        fn handleOf(fd: Host.Fd) Handle {
            return @fromBackingInt(@intCast(switch (@typeInfo(Host.Fd)) {
                .int => @as(usize, @intCast(fd)),
                .pointer => @intFromPtr(fd),
                else => @compileError("a host socket is an integer or a pointer"),
            }));
        }
        fn fdOf(socket: Handle) Host.Fd {
            return switch (@typeInfo(Host.Fd)) {
                .int => @intCast(@backingInt(socket)),
                .pointer => @ptrFromInt(@backingInt(socket)),
                else => @compileError("a host socket is an integer or a pointer"),
            };
        }
    };
}

/// A host socket layer that records what the C6 asked of it.
const Fake = struct {
    pub const Fd = i32;
    pub const Kind = enum { stream, datagram };
    pub const Connect = enum { done, pending };
    pub const Want = enum { readable, writable };

    pub const whole_datagram: u32 = 0x20;

    var opened: ?Fake.Kind = null;
    var closed: ?Fd = null;
    var recv_flags: u32 = 0;

    pub fn open(kind: Fake.Kind) !Fd {
        opened = kind;
        return 7;
    }
    pub fn connect(fd: Fd, _: std.Io.net.Ip4Address) !Fake.Connect {
        return if (fd == 7) .pending else error.BadSocket;
    }
    pub fn readyFor(fd: Fd, want: Want) !bool {
        return fd == 7 and want == .writable;
    }
    pub fn finished(_: Fd) !void {}
    pub fn send(_: Fd, bytes: []const u8) !usize {
        return bytes.len;
    }
    pub fn recv(_: Fd, out: []u8, flags: u32) !usize {
        recv_flags = flags;
        @memcpy(out[0..2], "hi");
        return 2;
    }
    pub fn shutdownSend(_: Fd) !void {}
    pub fn close(fd: Fd) void {
        closed = fd;
    }
};

const test_address = std.Io.net.Ip4Address{ .bytes = .{ 127, 0, 0, 1 }, .port = 80 };
const tcp_key = tape.Key{ .proto = .tcp, .ip = .{ 127, 0, 0, 1 }, .port = 80 };

test "a socket goes through the Net the application handed over" {
    Fake.closed = null;
    var run: tape.Tape = .{};
    var sock: sock_mod.Sock = .{};
    try std.testing.expectEqual(sock_mod.Connect.pending, try sock.connect(&run, Net.of(Fake), tcp_key, test_address));
    try std.testing.expectEqual(Fake.Kind.stream, Fake.opened.?);
    try std.testing.expect(try sock.ready());
    try std.testing.expectEqual(@as(usize, 3), try sock.send("abc"));
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try sock.recv(&out, .copied));
    try std.testing.expectEqualStrings("hi", out[0..2]);
    try std.testing.expectEqual(@as(u32, 0), Fake.recv_flags);
    _ = try sock.recv(&out, .whole_datagram);
    try std.testing.expectEqual(Fake.whole_datagram, Fake.recv_flags);
    sock.close();
    try std.testing.expectEqual(@as(?Fake.Fd, 7), Fake.closed);
}

test "with no host network a live run opens no socket" {
    var run: tape.Tape = .{};
    var sock: sock_mod.Sock = .{};
    try std.testing.expectError(error.NoHostNetwork, sock.connect(&run, null, tcp_key, test_address));
    sock.close();
}
