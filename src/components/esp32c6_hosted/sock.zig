//! One host socket behind the C6 bridge: live, live and recorded, or
//! replayed from a tape with no host socket at all (RA8EMU-560).

const std = @import("std");

const host_net = @import("host_net.zig");
const tape = @import("tape/tape.zig");

pub const Address = host_net.Address;
pub const Connect = host_net.Connect;

pub const Sock = struct {
    /// The host network the socket was opened on, and the socket.
    net: ?host_net.Net = null,
    socket: ?host_net.Handle = null,
    writer: ?tape.Writer = null,
    reader: ?tape.Reader = null,
    datagram: bool = false,

    /// Opens a nonblocking socket on `net` to `address` (replay opens the
    /// tape instead and needs no host network).
    pub fn connect(self: *Sock, run: *tape.Tape, net: ?host_net.Net, key: tape.Key, address: Address) !Connect {
        self.close();
        self.datagram = key.proto == .udp;
        if (run.mode == .replay) {
            self.reader = try run.load(key);
            return .done;
        }
        const host = net orelse return error.NoHostNetwork;
        self.net = host;
        self.socket = try host.open(if (key.proto == .tcp) .stream else .datagram);
        errdefer self.close();
        if (run.mode == .record) self.writer = try run.create(key);
        return host.connect(self.socket.?, address);
    }

    /// True once a pending connect has finished; an error means it failed.
    pub fn ready(self: *Sock) !bool {
        if (self.reader != null) return true;
        const host = self.net orelse return error.NotConnected;
        const socket = self.socket orelse return error.NotConnected;
        if (!try host.writable(socket)) return false;
        try host.finished(socket);
        return true;
    }

    /// Sends guest bytes; a replay checks them against the tape instead.
    pub fn send(self: *Sock, bytes: []const u8) !usize {
        if (self.reader) |*reader| {
            if (!reader.expect(bytes)) return error.ReplayDiverged;
            return bytes.len;
        }
        const host = self.net orelse return error.NotConnected;
        const socket = self.socket orelse return error.NotConnected;
        const sent = try host.send(socket, bytes);
        if (self.writer) |*writer| writer.put(.guest, bytes[0..sent]);
        return sent;
    }

    /// Receives host bytes; 0 is the host's close. A replay answers only
    /// once the guest has sent everything recorded before the answer.
    pub fn recv(self: *Sock, out: []u8, how: host_net.Receive) !usize {
        if (self.reader) |*reader| {
            const got = reader.take(out);
            if (got != 0 or (reader.closed() and !self.datagram)) return got;
            return error.WouldBlock;
        }
        const host = self.net orelse return error.NotConnected;
        const socket = self.socket orelse return error.NotConnected;
        const got = try host.recv(socket, out, how);
        if (self.writer) |*writer| {
            const dir: tape.Dir = if (got == 0 and !self.datagram) .closed else .host;
            writer.put(dir, out[0..@min(got, out.len)]);
        }
        return got;
    }

    pub fn shutdownSend(self: *Sock) !void {
        if (self.reader != null) return;
        const host = self.net orelse return error.NotConnected;
        const socket = self.socket orelse return error.NotConnected;
        try host.shutdownSend(socket);
    }

    pub fn close(self: *Sock) void {
        if (self.socket) |socket| self.net.?.close(socket);
        if (self.writer) |*writer| writer.close();
        if (self.reader) |*reader| reader.deinit();
        self.* = .{};
    }
};

const FakeNet = struct {
    var opens: usize = 0;
    var closes: usize = 0;
    var shutdowns: usize = 0;
    var is_writable: bool = false;
    var recv_data: []const u8 = &.{};
    var recv_eof: bool = false;

    fn reset() void {
        opens = 0;
        closes = 0;
        shutdowns = 0;
        is_writable = false;
        recv_data = &.{};
        recv_eof = false;
    }

    fn net() host_net.Net {
        return .{
            .open = open,
            .connect = connect,
            .writable = writable,
            .finished = finished,
            .send = send,
            .recv = recv,
            .shutdownSend = shutdownSend,
            .close = close,
        };
    }

    fn open(_: host_net.Kind) !host_net.Handle {
        opens += 1;
        return @fromBackingInt(opens);
    }
    fn connect(_: host_net.Handle, _: Address) !Connect {
        return .pending;
    }
    fn writable(_: host_net.Handle) !bool {
        return is_writable;
    }
    fn finished(_: host_net.Handle) !void {}
    fn send(_: host_net.Handle, bytes: []const u8) !usize {
        return bytes.len;
    }
    fn recv(_: host_net.Handle, out: []u8, _: host_net.Receive) !usize {
        if (recv_data.len > 0) {
            const n = @min(recv_data.len, out.len);
            @memcpy(out[0..n], recv_data[0..n]);
            recv_data = recv_data[n..];
            return n;
        }
        if (recv_eof) return 0;
        return error.WouldBlock;
    }
    fn shutdownSend(_: host_net.Handle) !void {
        shutdowns += 1;
    }
    fn close(_: host_net.Handle) void {
        closes += 1;
    }
};

