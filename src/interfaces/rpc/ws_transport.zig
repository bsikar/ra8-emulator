//! Auto-detecting RPC byte transport over connected TCP/Unix sockets and WebSockets (RA8EMU-1241).
//! Transparently detects HTTP GET `Upgrade: websocket` vs raw TCP RPC greetings.

const builtin = @import("builtin");
const rpc = @import("ra8_rpc_wire");
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;
const std = @import("std");
const ws_frame = @import("ws_frame.zig");
const ws_handshake = @import("ws_handshake.zig");

pub const State = enum {
    detect,
    raw,
    websocket,
    closed,
};

pub const Connection = struct {
    stream: std.Io.net.Stream,
    io: std.Io,
    unix_socket: bool = false,
    state: State = .detect,

    rx_buf: [4096]u8 = undefined,
    rx_start: usize = 0,
    rx_len: usize = 0,

    frame_remaining: usize = 0,
    frame_mask: [4]u8 = .{ 0, 0, 0, 0 },
    frame_mask_offset: usize = 0,
    in_fragmented_binary: bool = false,
    expected_token: ?[]const u8 = null,
    wants_observer: bool = false,
    last_pong_ns: i96 = 0,

    pub fn fromFd(io: std.Io, fd: std.posix.fd_t) Connection {
        return .{ .stream = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } }, .io = io };
    }

    pub fn tcp(io: std.Io, address: std.Io.net.IpAddress) !Connection {
        return .{ .stream = try address.connect(io, .{ .mode = .stream }), .io = io };
    }

    pub fn unix(io: std.Io, path: []const u8) !Connection {
        return .{ .stream = try sock_unix.connect(io, path), .io = io, .unix_socket = builtin.os.tag == .windows };
    }

    pub fn fromUnix(io: std.Io, stream: std.Io.net.Stream) Connection {
        return .{ .stream = stream, .io = io, .unix_socket = builtin.os.tag == .windows };
    }

    pub fn init(io: std.Io, stream: std.Io.net.Stream) Connection {
        return .{ .stream = stream, .io = io };
    }

    pub fn transport(self: *Connection) rpc.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    pub fn close(self: *Connection) void {
        self.state = .closed;
        if (self.unix_socket) sock_unix.close(self.io, self.stream.socket.handle) else self.stream.close(self.io);
    }

    const vtable: rpc.Transport.VTable = .{
        .send = send,
        .receive = receive,
        .poll = poll,
    };

    fn from(ctx: *anyopaque) *Connection {
        return @ptrCast(@alignCast(ctx));
    }

    fn waitSocket(self: *Connection, ms: i32) !sock_ready.Ready {
        return if (self.unix_socket)
            sock_unix.wait(self.io, self.stream.socket.handle, ms)
        else
            sock_ready.wait(self.io, self.stream.socket.handle, ms);
    }

    fn sendAll(self: *Connection, bytes: []const u8, ms: u32) rpc.Transport.Error!void {
        const sent = if (self.unix_socket)
            sock_unix.sendAll(self.io, self.stream.socket.handle, bytes, ms)
        else
            sock_ready.sendAll(self.io, self.stream.socket.handle, bytes, ms);
        sent catch return error.LinkDown;
    }

    fn socketReady(self: *Connection) usize {
        const ready = self.waitSocket(0) catch return 0;
        return @intFromBool(ready.any());
    }

    fn readSocket(self: *Connection, into: []u8) rpc.Transport.Error!usize {
        if (into.len == 0) return 0;
        const ready = self.waitSocket(0) catch return error.LinkDown;
        if (!ready.any()) return 0;
        if (self.unix_socket) return sock_unix.read(self.io, self.stream.socket.handle, into);
        var vec = [_][]u8{into};
        const got = self.stream.readWithControl(self.io, &vec, &.{}) catch return error.LinkDown;
        return got.data_len;
    }

    fn send(ctx: *anyopaque, bytes: []const u8) rpc.Transport.Error!void {
        const self = from(ctx);
        switch (self.state) {
            .raw => try self.sendAll(bytes, 100),
            .websocket => {
                if (bytes.len <= 2048) {
                    var packet: [2048 + 10]u8 = undefined;
                    const hdr = ws_frame.encodeServerHeader(&packet, .binary, bytes.len);
                    @memcpy(packet[hdr.len..][0..bytes.len], bytes);
                    try self.sendAll(packet[0 .. hdr.len + bytes.len], 100);
                } else {
                    var hdr_buf: [10]u8 = undefined;
                    const hdr = ws_frame.encodeServerHeader(&hdr_buf, .binary, bytes.len);
                    try self.sendAll(hdr, 100);
                    try self.sendAll(bytes, 100);
                }
            },
            .detect => {
                if (self.expected_token != null) return error.LinkDown;
                self.state = .raw;
                try self.sendAll(bytes, 100);
            },
            .closed => return error.LinkDown,
        }
    }

    fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
        const self = from(ctx);
        return switch (self.state) {
            .detect => self.detectAndReceive(into),
            .raw => self.drainRaw(into),
            .websocket => self.receiveWebsocket(into),
            .closed => error.LinkDown,
        };
    }

    fn poll(ctx: *anyopaque) usize {
        const self = from(ctx);
        switch (self.state) {
            .raw => {
                if (self.rx_len > 0) return self.rx_len;
                return self.socketReady();
            },
            .websocket => {
                if (self.frame_remaining > 0 and self.rx_len > 0) {
                    return @min(self.rx_len, self.frame_remaining);
                }
                if (self.rx_len > 0) return self.rx_len;
                return self.socketReady();
            },
            .detect => {
                if (self.rx_len > 0) return self.rx_len;
                return self.socketReady();
            },
            .closed => return 0,
        }
    }

    fn detectAndReceive(self: *Connection, into: []u8) rpc.Transport.Error!usize {
        const room = self.rx_buf.len - (self.rx_start + self.rx_len);
        if (room > 0) {
            const got = try self.readSocket(self.rx_buf[self.rx_start + self.rx_len ..]);
            self.rx_len += got;
        }
        if (self.rx_len == 0) return 0;

        const available = self.rx_buf[self.rx_start .. self.rx_start + self.rx_len];
        if (available[0] != 'G') {
            if (self.expected_token != null) return error.BadMessage;
            self.state = .raw;
            return self.drainRaw(into);
        }
        if (available.len < 4) return 0;
        if (!std.mem.startsWith(u8, available, "GET ")) {
            if (self.expected_token != null) return error.BadMessage;
            self.state = .raw;
            return self.drainRaw(into);
        }

        const end_idx = ws_handshake.findHeaderEnd(available) orelse {
            if (self.rx_len == self.rx_buf.len) return error.BadMessage;
            return 0;
        };

        const http_data = available[0..end_idx];
        try self.performHandshake(http_data);

        self.rx_start += end_idx;
        self.rx_len -= end_idx;
        self.state = .websocket;
        return 0;
    }

    fn performHandshake(self: *Connection, http_data: []const u8) rpc.Transport.Error!void {
        const req = ws_handshake.parseRequest(http_data) catch return error.BadMessage;
        if (!req.is_websocket) return error.BadMessage;
        if (!ws_handshake.verifyBearer(req, self.expected_token)) {
            self.sendAll(ws_handshake.unauthorized_response, 100) catch |err| {
                std.log.debug("ws: unauthorized write failed: {s}", .{@errorName(err)});
            };
            return error.BadMessage;
        }
        self.wants_observer = req.wants_observer;
        self.last_pong_ns = std.Io.Clock.awake.now(self.io).nanoseconds;

        var accept_key: [ws_handshake.accept_len]u8 = undefined;
        ws_handshake.computeAccept(req.key, &accept_key);

        var resp_buf: [ws_handshake.response_buf_size]u8 = undefined;
        const resp = ws_handshake.formatResponse(&accept_key, &resp_buf) catch return error.BadMessage;

        try self.sendAll(resp, 1000);
    }

    fn drainRaw(self: *Connection, into: []u8) rpc.Transport.Error!usize {
        if (self.rx_len > 0) {
            const to_copy = @min(self.rx_len, into.len);
            @memcpy(into[0..to_copy], self.rx_buf[self.rx_start .. self.rx_start + to_copy]);
            self.rx_start += to_copy;
            self.rx_len -= to_copy;
            if (self.rx_len == 0) self.rx_start = 0;
            return to_copy;
        }
        return self.readSocket(into);
    }

    fn receiveWebsocket(self: *Connection, into: []u8) rpc.Transport.Error!usize {
        while (true) {
            if (self.frame_remaining > 0) return self.deliverPayload(into);
            const hdr = (try self.nextWsHeader()) orelse return 0;
            if (!hdr.masked) return error.BadMessage;
            switch (hdr.opcode) {
                .binary, .continuation => return self.receiveDataFrame(hdr, into),
                .ping, .pong, .close => if (!(try self.handleWsControl(hdr))) return 0,
                else => return error.BadMessage,
            }
        }
    }

    fn receiveDataFrame(self: *Connection, hdr: ws_frame.Header, into: []u8) rpc.Transport.Error!usize {
        const want_frag = hdr.opcode == .continuation;
        if (self.in_fragmented_binary != want_frag) return error.BadMessage;
        self.in_fragmented_binary = !hdr.fin;
        return self.startDataFrame(hdr, into);
    }

    fn handleWsControl(self: *Connection, hdr: ws_frame.Header) rpc.Transport.Error!bool {
        switch (hdr.opcode) {
            .ping => return self.handleWsPing(hdr),
            .pong => {
                if (!self.consumeControlFrame(hdr)) return false;
                self.last_pong_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
                return true;
            },
            .close => {
                _ = try self.handleWsClose();
                return false;
            },
            else => return error.BadMessage,
        }
    }

    fn nextWsHeader(self: *Connection) rpc.Transport.Error!?ws_frame.Header {
        self.compactRx();
        if (self.rx_buf.len > self.rx_len) {
            self.rx_len += try self.readSocket(self.rx_buf[self.rx_len..]);
        }
        if (self.rx_len == 0) return null;
        return ws_frame.parseHeader(self.rx_buf[0..self.rx_len]) catch return error.BadMessage;
    }

    fn consumeControlFrame(self: *Connection, hdr: ws_frame.Header) bool {
        const total_len = hdr.header_len + hdr.payload_len;
        if (self.rx_len < total_len) return false;
        self.rx_start = total_len;
        self.rx_len -= total_len;
        return true;
    }

    fn handleWsPing(self: *Connection, hdr: ws_frame.Header) rpc.Transport.Error!bool {
        const total_len = hdr.header_len + hdr.payload_len;
        if (self.rx_len < total_len) return false;
        var ping_payload: [125]u8 = undefined;
        @memcpy(ping_payload[0..hdr.payload_len], self.rx_buf[hdr.header_len..total_len]);
        if (hdr.masked) ws_frame.unmask(ping_payload[0..hdr.payload_len], hdr.mask);
        try self.sendPong(ping_payload[0..hdr.payload_len]);
        self.rx_start = total_len;
        self.rx_len -= total_len;
        return true;
    }

    fn handleWsClose(self: *Connection) rpc.Transport.Error!usize {
        var close_hdr: [10]u8 = undefined;
        const close_bytes = ws_frame.encodeServerHeader(&close_hdr, .close, 0);
        self.sendAll(close_bytes, 100) catch |err| {
            std.log.debug("ws_transport: close frame send failed: {s}", .{@errorName(err)});
        };
        self.state = .closed;
        return error.LinkDown;
    }

    fn startDataFrame(self: *Connection, hdr: ws_frame.Header, into: []u8) rpc.Transport.Error!usize {
        self.frame_remaining = hdr.payload_len;
        self.frame_mask = hdr.mask;
        self.frame_mask_offset = 0;
        self.rx_start = hdr.header_len;
        self.rx_len -= hdr.header_len;
        return self.deliverPayload(into);
    }

    fn deliverPayload(self: *Connection, into: []u8) rpc.Transport.Error!usize {
        if (into.len == 0 or self.frame_remaining == 0) return 0;
        if (self.rx_len > 0) {
            const to_take = @min(@min(self.rx_len, self.frame_remaining), into.len);
            for (0..to_take) |i| {
                into[i] = self.rx_buf[self.rx_start + i] ^ self.frame_mask[(self.frame_mask_offset + i) % 4];
            }
            self.rx_start += to_take;
            self.rx_len -= to_take;
            self.frame_remaining -= to_take;
            self.frame_mask_offset += to_take;
            if (self.rx_len == 0) self.rx_start = 0;
            return to_take;
        }

        const to_read = @min(self.frame_remaining, into.len);
        const got = try self.readSocket(into[0..to_read]);
        if (got == 0) return 0;
        for (0..got) |i| {
            into[i] ^= self.frame_mask[(self.frame_mask_offset + i) % 4];
        }
        self.frame_remaining -= got;
        self.frame_mask_offset += got;
        return got;
    }

    pub fn sendPing(self: *Connection, payload: []const u8) rpc.Transport.Error!void {
        if (self.state != .websocket) return;
        const clamped = @min(payload.len, 125);
        var packet: [135]u8 = undefined;
        const hdr = ws_frame.encodeServerHeader(&packet, .ping, clamped);
        if (clamped > 0) @memcpy(packet[hdr.len..][0..clamped], payload[0..clamped]);
        try self.sendAll(packet[0 .. hdr.len + clamped], 100);
    }

    fn sendPong(self: *Connection, payload: []const u8) rpc.Transport.Error!void {
        var packet: [135]u8 = undefined;
        const hdr = ws_frame.encodeServerHeader(&packet, .pong, payload.len);
        if (payload.len > 0) {
            @memcpy(packet[hdr.len..][0..payload.len], payload);
        }
        try self.sendAll(packet[0 .. hdr.len + payload.len], 100);
    }

    fn compactRx(self: *Connection) void {
        if (self.rx_start > 0 and self.rx_len > 0) {
            std.mem.copyForwards(
                u8,
                self.rx_buf[0..self.rx_len],
                self.rx_buf[self.rx_start .. self.rx_start + self.rx_len],
            );
            self.rx_start = 0;
        } else if (self.rx_len == 0) {
            self.rx_start = 0;
        }
    }
};

