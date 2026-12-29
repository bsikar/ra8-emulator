//! Mode 2 `--attach` target parser, secret token-file loader, and WebSocket
//! client adapter implementing `ra8_rpc_wire.Transport`.
const builtin = @import("builtin");
const rpc = @import("ra8_rpc_wire");
const sock_ready = @import("ra8_host").sock.ready;
const std = @import("std");
const ws_frame = @import("ra8_rpc").ws_frame;

const Sha1 = std.crypto.hash.Sha1;
const b64_std = std.base64.standard;
const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const AttachSpec = union(enum) {
    unix: []const u8,
    tcp: std.Io.net.IpAddress,
    ws: WsEndpoint,
};

pub const WsEndpoint = struct {
    tls: bool,
    host: []const u8,
    port: u16,
    path: []const u8,
};

pub const TokenFileError = error{
    EmptyToken,
    TokenTooLarge,
    InsecureTokenPermissions,
    NotARegularFile,
};

fn parseWsUrl(rest: []const u8, is_tls: bool) !AttachSpec {
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':');
    const host = if (colon) |c| authority[0..c] else authority;
    const default_port: u16 = if (is_tls) 443 else 80;
    const port: u16 = if (colon) |c|
        try std.fmt.parseInt(u16, authority[c + 1 ..], 10)
    else
        default_port;
    if (host.len == 0) return error.InvalidAttachTarget;
    return .{ .ws = .{ .tls = is_tls, .host = host, .port = port, .path = path } };
}

/// Parses `--attach` target specs: `unix:PATH`, `tcp:HOST:PORT`, `ws://HOST:PORT/path`, `wss://...`.
pub fn parseAttachTarget(spec: []const u8) !AttachSpec {
    if (std.mem.startsWith(u8, spec, "unix:")) {
        const path = spec["unix:".len..];
        if (path.len == 0) return error.InvalidAttachTarget;
        return .{ .unix = path };
    }
    if (std.mem.startsWith(u8, spec, "tcp:")) {
        return .{ .tcp = try std.Io.net.IpAddress.parseLiteral(spec["tcp:".len..]) };
    }
    if (std.mem.startsWith(u8, spec, "ws://")) {
        return parseWsUrl(spec["ws://".len..], false);
    }
    if (std.mem.startsWith(u8, spec, "wss://")) {
        return parseWsUrl(spec["wss://".len..], true);
    }
    return error.InvalidAttachTarget;
}

/// Reads a bearer token from `--token-file`, rejecting symlinks, non-regular files,
/// and group/world-readable files on POSIX.
pub fn readTokenFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{
        .mode = .read_only,
        .follow_symlinks = false,
    });
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return error.NotARegularFile;
    if (builtin.os.tag != .windows) {
        if ((st.permissions.toMode() & 0o077) != 0) return error.InsecureTokenPermissions;
    }
    if (st.size == 0) return error.EmptyToken;
    if (st.size > 4096) return error.TokenTooLarge;

    const raw = try allocator.alloc(u8, @intCast(st.size));
    defer allocator.free(raw);
    var rbuf: [1024]u8 = undefined;
    var r = file.reader(io, &rbuf);
    try r.interface.readSliceAll(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyToken;
    return try allocator.dupe(u8, trimmed);
}

/// Computes RFC 6455 section 4.1 `Sec-WebSocket-Accept` from base64 `Sec-WebSocket-Key`.
pub fn computeWebSocketAccept(key_b64: []const u8, out_buf: *[28]u8) []const u8 {
    var hasher = Sha1.init(.{});
    hasher.update(key_b64);
    hasher.update(ws_guid);
    var digest: [Sha1.digest_length]u8 = undefined;
    hasher.final(&digest);
    return b64_std.Encoder.encode(out_buf, &digest);
}

