//! RPC byte transports over connected TCP and Unix domain sockets (RA8EMU-194).

const builtin = @import("builtin");
const rpc = @import("ra8_rpc_wire");
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;
const std = @import("std");

pub const Connection = struct {
    stream: std.Io.net.Stream,
    io: std.Io,
    unix_socket: bool = false,
    pub fn fromFd(io: std.Io, fd: std.posix.fd_t) Connection {
        return .{ .stream = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } }, .io = io };
    }
    pub fn tcp(io: std.Io, address: std.Io.net.IpAddress) !Connection {
        return .{ .stream = try address.connect(io, .{ .mode = .stream }), .io = io };
    }
    pub fn unix(io: std.Io, path: []const u8) !Connection {
        return .{ .stream = try sock_unix.connect(io, path), .io = io, .unix_socket = builtin.os.tag == .windows };
    }
    pub fn transport(self: *Connection) rpc.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }
    pub fn close(self: *Connection) void {
        if (self.unix_socket) sock_unix.close(self.io, self.stream.socket.handle) else self.stream.close(self.io);
    }
    const vtable: rpc.Transport.VTable = .{ .send = send, .receive = receive, .poll = poll };
    fn from(ctx: *anyopaque) *Connection {
        return @ptrCast(@alignCast(ctx));
    }
    fn waitReady(self: *Connection) !sock_ready.Ready {
        return if (self.unix_socket)
            sock_unix.wait(self.io, self.stream.socket.handle, 0)
        else
            sock_ready.wait(self.io, self.stream.socket.handle, 0);
    }
    fn send(ctx: *anyopaque, bytes: []const u8) rpc.Transport.Error!void {
        const self = from(ctx);
        const sent = if (self.unix_socket)
            sock_unix.sendAll(self.io, self.stream.socket.handle, bytes, 100)
        else
            sock_ready.sendAll(self.io, self.stream.socket.handle, bytes, 100);
        sent catch return error.LinkDown;
    }
    fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
        if (into.len == 0) return 0;
        const self = from(ctx);
        const ready = self.waitReady() catch return error.LinkDown;
        if (!ready.any()) return 0;
        const n = if (self.unix_socket)
            try sock_unix.read(self.io, self.stream.socket.handle, into)
        else blk: {
            var vec = [_][]u8{into};
            const got = self.stream.readWithControl(self.io, &vec, &.{}) catch return error.LinkDown;
            break :blk got.data_len;
        };
        if (n == 0) return error.LinkDown;
        return n;
    }
    fn poll(ctx: *anyopaque) usize {
        const self = from(ctx);
        const ready = self.waitReady() catch return 1;
        return @intFromBool(ready.any());
    }
};

const test_io = std.testing.io;

fn pair() ![2]Connection {
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(test_io, .{});
    defer listener.deinit(test_io);
    const client = try Connection.tcp(test_io, listener.socket.address);
    errdefer client.stream.close(test_io);
    try std.testing.expect((try sock_ready.wait(test_io, listener.socket.handle, 1000)).any());
    return .{ .{ .stream = try listener.accept(test_io), .io = test_io }, client };
}

test "socket transport polls idle, transfers bytes and preserves unread bytes before FIN" {
    var peers = try pair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }
    const incoming = peers[0].transport();
    const outgoing = peers[1].transport();
    try std.testing.expectEqual(@as(usize, 0), incoming.vtable.poll(incoming.ctx));
    try outgoing.vtable.send(outgoing.ctx, "rpc");
    try peers[1].stream.shutdown(test_io, .send);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    var buffer: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try incoming.vtable.receive(incoming.ctx, &buffer));
    try std.testing.expectEqualStrings("rpc", &buffer);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    try std.testing.expectEqual(@as(usize, 1), incoming.vtable.poll(incoming.ctx));
    try std.testing.expectError(error.LinkDown, incoming.vtable.receive(incoming.ctx, &buffer));
}

test "RPC send drops a saturated slow link within its deadline" {
    var peers = try pair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }
    const bytes = try std.testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'r');
    const wire = peers[0].transport();
    const start = std.Io.Timestamp.now(test_io, .awake).toMilliseconds();
    var dropped = false;
    for (0..16) |_| {
        wire.vtable.send(wire.ctx, bytes) catch |err| {
            try std.testing.expectEqual(error.LinkDown, err);
            dropped = true;
            break;
        };
    }
    try std.testing.expect(dropped);
    try std.testing.expect(std.Io.Timestamp.now(test_io, .awake).toMilliseconds() - start < 5000);
}