const ws_transport = @This();
const test_io = std.testing.io;

fn testPair() ![2]Connection {
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(test_io, .{});
    defer listener.deinit(test_io);
    const client = try Connection.tcp(test_io, listener.socket.address);
    errdefer client.stream.close(test_io);
    try std.testing.expect((try sock_ready.wait(test_io, listener.socket.handle, 1000)).any());
    return .{ .{ .stream = try listener.accept(test_io), .io = test_io }, client };
}

test "ws_transport auto-detects raw TCP client and passes greeting with zero loss" {
    var peers = try testPair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }

    const server_t = peers[0].transport();
    const client_t = peers[1].transport();

    // Client sends raw RPC hello
    const raw_hello = [_]u8{ 0x0A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x52, 0x38, 0x41, 0x52 };
    try client_t.vtable.send(client_t.ctx, &raw_hello);

    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    var rx_buf: [32]u8 = undefined;
    const got = try server_t.vtable.receive(server_t.ctx, &rx_buf);
    try std.testing.expectEqual(@as(usize, 10), got);
    try std.testing.expectEqualSlices(u8, &raw_hello, rx_buf[0..got]);
    try std.testing.expectEqual(ws_transport.State.raw, peers[0].state);

    // Server sends raw reply
    try server_t.vtable.send(server_t.ctx, "raw_reply");
    try std.testing.expect((try sock_ready.wait(test_io, peers[1].stream.socket.handle, 1000)).any());

    var client_rx: [32]u8 = undefined;
    const client_got = try client_t.vtable.receive(client_t.ctx, &client_rx);
    try std.testing.expectEqual(@as(usize, 9), client_got);
    try std.testing.expectEqualStrings("raw_reply", client_rx[0..client_got]);
}