/// Validates HTTP 101 status line and RFC 6455 `Sec-WebSocket-Accept` header.
pub fn validateUpgradeHeaders(headers: []const u8, expected_accept: []const u8) !void {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    const status_line = lines.next() orelse return error.WebSocketUpgradeRejected;
    const is_101 = std.mem.startsWith(u8, status_line, "HTTP/1.1 101 ") or
        std.mem.startsWith(u8, status_line, "HTTP/1.0 101 ");
    if (!is_101) return error.WebSocketUpgradeRejected;

    var accept_ok = false;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "sec-websocket-accept")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.mem.eql(u8, val, expected_accept)) accept_ok = true;
        }
    }
    if (!accept_ok) return error.WebSocketAcceptMismatch;
}

/// Formats the WebSocket upgrade request target, preserving existing query parameters.
pub fn buildUpgradePath(buf: []u8, base_path: []const u8, read_only: bool) ![]const u8 {
    if (!read_only) return std.fmt.bufPrint(buf, "{s}", .{base_path});
    const sep: u8 = if (std.mem.indexOfScalar(u8, base_path, '?') != null) '&' else '?';
    return std.fmt.bufPrint(buf, "{s}{c}role=observer", .{ base_path, sep });
}

/// Pure-Zig RFC 6455 masked binary WebSocket client implementing `rpc.Transport`
/// with a persistent wire read buffer preserving coalesced bytes across frames.
pub const WsClient = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    wire_buf: [8192]u8 = undefined,
    wire_start: usize = 0,
    wire_len: usize = 0,
    frame_remaining: usize = 0,
    frame_masked: bool = false,
    frame_mask: [4]u8 = .{ 0, 0, 0, 0 },
    frame_mask_offset: usize = 0,
    in_fragmented_binary: bool = false,

    pub fn connect(io: std.Io, ep: WsEndpoint, bearer_token: ?[]const u8, read_only: bool) !WsClient {
        if (ep.tls) return error.TlsAttachRequiresReverseProxy;
        const addr = std.Io.net.IpAddress.parse(ep.host, ep.port) catch
            try std.Io.net.IpAddress.resolve(io, ep.host, ep.port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);

        var client: WsClient = .{ .io = io, .stream = stream };
        var key_buf: [24]u8 = undefined;
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        const key_b64 = b64_std.Encoder.encode(&key_buf, &nonce);
        var accept_buf: [28]u8 = undefined;
        const expected_accept = computeWebSocketAccept(key_b64, &accept_buf);

        try sendUpgrade(io, stream, ep, bearer_token, read_only, key_b64);
        try client.readUpgradeResponse(expected_accept);
        return client;
    }

    pub fn close(self: *WsClient) void {
        self.stream.close(self.io);
    }

    pub fn transport(self: *WsClient) rpc.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: rpc.Transport.VTable = .{
        .send = sendFrame,
        .receive = recvBytes,
        .poll = pollReady,
    };

    fn pollReady(ctx: *anyopaque) usize {
        const self: *WsClient = @ptrCast(@alignCast(ctx));
        if (self.frame_remaining > 0 and self.wire_len > 0) return @min(self.wire_len, self.frame_remaining);
        if (self.wire_len > 0) return self.wire_len;
        const ready = sock_ready.wait(self.io, self.stream.socket.handle, 0) catch return 0;
        return @intFromBool(ready.any());
    }

    fn sendFrame(ctx: *anyopaque, data: []const u8) rpc.Transport.Error!void {
        const self: *WsClient = @ptrCast(@alignCast(ctx));
        self.writeMaskedFrame(0x82, data) catch return error.LinkDown;
    }

    fn writeMaskedFrame(self: *WsClient, first_byte: u8, data: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var w = self.stream.writer(self.io, &wbuf);
        var mask: [4]u8 = undefined;
        self.io.random(&mask);

        var hdr: [14]u8 = undefined;
        var hlen: usize = 2;
        hdr[0] = first_byte;
        if (data.len < 126) {
            hdr[1] = 0x80 | @as(u8, @intCast(data.len));
        } else if (data.len <= 0xFFFF) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(data.len), .big);
            hlen = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], data.len, .big);
            hlen = 10;
        }
        @memcpy(hdr[hlen .. hlen + 4], &mask);
        try w.interface.writeAll(hdr[0 .. hlen + 4]);

        var chunk: [2048]u8 = undefined;
        var pos: usize = 0;
        while (pos < data.len) {
            const n = @min(chunk.len, data.len - pos);
            for (0..n) |i| {
                chunk[i] = data[pos + i] ^ mask[(pos + i) & 3];
            }
            try w.interface.writeAll(chunk[0..n]);
            pos += n;
        }
        try w.interface.flush();
    }

    fn readSocket(self: *WsClient, into: []u8) rpc.Transport.Error!usize {
        if (into.len == 0) return 0;
        const ready = sock_ready.wait(self.io, self.stream.socket.handle, 0) catch return error.LinkDown;
        if (!ready.any()) return 0;
        var vec = [_][]u8{into};
        const got = (self.stream.readWithControl(self.io, &vec, &.{}) catch return error.LinkDown).data_len;
        if (got == 0) return error.LinkDown;
        return got;
    }

    fn compactWire(self: *WsClient) void {
        if (self.wire_start > 0 and self.wire_len > 0) {
            const dst = self.wire_buf[0..self.wire_len];
            const src = self.wire_buf[self.wire_start..][0..self.wire_len];
            std.mem.copyForwards(u8, dst, src);
        }
        if (self.wire_start > 0 or self.wire_len == 0) self.wire_start = 0;
    }

    fn unmaskChunk(self: *WsClient, buf: []u8) void {
        if (!self.frame_masked) return;
        for (buf, 0..) |*b, i| {
            b.* ^= self.frame_mask[(self.frame_mask_offset +% i) & 3];
        }
        self.frame_mask_offset +%= buf.len;
    }

    fn recvBytes(ctx: *anyopaque, out: []u8) rpc.Transport.Error!usize {
        const self: *WsClient = @ptrCast(@alignCast(ctx));
        while (true) {
            if (self.frame_remaining > 0) return self.deliverPayload(out);
            const hdr = (try self.nextWsHeader()) orelse return 0;
            switch (hdr.opcode) {
                .binary, .continuation => {
                    const want_frag = hdr.opcode == .continuation;
                    if (self.in_fragmented_binary != want_frag) return error.BadMessage;
                    self.in_fragmented_binary = !hdr.fin;
                    self.frame_remaining = hdr.payload_len;
                    self.frame_masked = hdr.masked;
                    self.frame_mask = hdr.mask;
                    self.frame_mask_offset = 0;
                    self.wire_start = hdr.header_len;
                    self.wire_len -= hdr.header_len;
                    if (self.frame_remaining == 0) continue;
                    return self.deliverPayload(out);
                },
                .ping, .pong, .close => if (!(try self.handleControl(hdr))) return 0,
                else => return error.BadMessage,
            }
        }
    }

    fn nextWsHeader(self: *WsClient) rpc.Transport.Error!?ws_frame.Header {
        self.compactWire();
        if (ws_frame.parseHeader(self.wire_buf[0..self.wire_len]) catch return error.BadMessage) |hdr| {
            return hdr;
        }
        if (self.wire_len < self.wire_buf.len) {
            const got = try self.readSocket(self.wire_buf[self.wire_len..]);
            if (got == 0) return null;
            self.wire_len += got;
        }
        return ws_frame.parseHeader(self.wire_buf[0..self.wire_len]) catch return error.BadMessage;
    }

    fn handleControl(self: *WsClient, hdr: ws_frame.Header) rpc.Transport.Error!bool {
        if (hdr.opcode == .close) {
            self.writeMaskedFrame(0x88, &.{}) catch |err| {
                std.log.debug("mcp ws_client: close ack failed: {s}", .{@errorName(err)});
            };
            return error.LinkDown;
        }
        const total = hdr.header_len + hdr.payload_len;
        if (self.wire_len < total) {
            self.wire_len += try self.readSocket(self.wire_buf[self.wire_len..]);
            if (self.wire_len < total) return false;
        }
        if (hdr.opcode == .ping) {
            var payload: [125]u8 = undefined;
            @memcpy(payload[0..hdr.payload_len], self.wire_buf[hdr.header_len..total]);
            if (hdr.masked) ws_frame.unmask(payload[0..hdr.payload_len], hdr.mask);
            self.writeMaskedFrame(0x8A, payload[0..hdr.payload_len]) catch return error.LinkDown;
        }
        self.wire_start = total;
        self.wire_len -= total;
        return true;
    }

    fn deliverPayload(self: *WsClient, out: []u8) rpc.Transport.Error!usize {
        if (out.len == 0 or self.frame_remaining == 0) return 0;
        if (self.wire_len > 0) {
            const n = @min(@min(self.wire_len, self.frame_remaining), out.len);
            @memcpy(out[0..n], self.wire_buf[self.wire_start..][0..n]);
            self.unmaskChunk(out[0..n]);
            self.wire_start += n;
            self.wire_len -= n;
            if (self.wire_len == 0) self.wire_start = 0;
            self.frame_remaining -= n;
            return n;
        }
        const to_read = @min(self.frame_remaining, out.len);
        const got = try self.readSocket(out[0..to_read]);
        if (got == 0) return 0;
        self.unmaskChunk(out[0..got]);
        self.frame_remaining -= got;
        return got;
    }

    fn readUpgradeResponse(self: *WsClient, expected_accept: []const u8) !void {
        var total: usize = 0;
        var sbuf: [4096]u8 = undefined;
        var r = self.stream.reader(self.io, &sbuf);
        while (total < 4096) {
            const chunk = try r.interface.peekGreedy(1);
            const take = @min(chunk.len, self.wire_buf.len - total);
            @memcpy(self.wire_buf[total .. total + take], chunk[0..take]);
            r.interface.toss(take);
            total += take;
            if (std.mem.indexOf(u8, self.wire_buf[0..total], "\r\n\r\n")) |sep| {
                try validateUpgradeHeaders(self.wire_buf[0..sep], expected_accept);
                self.wire_start = sep + 4;
                self.wire_len = total - self.wire_start;
                if (self.wire_len == 0) self.wire_start = 0;
                return;
            }
        }
        return error.WebSocketUpgradeRejected;
    }
};

