//! Auto-detecting RPC byte transport over connected TCP/Unix sockets and WebSockets
//! (RA8EMU-1241, hardened in RA8EMU-1503). Transparently detects HTTP GET
//! `Upgrade: websocket` and `POST /auth/ws-ticket` vs raw TCP RPC greetings.
const builtin = @import("builtin");
const std = @import("std");

const auth_jwks = @import("auth_jwks.zig");
const auth_policy = @import("auth_policy.zig");
const caps = @import("session/capabilities.zig");
const rpc = @import("ra8_rpc_wire");
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;
const ws_frame = @import("ws_frame.zig");
const ws_handshake = @import("ws_handshake.zig");
const ws_tickets = @import("ws_tickets.zig");

pub const State = enum { detect, raw, websocket, closed };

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
    auth_policy: ?*const auth_policy.PolicyFile = null,
    authenticated_principal: ?caps.Principal = null,
    policy: ws_handshake.Policy = .{},
    tickets: ?*ws_tickets.Store = null,
    oauth_resource: ?[]const u8 = null,
    oauth_issuer: ?[]const u8 = null,
    wants_observer: bool = false,
    authenticated: bool = false,
    auth_failed: bool = false,
    ticket_issued: bool = false,
    granted_role: ws_tickets.PeerRole = .controller,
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
    pub fn sendRawHttp(self: *Connection, response: []const u8) void {
        self.sendAll(response, 100) catch |err| {
            std.log.debug("ws: http error write failed: {s}", .{@errorName(err)});
        };
    }

    const vtable: rpc.Transport.VTable = .{ .send = send, .receive = receive, .poll = poll };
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
        if (!(self.waitSocket(0) catch return error.LinkDown).any()) return 0;
        if (self.unix_socket) return sock_unix.read(self.io, self.stream.socket.handle, into);
        var vec = [_][]u8{into};
        return (self.stream.readWithControl(self.io, &vec, &.{}) catch return error.LinkDown).data_len;
    }

    fn send(ctx: *anyopaque, bytes: []const u8) rpc.Transport.Error!void {
        const self = from(ctx);
        switch (self.state) {
            .raw => try self.sendAll(bytes, 100),
            .websocket => try self.sendWsBinary(bytes),
            .detect => {
                if (self.authEnabled()) return error.LinkDown;
                self.state = .raw;
                try self.sendAll(bytes, 100);
            },
            .closed => return error.LinkDown,
        }
    }

    fn sendWsBinary(self: *Connection, bytes: []const u8) rpc.Transport.Error!void {
        if (bytes.len <= 2048) {
            var packet: [2048 + 10]u8 = undefined;
            const hdr = ws_frame.encodeServerHeader(&packet, .binary, bytes.len);
            @memcpy(packet[hdr.len..][0..bytes.len], bytes);
            return self.sendAll(packet[0 .. hdr.len + bytes.len], 100);
        }
        var hdr_buf: [10]u8 = undefined;
        const hdr = ws_frame.encodeServerHeader(&hdr_buf, .binary, bytes.len);
        try self.sendAll(hdr, 100);
        return self.sendAll(bytes, 100);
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
        return switch (self.state) {
            .raw, .detect => if (self.rx_len > 0) self.rx_len else self.socketReady(),
            .websocket => if (self.frame_remaining > 0 and self.rx_len > 0)
                @min(self.rx_len, self.frame_remaining)
            else if (self.rx_len > 0) self.rx_len else self.socketReady(),
            .closed => 0,
        };
    }

    /// Advance pre-auth protocol detection without dispatching RPC bytes.
    /// Returns `true` once the connection transitions to `.raw` or `.websocket`.
    pub fn pollDetect(self: *Connection) rpc.Transport.Error!bool {
        if (self.state != .detect) return self.state != .closed;
        const room = self.rx_buf.len - (self.rx_start + self.rx_len);
        if (room > 0) {
            self.rx_len += try self.readSocket(self.rx_buf[self.rx_start + self.rx_len ..]);
        }
        if (self.rx_len == 0) return false;
        const available = self.rx_buf[self.rx_start .. self.rx_start + self.rx_len];
        if (ws_handshake.isPartialHttpPrefix(available)) return false;
        if (self.wantsOAuthMetadata(available)) return self.finishOAuthMetadata(available);
        if (std.mem.startsWith(u8, available, "GET ")) return self.finishWsUpgrade(available);
        if (ws_handshake.isTicketExchange(available)) return self.finishTicketExchange(available);
        if (self.authEnabled()) return error.BadMessage;
        self.state = .raw;
        self.granted_role = .controller;
        return true;
    }

    fn detectAndReceive(self: *Connection, into: []u8) rpc.Transport.Error!usize {
        if (!(try self.pollDetect())) return 0;
        return if (self.state == .raw) self.drainRaw(into) else 0;
    }

    fn wantsOAuthMetadata(self: *const Connection, avail: []const u8) bool {
        return self.oauth_resource != null and self.oauth_issuer != null and ws_handshake.isOAuthMetadata(avail);
    }
    fn finishOAuthMetadata(self: *Connection, avail: []const u8) rpc.Transport.Error!bool {
        if (ws_handshake.findHeaderEnd(avail) == null) return self.incompleteHttp();
        var buf: [768]u8 = undefined;
        const r = auth_jwks.formatProtectedResourceHttp(self.oauth_resource.?, self.oauth_issuer.?, &buf) catch {
            return error.BadMessage;
        };
        return self.finishOneShotHttp(r);
    }
    fn incompleteHttp(self: *const Connection) rpc.Transport.Error!bool {
        return if (self.rx_len == self.rx_buf.len) error.BadMessage else false;
    }
    fn finishOneShotHttp(self: *Connection, resp: []const u8) rpc.Transport.Error!bool {
        self.sendAll(resp, 1000) catch |err| std.log.debug("ws: http reply failed: {s}", .{@errorName(err)});
        self.ticket_issued = true;
        self.state = .closed;
        return error.LinkDown;
    }
    fn finishWsUpgrade(self: *Connection, available: []const u8) rpc.Transport.Error!bool {
        const end_idx = ws_handshake.findHeaderEnd(available) orelse return self.incompleteHttp();
        try self.performHandshake(available[0..end_idx]);
        self.rx_start += end_idx;
        self.rx_len -= end_idx;
        self.state = .websocket;
        return true;
    }
    fn finishTicketExchange(self: *Connection, available: []const u8) rpc.Transport.Error!bool {
        const end_idx = ws_handshake.findHeaderEnd(available) orelse return self.incompleteHttp();
        if (self.tickets == null or self.auth_policy != null) {
            self.sendRawHttp(ws_handshake.not_found_response);
            return error.BadMessage;
        }
        const req = ws_handshake.parseTicketRequest(available[0..end_idx], self.policy) catch |err| {
            self.sendRawHttp(ws_handshake.errorResponse(err));
            return error.BadMessage;
        };
        if (!ws_handshake.verifyToken(req.bearer_token, self.expected_token)) {
            self.auth_failed = true;
            self.sendRawHttp(ws_handshake.unauthorized_response);
            return error.BadMessage;
        }
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        const role: ws_tickets.PeerRole = if (req.wants_observer) .observer else .controller;
        const ticket = self.tickets.?.issue(self.io, role, now);
        var resp_buf: [ws_handshake.ticket_response_buf_size]u8 = undefined;
        const resp = ws_handshake.formatTicketResponse(&ticket, &resp_buf) catch return error.BadMessage;
        return self.finishOneShotHttp(resp);
    }
    fn performHandshake(self: *Connection, http_data: []const u8) rpc.Transport.Error!void {
        const req = ws_handshake.parseRequestWithPolicy(http_data, self.policy) catch |err| {
            self.sendRawHttp(ws_handshake.errorResponse(err));
            return error.BadMessage;
        };
        if (!req.is_websocket) return error.BadMessage;
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        const role = self.authenticateRequest(req, now) orelse {
            self.auth_failed = true;
            self.sendRawHttp(ws_handshake.unauthorized_response);
            return error.BadMessage;
        };
        self.authenticated = true;
        self.wants_observer = req.wants_observer;
        self.granted_role = if (req.wants_observer) .observer else role;
        self.last_pong_ns = now;

        var accept_key: [ws_handshake.accept_len]u8 = undefined;
        ws_handshake.computeAccept(req.key, &accept_key);
        var resp_buf: [ws_handshake.response_buf_size]u8 = undefined;
        const resp = ws_handshake.formatResponseWithProtocol(&accept_key, req.selected_protocol, &resp_buf) catch {
            return error.BadMessage;
        };
        try self.sendAll(resp, 1000);
    }
    fn authEnabled(self: *const Connection) bool {
        return self.expected_token != null or self.auth_policy != null;
    }
    fn authenticateRequest(self: *Connection, req: ws_handshake.Request, now: i96) ?ws_tickets.PeerRole {
        if (self.auth_policy) |pf| {
            const tok = req.bearer_token orelse return null;
            const principal = pf.authenticate(tok) orelse return null;
            self.authenticated_principal = principal;
            return if (principal.kind == .mcp_observer) .observer else .controller;
        }
        if (self.expected_token == null) return .controller;
        if (req.ws_ticket) |ticket| {
            if (self.tickets) |store| {
                if (store.redeem(ticket, now)) |role| return role;
            }
        }
        return if (ws_handshake.verifyBearer(req, self.expected_token)) .controller else null;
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
                .binary, .continuation => {
                    try self.startDataFrame(hdr);
                    if (self.frame_remaining == 0) continue;
                    return self.deliverPayload(into);
                },
                .ping, .pong, .close => if (!(try self.handleWsControl(hdr))) return 0,
                else => return error.BadMessage,
            }
        }
    }
    fn handleWsControl(self: *Connection, hdr: ws_frame.Header) rpc.Transport.Error!bool {
        return switch (hdr.opcode) {
            .ping => self.handleWsPing(hdr),
            .pong => blk: {
                if (!self.consumeControlFrame(hdr)) break :blk false;
                self.last_pong_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
                break :blk true;
            },
            .close => blk: {
                _ = try self.handleWsClose();
                break :blk false;
            },
            else => error.BadMessage,
        };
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
        self.sendControlFrame(.close, &.{}) catch |err| std.log.debug("ws: close failed: {s}", .{@errorName(err)});
        self.state = .closed;
        return error.LinkDown;
    }
    fn startDataFrame(self: *Connection, hdr: ws_frame.Header) rpc.Transport.Error!void {
        const want_frag = hdr.opcode == .continuation;
        if (self.in_fragmented_binary != want_frag) return error.BadMessage;
        self.in_fragmented_binary = !hdr.fin;
        self.frame_remaining = hdr.payload_len;
        self.frame_mask = hdr.mask;
        self.frame_mask_offset = 0;
        self.rx_start = hdr.header_len;
        self.rx_len -= hdr.header_len;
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
        try self.sendControlFrame(.ping, payload[0..@min(payload.len, 125)]);
    }
    fn sendPong(self: *Connection, payload: []const u8) rpc.Transport.Error!void {
        try self.sendControlFrame(.pong, payload);
    }
    fn sendControlFrame(self: *Connection, opcode: ws_frame.Opcode, payload: []const u8) rpc.Transport.Error!void {
        var packet: [135]u8 = undefined;
        const hdr = ws_frame.encodeServerHeader(&packet, opcode, payload.len);
        if (payload.len > 0) @memcpy(packet[hdr.len..][0..payload.len], payload);
        try self.sendAll(packet[0 .. hdr.len + payload.len], 100);
    }
    fn compactRx(self: *Connection) void {
        if (self.rx_start > 0 and self.rx_len > 0) {
            const src = self.rx_buf[self.rx_start .. self.rx_start + self.rx_len];
            std.mem.copyForwards(u8, self.rx_buf[0..self.rx_len], src);
        }
        if (self.rx_start > 0 or self.rx_len == 0) self.rx_start = 0;
    }
};