test "ws_transport handles HTTP GET WebSocket upgrade and transitions to websocket" {
    var peers = try testPair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }

    const server_t = peers[0].transport();

    // Raw HTTP GET request from client
    const upgrade_req =
        "GET /ws HTTP/1.1\r\n" ++
        "Host: localhost\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: http://localhost:4200\r\n" ++
        "Sec-WebSocket-Version: 13\r\n\r\n";

    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, upgrade_req, 1000);

    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    // Server receives: triggers auto-detection, performs handshake, returns 0 payload
    var server_rx: [64]u8 = undefined;
    const initial_got = try server_t.vtable.receive(server_t.ctx, &server_rx);
    try std.testing.expectEqual(@as(usize, 0), initial_got);
    try std.testing.expectEqual(ws_transport.State.websocket, peers[0].state);

    // Client verifies HTTP 101 response
    try std.testing.expect((try sock_ready.wait(test_io, peers[1].stream.socket.handle, 1000)).any());
    var resp_buf: [256]u8 = undefined;
    var vec = [_][]u8{&resp_buf};
    const resp_got = try peers[1].stream.readWithControl(test_io, &vec, &.{});
    const resp_str = resp_buf[0..resp_got.data_len];
    try std.testing.expect(std.mem.startsWith(u8, resp_str, "HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp_str, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);

    // Now client sends masked binary frame: payload "hello_ws"
    const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
    var masked_payload: [8]u8 = undefined;
    @memcpy(&masked_payload, "hello_ws");
    ws_frame.unmask(&masked_payload, mask);

    var client_frame: [14]u8 = undefined;
    client_frame[0] = 0x82; // FIN + binary
    client_frame[1] = 0x80 | 8; // MASK + len 8
    @memcpy(client_frame[2..6], &mask);
    @memcpy(client_frame[6..14], &masked_payload);

    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &client_frame, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    const ws_got = try server_t.vtable.receive(server_t.ctx, &server_rx);
    try std.testing.expectEqual(@as(usize, 8), ws_got);
    try std.testing.expectEqualStrings("hello_ws", server_rx[0..ws_got]);

    // Server sends binary frame back
    try server_t.vtable.send(server_t.ctx, "ws_reply");

    var raw_reply_buf: [64]u8 = undefined;
    var reply_len: usize = 0;
    while (reply_len < 10) {
        try std.testing.expect((try sock_ready.wait(test_io, peers[1].stream.socket.handle, 1000)).any());
        var reply_vec = [_][]u8{raw_reply_buf[reply_len..]};
        const chunk = try peers[1].stream.readWithControl(test_io, &reply_vec, &.{});
        if (chunk.data_len == 0) break;
        reply_len += chunk.data_len;
    }
    const raw_reply = raw_reply_buf[0..reply_len];
    try std.testing.expectEqual(@as(u8, 0x82), raw_reply[0]); // Unmasked server binary
    try std.testing.expectEqual(@as(u8, 8), raw_reply[1]);
    try std.testing.expectEqualStrings("ws_reply", raw_reply[2..10]);
}

test "ws_transport answers Ping with Pong immediately without interrupting receive" {
    var peers = try testPair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }

    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    // Client sends masked Ping frame (opcode 0x09) with payload "ping_test"
    const mask = [4]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var masked_ping: [9]u8 = undefined;
    @memcpy(&masked_ping, "ping_test");
    ws_frame.unmask(&masked_ping, mask);

    var ping_frame: [15]u8 = undefined;
    ping_frame[0] = 0x89; // FIN + ping
    ping_frame[1] = 0x80 | 9; // MASK + len 9
    @memcpy(ping_frame[2..6], &mask);
    @memcpy(ping_frame[6..15], &masked_ping);

    // Also send binary frame immediately after ping
    var masked_bin: [4]u8 = undefined;
    @memcpy(&masked_bin, "data");
    ws_frame.unmask(&masked_bin, mask);
    var bin_frame: [10]u8 = undefined;
    bin_frame[0] = 0x82; // FIN + binary
    bin_frame[1] = 0x80 | 4;
    @memcpy(bin_frame[2..6], &mask);
    @memcpy(bin_frame[6..10], &masked_bin);

    var combined: [25]u8 = undefined;
    @memcpy(combined[0..15], &ping_frame);
    @memcpy(combined[15..25], &bin_frame);
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &combined, 1000);

    var rx_buf: [32]u8 = undefined;
    var got: usize = 0;
    while (got == 0) {
        try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
        got = try server_t.vtable.receive(server_t.ctx, &rx_buf);
    }
    try std.testing.expectEqual(@as(usize, 4), got);
    try std.testing.expectEqualStrings("data", rx_buf[0..got]);

    // Client checks Pong frame was received
    try std.testing.expect((try sock_ready.wait(test_io, peers[1].stream.socket.handle, 1000)).any());
    var pong_buf: [32]u8 = undefined;
    var vec = [_][]u8{&pong_buf};
    const pong_got = try peers[1].stream.readWithControl(test_io, &vec, &.{});
    const pong_data = pong_buf[0..pong_got.data_len];
    try std.testing.expectEqual(@as(u8, 0x8A), pong_data[0]); // Unmasked Pong
    try std.testing.expectEqual(@as(u8, 9), pong_data[1]);
    try std.testing.expectEqualStrings("ping_test", pong_data[2..11]);
}