fn sendUpgrade(
    io: std.Io,
    stream: std.Io.net.Stream,
    ep: WsEndpoint,
    bearer_token: ?[]const u8,
    read_only: bool,
    key_b64: []const u8,
) !void {
    var path_buf: [1024]u8 = undefined;
    const req_path = try buildUpgradePath(&path_buf, ep.path, read_only);
    var wbuf: [2048]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.print(
        "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n",
        .{ req_path, ep.host, ep.port, key_b64 },
    );
    if (bearer_token) |tok| {
        try w.interface.print("Authorization: Bearer {s}\r\n", .{tok});
    }
    try w.interface.writeAll("\r\n");
    try w.interface.flush();
}

test "parseAttachTarget parses unix, tcp, ws, wss and rejects invalid specs" {
    const u = try parseAttachTarget("unix:/tmp/ra8.sock");
    try std.testing.expectEqualStrings("/tmp/ra8.sock", u.unix);
    const t = try parseAttachTarget("tcp:127.0.0.1:7000");
    try std.testing.expectEqual(@as(u16, 7000), t.tcp.getPort());
    const w = try parseAttachTarget("ws://127.0.0.1:8080/rpc");
    try std.testing.expect(!w.ws.tls);
    try std.testing.expectEqual(@as(u16, 8080), w.ws.port);
    try std.testing.expectEqualStrings("/rpc", w.ws.path);
    const s = try parseAttachTarget("wss://emu.example.com/ws");
    try std.testing.expect(s.ws.tls);
    try std.testing.expectEqual(@as(u16, 443), s.ws.port);
    try std.testing.expectError(error.InvalidAttachTarget, parseAttachTarget("http://bad"));

    var pbuf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/rpc?role=observer", try buildUpgradePath(&pbuf, "/rpc", true));
    try std.testing.expectEqualStrings("/rpc?foo=1&role=observer", try buildUpgradePath(&pbuf, "/rpc?foo=1", true));
}