test "ws_transport auto-detects raw TCP client and passes greeting with zero loss" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };

    const server_t = peers[0].transport();
    const client_t = peers[1].transport();
    const raw_hello = [_]u8{ 0x0A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x52, 0x38, 0x41, 0x52 };
    try client_t.vtable.send(client_t.ctx, &raw_hello);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    var rx_buf: [32]u8 = undefined;
    const got = try server_t.vtable.receive(server_t.ctx, &rx_buf);
    try std.testing.expectEqual(@as(usize, 10), got);
    try std.testing.expectEqualSlices(u8, &raw_hello, rx_buf[0..got]);
    try std.testing.expectEqual(ws_transport.State.raw, peers[0].state);

    try server_t.vtable.send(server_t.ctx, "raw_reply");
    try std.testing.expect((try sock_ready.wait(test_io, peers[1].stream.socket.handle, 1000)).any());
    var client_rx: [32]u8 = undefined;
    const client_got = try client_t.vtable.receive(client_t.ctx, &client_rx);
    try std.testing.expectEqualStrings("raw_reply", client_rx[0..client_got]);
}

test "ws_transport handles HTTP GET WebSocket upgrade and transitions to websocket" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };

    const server_t = peers[0].transport();
    const upgrade_req =
        "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: http://localhost:4200\r\nSec-WebSocket-Version: 13\r\n\r\n";
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, upgrade_req, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    var server_rx: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try server_t.vtable.receive(server_t.ctx, &server_rx));
    try std.testing.expectEqual(ws_transport.State.websocket, peers[0].state);

    var resp_buf: [256]u8 = undefined;
    const resp_str = try readHttpReply(&peers[1], &resp_buf);
    try std.testing.expect(std.mem.startsWith(u8, resp_str, "HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp_str, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);

    const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
    var masked_payload: [8]u8 = undefined;
    @memcpy(&masked_payload, "hello_ws");
    ws_frame.unmask(&masked_payload, mask);
    var client_frame: [14]u8 = undefined;
    client_frame[0] = 0x82;
    client_frame[1] = 0x80 | 8;
    @memcpy(client_frame[2..6], &mask);
    @memcpy(client_frame[6..14], &masked_payload);
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &client_frame, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    const ws_got = try server_t.vtable.receive(server_t.ctx, &server_rx);
    try std.testing.expectEqualStrings("hello_ws", server_rx[0..ws_got]);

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
    try std.testing.expectEqual(@as(u8, 0x82), raw_reply_buf[0]);
    try std.testing.expectEqual(@as(u8, 8), raw_reply_buf[1]);
    try std.testing.expectEqualStrings("ws_reply", raw_reply_buf[2..10]);
}

test "ws_transport answers Ping with Pong immediately without interrupting receive" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    const mask = [4]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var masked_ping: [9]u8 = undefined;
    @memcpy(&masked_ping, "ping_test");
    ws_frame.unmask(&masked_ping, mask);
    var ping_frame: [15]u8 = undefined;
    ping_frame[0] = 0x89;
    ping_frame[1] = 0x80 | 9;
    @memcpy(ping_frame[2..6], &mask);
    @memcpy(ping_frame[6..15], &masked_ping);

    var masked_bin: [4]u8 = undefined;
    @memcpy(&masked_bin, "data");
    ws_frame.unmask(&masked_bin, mask);
    var bin_frame: [10]u8 = undefined;
    bin_frame[0] = 0x82;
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
    try std.testing.expectEqualStrings("data", rx_buf[0..got]);

    var pong_buf: [32]u8 = undefined;
    const pong_data = try readHttpReply(&peers[1], &pong_buf);
    try std.testing.expectEqual(@as(u8, 0x8A), pong_data[0]);
    try std.testing.expectEqualStrings("ping_test", pong_data[2..11]);
}