test "ws_transport handles Close frame and returns error.LinkDown" {
    var peers = try testPair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }

    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    // Client sends masked Close frame (opcode 0x08)
    const mask = [4]u8{ 1, 2, 3, 4 };
    var close_frame: [6]u8 = undefined;
    close_frame[0] = 0x88; // FIN + close
    close_frame[1] = 0x80 | 0; // MASK + len 0
    @memcpy(close_frame[2..6], &mask);

    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &close_frame, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    var rx_buf: [32]u8 = undefined;
    try std.testing.expectError(error.LinkDown, server_t.vtable.receive(server_t.ctx, &rx_buf));
    try std.testing.expectEqual(ws_transport.State.closed, peers[0].state);

    // Client receives Close response from server
    try std.testing.expect((try sock_ready.wait(test_io, peers[1].stream.socket.handle, 1000)).any());
    var close_reply: [16]u8 = undefined;
    var vec = [_][]u8{&close_reply};
    const got = try peers[1].stream.readWithControl(test_io, &vec, &.{});
    try std.testing.expect(got.data_len >= 2);
    try std.testing.expectEqual(@as(u8, 0x88), close_reply[0]);
}

test "ws_transport poll reports buffered bytes and socket readiness" {
    var peers = try testPair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }

    const server_t = peers[0].transport();
    try std.testing.expectEqual(@as(usize, 0), server_t.vtable.poll(server_t.ctx));

    peers[0].rx_len = 10;
    try std.testing.expect(server_t.vtable.poll(server_t.ctx) > 0);
}