test "RFC 6455 accept vector and upgrade status-line validation reject false 101" {
    var acc_buf: [28]u8 = undefined;
    const acc = computeWebSocketAccept("dGhlIHNhbXBsZSBub25jZQ==", &acc_buf);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", acc);

    try validateUpgradeHeaders(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        acc,
    );
    try std.testing.expectError(
        error.WebSocketUpgradeRejected,
        validateUpgradeHeaders("HTTP/1.1 401 Unauthorized\r\nContent-Length: 101\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", acc),
    );
    try std.testing.expectError(
        error.WebSocketAcceptMismatch,
        validateUpgradeHeaders("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: wrong", acc),
    );
}

test "WsClient preserves coalesced frames after 101 upgrade and handles Ping/Pong" {
    const io = std.testing.io;
    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    const MockServer = struct {
        fn run(s: *std.Io.net.Server, sio: std.Io) void {
            const conn = s.accept(sio) catch return;
            defer conn.close(sio);
            var rbuf: [2048]u8 = undefined;
            var r = conn.reader(sio, &rbuf);
            var req: [2048]u8 = undefined;
            var n: usize = 0;
            while (n < req.len) {
                const c = r.interface.peekGreedy(1) catch return;
                const k = @min(c.len, req.len - n);
                @memcpy(req[n .. n + k], c[0..k]);
                r.interface.toss(k);
                n += k;
                if (std.mem.indexOf(u8, req[0..n], "\r\n\r\n") != null) break;
            }
            const key_hdr = "Sec-WebSocket-Key: ";
            const pos = std.mem.indexOf(u8, req[0..n], key_hdr) orelse return;
            const key_end = std.mem.indexOfPos(u8, req[0..n], pos + key_hdr.len, "\r\n") orelse return;
            var acc_buf: [28]u8 = undefined;
            const acc = computeWebSocketAccept(req[pos + key_hdr.len .. key_end], &acc_buf);

            // Coalesce HTTP 101 + Ping("hi") + Binary("AAA") + Binary("BBB") in one TCP write!
            var wbuf: [1024]u8 = undefined;
            var w = conn.writer(sio, &wbuf);
            w.interface.print(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
                .{acc},
            ) catch return;
            w.interface.writeAll(&[_]u8{ 0x89, 0x02, 'h', 'i', 0x82, 0x03, 'A', 'A', 'A', 0x82, 0x03, 'B', 'B', 'B' }) catch return;
            w.interface.flush() catch return;
        }
    };

    const th = try std.Thread.spawn(.{}, MockServer.run, .{ &srv, io });
    defer th.join();

    var client = try WsClient.connect(io, .{ .tls = false, .host = "127.0.0.1", .port = port, .path = "/rpc" }, null, false);
    defer client.close();

    var tr = client.transport();
    var out1: [16]u8 = undefined;
    const n1 = try tr.receive(&out1);
    try std.testing.expectEqualStrings("AAA", out1[0..n1]);
    var out2: [16]u8 = undefined;
    const n2 = try tr.receive(&out2);
    try std.testing.expectEqualStrings("BBB", out2[0..n2]);
}