test "ws_transport handles Close frame and returns error.LinkDown" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    const mask = [4]u8{ 1, 2, 3, 4 };
    var close_frame: [6]u8 = undefined;
    close_frame[0] = 0x88;
    close_frame[1] = 0x80;
    @memcpy(close_frame[2..6], &mask);
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &close_frame, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    var rx_buf: [32]u8 = undefined;
    try std.testing.expectError(error.LinkDown, server_t.vtable.receive(server_t.ctx, &rx_buf));
    try std.testing.expectEqual(ws_transport.State.closed, peers[0].state);

    var close_reply: [16]u8 = undefined;
    const reply = try readHttpReply(&peers[1], &close_reply);
    try std.testing.expect(reply.len >= 2);
    try std.testing.expectEqual(@as(u8, 0x88), reply[0]);
}

test "ws_transport poll reports buffered bytes and socket readiness" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    const server_t = peers[0].transport();
    try std.testing.expectEqual(@as(usize, 0), server_t.vtable.poll(server_t.ctx));
    peers[0].rx_len = 10;
    try std.testing.expect(server_t.vtable.poll(server_t.ctx) > 0);
}

test "ws_transport reassembles fragmented binary + continuation frames and rejects stray continuation" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    const mask1 = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
    var part1: [5]u8 = undefined;
    @memcpy(&part1, "hello");
    ws_frame.unmask(&part1, mask1);
    var frame1: [11]u8 = undefined;
    frame1[0] = 0x02;
    frame1[1] = 0x80 | 5;
    @memcpy(frame1[2..6], &mask1);
    @memcpy(frame1[6..11], &part1);

    const mask2 = [4]u8{ 0x55, 0x66, 0x77, 0x88 };
    var part2: [6]u8 = undefined;
    @memcpy(&part2, "_world");
    ws_frame.unmask(&part2, mask2);
    var frame2: [12]u8 = undefined;
    frame2[0] = 0x80;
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
    try std.testing.expectEqual(ws_tickets.PeerRole.observer, peers[0].granted_role);
    try std.testing.expect(server_t.vtable.poll(server_t.ctx) > 0);
    const n = try server_t.vtable.receive(server_t.ctx, &rx);
    try std.testing.expectEqualStrings("hi", rx[0..n]);
}