test "ws_transport reassembles fragmented binary + continuation frames and rejects stray continuation" {
    var peers = try testPair();
    defer {
        for (&peers) |*peer| {
            peer.close();
        }
    }

    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    const mask1 = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
    var part1: [5]u8 = undefined;
    @memcpy(&part1, "hello");
    ws_frame.unmask(&part1, mask1);

    var frame1: [11]u8 = undefined;
    frame1[0] = 0x02; // FIN=0 + binary
    frame1[1] = 0x80 | 5;
    @memcpy(frame1[2..6], &mask1);
    @memcpy(frame1[6..11], &part1);

    const mask2 = [4]u8{ 0x55, 0x66, 0x77, 0x88 };
    var part2: [6]u8 = undefined;
    @memcpy(&part2, "_world");
    ws_frame.unmask(&part2, mask2);

    var frame2: [12]u8 = undefined;
    frame2[0] = 0x80; // FIN=1 + continuation (0x00)
    frame2[1] = 0x80 | 6;
    @memcpy(frame2[2..6], &mask2);
    @memcpy(frame2[6..12], &part2);

    var combined: [23]u8 = undefined;
    @memcpy(combined[0..11], &frame1);
    @memcpy(combined[11..23], &frame2);
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &combined, 1000);

    var out: [32]u8 = undefined;
    var total: usize = 0;
    while (total < 11) {
        const can_read = (try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any();
        try std.testing.expect(can_read or peers[0].rx_len > 0);
        total += try server_t.vtable.receive(server_t.ctx, out[total..]);
    }
    try std.testing.expectEqualStrings("hello_world", out[0..total]);

    // Stray continuation frame when not in fragmented state returns error.BadMessage
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &frame2, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.BadMessage, server_t.vtable.receive(server_t.ctx, &out));
}