fn acceptAndUpgrade(srv: *std.Io.net.Server, io: std.Io) ?std.Io.net.Stream {
    const conn = srv.accept(io) catch return null;
    var rbuf: [2048]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    var req: [2048]u8 = undefined;
    var n: usize = 0;
    while (n < req.len) {
        const c = r.interface.peekGreedy(1) catch {
            conn.close(io);
            return null;
        };
        const k = @min(c.len, req.len - n);
        @memcpy(req[n .. n + k], c[0..k]);
        r.interface.toss(k);
        n += k;
        if (std.mem.indexOf(u8, req[0..n], "\r\n\r\n") != null) break;
    }
    const key_hdr = "Sec-WebSocket-Key: ";
    const pos = std.mem.indexOf(u8, req[0..n], key_hdr) orelse {
        conn.close(io);
        return null;
    };
    const key_end = std.mem.indexOfPos(u8, req[0..n], pos + key_hdr.len, "\r\n") orelse {
        conn.close(io);
        return null;
    };
    var acc_buf: [28]u8 = undefined;
    const acc = computeWebSocketAccept(req[pos + key_hdr.len .. key_end], &acc_buf);
    var wbuf: [512]u8 = undefined;
    var w = conn.writer(io, &wbuf);
    w.interface.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{acc},
    ) catch {
        conn.close(io);
        return null;
    };
    w.interface.flush() catch {
        conn.close(io);
        return null;
    };
    return conn;
}