test "ws_transport rejects raw TCP, unmasked control frames, and pre-auth raw send when auth is enabled" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    peers[0].expected_token = "tok";
    const server_t = peers[0].transport();
    try std.testing.expectError(error.LinkDown, server_t.vtable.send(server_t.ctx, "raw"));

    const raw_hello = [_]u8{ 0x0A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x52, 0x38, 0x41, 0x52 };
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &raw_hello, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    var rx: [16]u8 = undefined;
    try std.testing.expectError(error.BadMessage, server_t.vtable.receive(server_t.ctx, &rx));

    var peers2 = try testPair();
    defer for (&peers2) |*peer| {
        peer.close();
    };
    peers2[0].state = .websocket;
    const unmasked_ping = [_]u8{ 0x89, 0x02, 'h', 'i' };
    try sock_ready.sendAll(test_io, peers2[1].stream.socket.handle, &unmasked_ping, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers2[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.BadMessage, peers2[0].transport().receive(&rx));
}

test "ws_transport sends 403 for Origin: null, 421 for spoofed Host, and 400 for ?token= / ?access_token=" {
    const cases = [_]struct { req: []const u8, status: []const u8 }{
        .{
            .req = "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
                "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nOrigin: null\r\n\r\n",
            .status = "HTTP/1.1 403 Forbidden\r\n",
        },
        .{
            .req = "GET /rpc HTTP/1.1\r\nHost: attacker.com:4567\r\nUpgrade: websocket\r\n" ++
                "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
            .status = "HTTP/1.1 421 Misdirected Request\r\n",
        },
        .{
            .req = "GET /rpc?token=leak HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
                "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
            .status = "HTTP/1.1 400 Bad Request\r\n",
        },
        .{
            .req = "GET /rpc?access_token=leak HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
                "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
            .status = "HTTP/1.1 400 Bad Request\r\n",
        },
        .{
            .req = "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
                "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
                "Origin: http://localhost:4200\r\nSec-Fetch-Site: cross-site\r\n\r\n",
            .status = "HTTP/1.1 403 Forbidden\r\n",
        },
    };
    for (cases) |tc| {
        var peers = try testPair();
        defer for (&peers) |*peer| {
            peer.close();
        };
        try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, tc.req, 1000);
        try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
        var rx: [32]u8 = undefined;
        try std.testing.expectError(error.BadMessage, peers[0].transport().receive(&rx));
        var resp_buf: [256]u8 = undefined;
        const resp = try readHttpReply(&peers[1], &resp_buf);
        try std.testing.expect(std.mem.startsWith(u8, resp, tc.status));
        try std.testing.expect(std.mem.indexOf(u8, resp, "Access-Control-Allow-Origin") == null);
    }
}