const MemStore = struct {
    pub const File = struct {
        name: [64]u8 = @splat(0),
        name_len: usize = 0,
        data: [128]u8 = @splat(0),
        len: usize = 0,
    };
    pub const Root = struct { files: [4]File = @splat(.{}), count: usize = 0 };

    pub fn create(root: *Root, name: []const u8) !*File {
        const slot = &root.files[root.count];
        root.count += 1;
        @memcpy(slot.name[0..name.len], name);
        slot.name_len = name.len;
        slot.len = 0;
        return slot;
    }
    pub fn append(file: *File, bytes: []const u8) !void {
        @memcpy(file.data[file.len..][0..bytes.len], bytes);
        file.len += bytes.len;
    }
    pub fn close(_: *File) void {}
    pub fn readAlloc(root: *Root, name: []const u8, allocator: std.mem.Allocator, max: usize) ![]u8 {
        for (root.files[0..root.count]) |*f| {
            if (std.mem.eql(u8, f.name[0..f.name_len], name)) {
                if (f.len > max) return error.FileTooBig;
                return allocator.dupe(u8, f.data[0..f.len]);
            }
        }
        return error.FileNotFound;
    }
    pub fn readInto(_: *Root, _: []const u8, _: []u8) ![]u8 {
        return error.FileNotFound;
    }
    pub fn release(_: *Root) void {}
};

test "sock rejects operations when unconnected and closes previous handle on reconnect" {
    FakeNet.reset();
    var s: Sock = .{};
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.NotConnected, s.ready());
    try std.testing.expectError(error.NotConnected, s.send("hi"));
    try std.testing.expectError(error.NotConnected, s.recv(&buf, .copied));
    try std.testing.expectError(error.NotConnected, s.shutdownSend());

    var live: tape.Tape = .{};
    const key = tape.Key{ .proto = .tcp, .ip = .{ 198, 51, 100, 1 }, .port = 443 };
    const addr = Address{ .bytes = .{ 198, 51, 100, 1 }, .port = 443 };
    try std.testing.expectError(error.NoHostNetwork, s.connect(&live, null, key, addr));
    try std.testing.expectEqual(Connect.pending, try s.connect(&live, FakeNet.net(), key, addr));
    try std.testing.expect(!try s.ready());
    FakeNet.is_writable = true;
    try std.testing.expect(try s.ready());
    try s.shutdownSend();
    try std.testing.expectEqual(@as(usize, 1), FakeNet.shutdowns);

    // Reconnecting must close the prior socket rather than leaking it.
    _ = try s.connect(&live, FakeNet.net(), key, addr);
    try std.testing.expectEqual(@as(usize, 1), FakeNet.closes);
    s.close();
    try std.testing.expectEqual(@as(usize, 2), FakeNet.closes);
}

test "sock records and replays TCP close and UDP datagram traffic deterministically" {
    FakeNet.reset();
    var root: MemStore.Root = .{};
    var rec = tape.Tape.init(.record, tape.Store.of(MemStore, &root));
    const tcp_key = tape.Key{ .proto = .tcp, .ip = .{ 203, 0, 113, 7 }, .port = 80 };
    const addr = Address{ .bytes = .{ 203, 0, 113, 7 }, .port = 80 };
    var s: Sock = .{};
    _ = try s.connect(&rec, FakeNet.net(), tcp_key, addr);
    try std.testing.expectEqual(@as(usize, 3), try s.send("GET"));
    FakeNet.recv_data = "OK";
    FakeNet.recv_eof = true;
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try s.recv(&buf, .copied));
    try std.testing.expectEqual(@as(usize, 0), try s.recv(&buf, .copied));
    s.close();

    var play = tape.Tape.init(.replay, tape.Store.of(MemStore, &root));
    _ = try s.connect(&play, null, tcp_key, addr);
    defer s.close();
    try std.testing.expect(try s.ready());
    try std.testing.expectError(error.ReplayDiverged, s.send("BAD"));
    try std.testing.expectEqual(@as(usize, 3), try s.send("GET"));
    try std.testing.expectEqual(@as(usize, 2), try s.recv(&buf, .copied));
    try std.testing.expectEqualStrings("OK", buf[0..2]);
    try std.testing.expectEqual(@as(usize, 0), try s.recv(&buf, .copied));
    try s.shutdownSend();
}
