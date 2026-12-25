//! Mode 2 `--attach` target parser, secret token-file loader, and WebSocket
//! client adapter implementing `ra8_rpc_wire.Transport`.
const builtin = @import("builtin");
const rpc = @import("ra8_rpc_wire");
const std = @import("std");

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

/// Reads a bearer token from `--token-file`, rejecting world/group-readable files on POSIX.
pub fn readTokenFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    const st = try file.stat(io);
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

/// Pure-Zig RFC 6455 masked binary WebSocket client implementing `rpc.Transport`.
pub const WsClient = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    rx_buf: [65536]u8 = undefined,
    rx_start: usize = 0,
    rx_end: usize = 0,

    pub fn connect(io: std.Io, ep: WsEndpoint, bearer_token: ?[]const u8, read_only: bool) !WsClient {
        if (ep.tls) return error.TlsAttachRequiresReverseProxy;
        const addr = std.Io.net.IpAddress.parse(ep.host, ep.port) catch
            try std.Io.net.IpAddress.resolve(io, ep.host, ep.port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);

        try sendUpgrade(io, stream, ep, bearer_token, read_only);
        try readUpgradeResponse(io, stream);
        return .{ .io = io, .stream = stream };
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
        return if (self.rx_start < self.rx_end) 1 else 0;
    }

    fn sendFrame(ctx: *anyopaque, data: []const u8) rpc.Transport.Error!void {
        const self: *WsClient = @ptrCast(@alignCast(ctx));
        var wbuf: [4096]u8 = undefined;
        var w = self.stream.writer(self.io, &wbuf);
        var mask: [4]u8 = undefined;
        self.io.random(&mask);

        var hdr: [14]u8 = undefined;
        var hlen: usize = 2;
        hdr[0] = 0x82; // FIN | Binary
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
        @memcpy(hdr[hlen..][0..4], &mask);
        hlen += 4;

        w.interface.writeAll(hdr[0..hlen]) catch return error.LinkDown;
        var masked: [1024]u8 = undefined;
        var off: usize = 0;
        while (off < data.len) {
            const n = @min(masked.len, data.len - off);
            for (0..n) |i| {
                masked[i] = data[off + i] ^ mask[(off + i) & 3];
            }
            w.interface.writeAll(masked[0..n]) catch return error.LinkDown;
            off += n;
        }
        w.interface.flush() catch return error.LinkDown;
    }

    fn recvBytes(ctx: *anyopaque, out: []u8) rpc.Transport.Error!usize {
        const self: *WsClient = @ptrCast(@alignCast(ctx));
        if (self.rx_start == self.rx_end) {
            try self.readOneWsFrame();
        }
        const avail = self.rx_end - self.rx_start;
        if (avail == 0) return 0;
        const n = @min(avail, out.len);
        @memcpy(out[0..n], self.rx_buf[self.rx_start..][0..n]);
        self.rx_start += n;
        if (self.rx_start == self.rx_end) {
            self.rx_start = 0;
            self.rx_end = 0;
        }
        return n;
    }

    fn readOneWsFrame(self: *WsClient) rpc.Transport.Error!void {
        var rbuf: [4096]u8 = undefined;
        var r = self.stream.reader(self.io, &rbuf);
        var head: [2]u8 = undefined;
        r.interface.readSliceAll(&head) catch return error.LinkDown;
        const opcode = head[0] & 0x0F;
        if (opcode == 0x8) return error.LinkDown;
        var len: usize = head[1] & 0x7F;
        if (len == 126) {
            var ext: [2]u8 = undefined;
            r.interface.readSliceAll(&ext) catch return error.LinkDown;
            len = std.mem.readInt(u16, &ext, .big);
        } else if (len == 127) {
            var ext: [8]u8 = undefined;
            r.interface.readSliceAll(&ext) catch return error.LinkDown;
            len = @intCast(std.mem.readInt(u64, &ext, .big));
        }
        if (len > self.rx_buf.len) return error.BadMessage;
        r.interface.readSliceAll(self.rx_buf[0..len]) catch return error.LinkDown;
        self.rx_start = 0;
        self.rx_end = len;
    }
};

fn sendUpgrade(io: std.Io, stream: std.Io.net.Stream, ep: WsEndpoint, bearer: ?[]const u8, read_only: bool) !void {
    var key_raw: [16]u8 = undefined;
    io.random(&key_raw);
    var key_b64: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

    var wbuf: [2048]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    const suffix = if (read_only) "?role=observer" else "";
    try w.interface.print(
        "GET {s}{s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n",
        .{ ep.path, suffix, ep.host, ep.port, &key_b64 },
    );
    if (bearer) |tok| {
        try w.interface.print("Authorization: Bearer {s}\r\n", .{tok});
    }
    try w.interface.writeAll("\r\n");
    try w.interface.flush();
}

fn readUpgradeResponse(io: std.Io, stream: std.Io.net.Stream) !void {
    var rbuf: [2048]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var header: [2048]u8 = undefined;
    var len: usize = 0;
    while (len < header.len) {
        header[len] = r.interface.takeByte() catch return error.HandshakeFailed;
        len += 1;
        if (len >= 4 and std.mem.eql(u8, header[len - 4 .. len], "\r\n\r\n")) break;
    }
    if (std.mem.indexOf(u8, header[0..len], "101") == null) return error.HandshakeFailed;
}

test "parseAttachTarget parses unix, tcp, ws, and wss endpoints" {
    const u = try parseAttachTarget("unix:/tmp/ra8.sock");
    try std.testing.expectEqualStrings("/tmp/ra8.sock", u.unix);

    const t = try parseAttachTarget("tcp:127.0.0.1:9001");
    try std.testing.expectEqual(@as(u16, 9001), t.tcp.getPort());

    const w = try parseAttachTarget("ws://127.0.0.1:8080/rpc");
    try std.testing.expect(!w.ws.tls);
    try std.testing.expectEqual(@as(u16, 8080), w.ws.port);
    try std.testing.expectEqualStrings("/rpc", w.ws.path);

    const ws_tls = try parseAttachTarget("wss://mcp.example.com/rpc");
    try std.testing.expect(ws_tls.ws.tls);
    try std.testing.expectEqual(@as(u16, 443), ws_tls.ws.port);
}