fn recvExact(tr: *rpc.Transport, io: std.Io, dest: []u8) !void {
    var got: usize = 0;
    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + 5_000;
    while (got < dest.len) {
        if (std.Io.Timestamp.now(io, .awake).toMilliseconds() >= deadline) return error.Timeout;
        const n = try tr.receive(dest[got..]);
        if (n == 0) {
            try io.sleep(.fromMilliseconds(1), .awake);
            continue;
        }
        got += n;
    }
}

test "WsClient streams 256 KiB frames beyond 64 KiB and polls OS socket in pollReady" {
    const io = std.testing.io;
    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    const frame_len: usize = 256 * 1024;
    const expected = try std.testing.allocator.alloc(u8, frame_len);
    defer std.testing.allocator.free(expected);
    for (expected, 0..) |*b, i| {
        b.* = @intCast((i * 31 + 5) & 0xFF);
    }

    var send_gate = std.atomic.Value(bool).init(false);
    const Server = struct {
        fn run(s: *std.Io.net.Server, sio: std.Io, payload: []const u8, gate: *std.atomic.Value(bool)) void {
            const conn = acceptAndUpgrade(s, sio) orelse return;
            defer conn.close(sio);
            while (!gate.load(.acquire)) {
                sio.sleep(.fromMilliseconds(1), .awake) catch return;
            }
            var hdr: [10]u8 = undefined;
            const encoded = ws_frame.encodeServerHeader(&hdr, .binary, payload.len);
            sock_ready.sendAll(sio, conn.socket.handle, encoded, 5000) catch return;
            sock_ready.sendAll(sio, conn.socket.handle, payload, 5000) catch return;
            sock_ready.sendAll(sio, conn.socket.handle, &[_]u8{ 0x82, 0x03, 'E', 'N', 'D' }, 5000) catch return;
            var drain: [1]u8 = undefined;
            _ = sock_ready.wait(sio, conn.socket.handle, 2000) catch {};
            _ = sock_ready.takeByte(sio, conn.socket.handle, &drain, false);
        }
    };

    const th = try std.Thread.spawn(.{}, Server.run, .{ &srv, io, expected, &send_gate });
    defer th.join();

    var client = try WsClient.connect(io, .{ .tls = false, .host = "127.0.0.1", .port = port, .path = "/rpc" }, null, false);
    defer client.close();

    var tr = client.transport();
    try std.testing.expectEqual(@as(usize, 0), tr.poll());
    send_gate.store(true, .release);

    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + 5_000;
    while (tr.poll() == 0) {
        try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() < deadline);
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    const got = try std.testing.allocator.alloc(u8, frame_len);
    defer std.testing.allocator.free(got);
    var filled: usize = 0;
    while (filled < got.len) {
        const chunk_end = @min(filled + 16384, got.len);
        try recvExact(&tr, io, got[filled..chunk_end]);
        filled = chunk_end;
    }
    try std.testing.expectEqualSlices(u8, expected, got);

    var tail: [3]u8 = undefined;
    try recvExact(&tr, io, &tail);
    try std.testing.expectEqualStrings("END", &tail);
}