test "ws_transport exchanges POST /auth/ws-ticket for single-use WS upgrade ticket" {
    var tickets: ws_tickets.Store = .{};
    var ticket_buf: [ws_tickets.ticket_hex_len]u8 = undefined;
    {
        var peers = try testPair();
        defer for (&peers) |*peer| {
            peer.close();
        };
        peers[0].expected_token = "s3cr3t";
        peers[0].tickets = &tickets;
        const post =
            "POST /auth/ws-ticket HTTP/1.1\r\nHost: 127.0.0.1:4567\r\n" ++
            "Authorization: Bearer s3cr3t\r\nContent-Length: 0\r\n\r\n";
        try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, post, 1000);
        try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
        try std.testing.expectError(error.LinkDown, peers[0].pollDetect());
        try std.testing.expect(peers[0].ticket_issued);
        var resp_buf: [256]u8 = undefined;
        const resp = try readHttpReply(&peers[1], &resp_buf);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
        const marker = "\"ticket\":\"";
        const pos = std.mem.indexOf(u8, resp, marker).? + marker.len;
        @memcpy(&ticket_buf, resp[pos..][0..ws_tickets.ticket_hex_len]);
    }
    var upgrade_buf: [320]u8 = undefined;
    const upgrade = try std.fmt.bufPrint(
        &upgrade_buf,
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
            "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Protocol: ra8-rpc, ra8-ticket.{s}\r\n\r\n",
        .{ticket_buf},
    );
    var p1 = try testPair();
    defer for (&p1) |*peer| {
        peer.close();
    };
    p1[0].expected_token = "s3cr3t";
    p1[0].tickets = &tickets;
    try sock_ready.sendAll(test_io, p1[1].stream.socket.handle, upgrade, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, p1[0].stream.socket.handle, 1000)).any());
    try std.testing.expect(try p1[0].pollDetect());
    try std.testing.expectEqual(ws_transport.State.websocket, p1[0].state);

    var p2 = try testPair();
    defer for (&p2) |*peer| {
        peer.close();
    };
    p2[0].expected_token = "s3cr3t";
    p2[0].tickets = &tickets;
    try sock_ready.sendAll(test_io, p2[1].stream.socket.handle, upgrade, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, p2[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.BadMessage, p2[0].pollDetect());
    try std.testing.expect(p2[0].auth_failed);
}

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