test "ws_transport yields after HTTP upgrade so pipelined observer role is visible before first frame" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    const server_t = peers[0].transport();
    const mask = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
    var payload = [_]u8{ 'h', 'i' };
    ws_frame.unmask(&payload, mask);
    var combined: [512]u8 = undefined;
    const req =
        "GET /rpc?role=observer HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
    @memcpy(combined[0..req.len], req);
    combined[req.len] = 0x82;
    combined[req.len + 1] = 0x80 | 2;
    @memcpy(combined[req.len + 2 .. req.len + 6], &mask);
    @memcpy(combined[req.len + 6 .. req.len + 8], &payload);
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, combined[0 .. req.len + 8], 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    var rx: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try server_t.vtable.receive(server_t.ctx, &rx));
    try std.testing.expect(peers[0].wants_observer);
    try std.testing.expect(server_t.vtable.poll(server_t.ctx) > 0);
    const n = try server_t.vtable.receive(server_t.ctx, &rx);
    try std.testing.expectEqualStrings("hi", rx[0..n]);
}

test "ws_transport rejects unmasked client control frames and pre-auth raw send" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    peers[0].expected_token = "tok";
    const server_t = peers[0].transport();
    try std.testing.expectError(error.LinkDown, server_t.vtable.send(server_t.ctx, "raw"));
    peers[0].state = .websocket;
    const unmasked_ping = [_]u8{ 0x89, 0x02, 'h', 'i' };
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &unmasked_ping, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    var rx: [16]u8 = undefined;
    try std.testing.expectError(error.BadMessage, server_t.vtable.receive(server_t.ctx, &rx));
}