test "WsClient supports fragmented binary with interleaved Ping and zero-len frames" {
    const io = std.testing.io;
    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    const Server = struct {
        fn run(s: *std.Io.net.Server, sio: std.Io) void {
            const conn = acceptAndUpgrade(s, sio) orelse return;
            defer conn.close(sio);
            const frames = [_]u8{
                0x02, 0x03, 'h',  'e',  'l',
                0x89, 0x01, 'p',  0x80, 0x02,
                'l',  'o',  0x82, 0x00, 0x82,
                0x02, 'o',  'k',
            };
            sock_ready.sendAll(sio, conn.socket.handle, &frames, 2000) catch return;
            var pong: [16]u8 = undefined;
            if ((sock_ready.wait(sio, conn.socket.handle, 2000) catch return).any()) {
                var vec = [_][]u8{&pong};
                _ = conn.readWithControl(sio, &vec, &.{}) catch {};
            }
            _ = sock_ready.wait(sio, conn.socket.handle, 500) catch {};
        }
    };

    const th = try std.Thread.spawn(.{}, Server.run, .{ &srv, io });
    defer th.join();

    var client = try WsClient.connect(io, .{ .tls = false, .host = "127.0.0.1", .port = port, .path = "/rpc" }, null, false);
    defer client.close();
    var tr = client.transport();
    var out: [7]u8 = undefined;
    try recvExact(&tr, io, &out);
    try std.testing.expectEqualStrings("hellook", &out);
}

test "WsClient rejects invalid FIN, reserved bits, non-binary opcodes, and bad control frames" {
    const io = std.testing.io;
    const cases = [_][]const u8{
        &[_]u8{ 0x81, 0x02, 'h', 'i' },
        &[_]u8{ 0x83, 0x00 },
        &[_]u8{ 0xC2, 0x00 },
        &[_]u8{ 0x80, 0x01, 'x' },
        &[_]u8{ 0x09, 0x00 },
        &[_]u8{ 0x89, 126, 0x00, 126 },
        &[_]u8{ 0x02, 0x00, 0x82, 0x01, 'b' },
    };

    for (cases) |bad_wire| {
        const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();

        const Server = struct {
            fn run(s: *std.Io.net.Server, sio: std.Io, raw: []const u8) void {
                const conn = acceptAndUpgrade(s, sio) orelse return;
                defer conn.close(sio);
                sock_ready.sendAll(sio, conn.socket.handle, raw, 2000) catch return;
                _ = sock_ready.wait(sio, conn.socket.handle, 500) catch {};
            }
        };

        const th = try std.Thread.spawn(.{}, Server.run, .{ &srv, io, bad_wire });
        defer th.join();

        var client = try WsClient.connect(io, .{ .tls = false, .host = "127.0.0.1", .port = port, .path = "/rpc" }, null, false);
        defer client.close();
        var tr = client.transport();
        var buf: [16]u8 = undefined;
        const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + 3_000;
        var saw_bad = false;
        while (std.Io.Timestamp.now(io, .awake).toMilliseconds() < deadline) {
            const res = tr.receive(&buf);
            if (res) |n| {
                if (n == 0) {
                    try io.sleep(.fromMilliseconds(1), .awake);
                    continue;
                }
            } else |err| {
                try std.testing.expectEqual(error.BadMessage, err);
                saw_bad = true;
                break;
            }
        }
        try std.testing.expect(saw_bad);
    }
}