fn readHttpReply(conn: *Connection, buf: []u8) ![]const u8 {
    try std.testing.expect((try sock_ready.wait(test_io, conn.stream.socket.handle, 1000)).any());
    var vec = [_][]u8{buf};
    const got = try conn.stream.readWithControl(test_io, &vec, &.{});
    return buf[0..got.data_len];
}

test "ws_transport serves RFC 9728 /.well-known/oauth-protected-resource metadata" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    peers[0].oauth_resource = "https://mcp.example.com";
    peers[0].oauth_issuer = "https://auth.example.com";
    const req = "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: 127.0.0.1:4567\r\n\r\n";
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, req, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.LinkDown, peers[0].pollDetect());
    try std.testing.expect(peers[0].ticket_issued);
    var resp_buf: [768]u8 = undefined;
    const resp = try readHttpReply(&peers[1], &resp_buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"ra8:emu.speculative\"") != null);
}

test "ws_transport handles split-packet GET /.well-known/oauth-protected-resource" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    peers[0].oauth_resource = "https://mcp.example.com";
    peers[0].oauth_issuer = "https://auth.example.com";
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, "GET /.well", 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    try std.testing.expectEqual(false, try peers[0].pollDetect());
    try std.testing.expectEqual(State.detect, peers[0].state);

    const rest = "-known/oauth-protected-resource HTTP/1.1\r\nHost: 127.0.0.1:4567\r\n\r\n";
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, rest, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.LinkDown, peers[0].pollDetect());
    try std.testing.expect(peers[0].ticket_issued);
    var resp_buf: [768]u8 = undefined;
    const resp = try readHttpReply(&peers[1], &resp_buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"ra8:emu.speculative\"") != null);
}

test "ws_transport auth_policy rejects missing/bad tokens with 401 and sets authenticated_principal" {
    const policy_json =
        "{\"tokens\":[{\"id\":\"a1\"," ++
        "\"token_sha256\":\"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824\"," ++
        "\"principal\":\"ai-analyst\",\"kind\":\"mcp_analyst\"}]}";
    const pf = try auth_policy.PolicyFile.parseJson(std.testing.allocator, policy_json);

    // Missing Authorization -> 401 fail-closed
    var p_no = try testPair();
    defer for (&p_no) |*peer| {
        peer.close();
    };
    p_no[0].auth_policy = &pf;
    const no_auth =
        "GET / HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\n\r\n";
    try sock_ready.sendAll(test_io, p_no[1].stream.socket.handle, no_auth, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, p_no[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.BadMessage, p_no[0].pollDetect());
    try std.testing.expect(p_no[0].auth_failed);
    var resp_buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try readHttpReply(&p_no[1], &resp_buf), "HTTP/1.1 401"));

    // Valid Bearer ("hello" -> sha256 2cf24dba...) -> 101 + authenticated_principal
    var p_ok = try testPair();
    defer for (&p_ok) |*peer| {
        peer.close();
    };
    p_ok[0].auth_policy = &pf;
    const ok_req =
        "GET / HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\nAuthorization: Bearer hello\r\n\r\n";
    try sock_ready.sendAll(test_io, p_ok[1].stream.socket.handle, ok_req, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, p_ok[0].stream.socket.handle, 1000)).any());
    try std.testing.expect(try p_ok[0].pollDetect());
    try std.testing.expect(std.mem.startsWith(u8, try readHttpReply(&p_ok[1], &resp_buf), "HTTP/1.1 101"));
    const principal = p_ok[0].authenticated_principal.?;
    try std.testing.expectEqualStrings("ai-analyst", principal.id);
    try std.testing.expectEqual(caps.PrincipalKind.mcp_analyst, principal.kind);
}

test "ws_transport skips zero-length binary and continuation frames without stalling" {
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    const server_t = peers[0].transport();
    peers[0].state = .websocket;

    const mask = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
    var payload: [11]u8 = undefined;
    @memcpy(&payload, "after_empty");
    ws_frame.unmask(&payload, mask);
    var ok_payload: [2]u8 = .{ 'o', 'k' };
    ws_frame.unmask(&ok_payload, mask);
    const wire = [_]u8{
        0x82, 0x80,      mask[0], mask[1], mask[2], mask[3],
        0x82, 0x80 | 11, mask[0], mask[1], mask[2], mask[3],
    } ++ payload ++ [_]u8{
        0x02, 0x80,     mask[0], mask[1], mask[2], mask[3],
        0x80, 0x80,     mask[0], mask[1], mask[2], mask[3],
        0x82, 0x80 | 2, mask[0], mask[1], mask[2], mask[3],
    } ++ ok_payload;
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, &wire, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());

    var rx_buf: [32]u8 = undefined;
    const n1 = try server_t.vtable.receive(server_t.ctx, &rx_buf);
    try std.testing.expectEqualStrings("after_empty", rx_buf[0..n1]);
    const n2 = try server_t.vtable.receive(server_t.ctx, &rx_buf);
    try std.testing.expectEqualStrings("ok", rx_buf[0..n2]);
}

test "RA8EMU-1717: POST /auth/ws-ticket under --auth-policy returns HTTP 404 Not Found cleanly" {
    const policy_json =
        "{\"tokens\":[{\"id\":\"a1\"," ++
        "\"token_sha256\":\"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824\"," ++
        "\"principal\":\"ai-analyst\",\"kind\":\"mcp_analyst\"}]}";
    const pf = try auth_policy.PolicyFile.parseJson(std.testing.allocator, policy_json);
    var tickets: ws_tickets.Store = .{};
    var peers = try testPair();
    defer for (&peers) |*peer| {
        peer.close();
    };
    peers[0].auth_policy = &pf;
    peers[0].tickets = &tickets;

    const post =
        "POST /auth/ws-ticket HTTP/1.1\r\nHost: 127.0.0.1:4567\r\n" ++
        "Authorization: Bearer hello\r\nContent-Length: 0\r\n\r\n";
    try sock_ready.sendAll(test_io, peers[1].stream.socket.handle, post, 1000);
    try std.testing.expect((try sock_ready.wait(test_io, peers[0].stream.socket.handle, 1000)).any());
    try std.testing.expectError(error.BadMessage, peers[0].pollDetect());
    var resp_buf: [256]u8 = undefined;
    const resp = try readHttpReply(&peers[1], &resp_buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 404 Not Found\r\n"));
}
