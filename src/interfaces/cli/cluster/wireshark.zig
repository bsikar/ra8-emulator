//! Host PCAP-NG file, FIFO/named-pipe, and live TCP streaming sink for Wireshark
//! (RA8EMU-1453).
//!
//! Target URI formats:
//! - `path/to/capture.pcapng` or `/tmp/ra8.fifo`: writes PCAP-NG blocks to a
//!   file or pre-created named pipe (`mkfifo /tmp/ra8.fifo && wireshark -k -i /tmp/ra8.fifo`).
//! - `tcp://HOST:PORT`: connects to a TCP collector.
//! - `tcp-listen://HOST:PORT` (or `listenTcp`): serves incoming Wireshark/netcat
//!   connections with automatic SHB+IDB header replay on accept.
const std = @import("std");

const pcapng = @import("ra8_session").lab.pcapng;

pub const Endpoint = struct {
    host: []const u8,
    port: u16,
};

pub const Target = union(enum) {
    file: []const u8,
    tcp: Endpoint,
    tcp_listen: Endpoint,
};

fn hasControlByte(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

fn isDecimalDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

fn parseHostPort(rest: []const u8) error{InvalidPcapTarget}!Endpoint {
    const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return error.InvalidPcapTarget;
    if (colon == 0 or colon + 1 >= rest.len) return error.InvalidPcapTarget;
    const port_text = rest[colon + 1 ..];
    if (!isDecimalDigits(port_text)) return error.InvalidPcapTarget;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidPcapTarget;
    if (port == 0) return error.InvalidPcapTarget;
    return .{ .host = rest[0..colon], .port = port };
}

/// Parse a CLI `--pcap` target string into a file/pipe path, `tcp://`, or `tcp-listen://`.
pub fn parseTarget(spec: []const u8) error{InvalidPcapTarget}!Target {
    if (spec.len == 0 or hasControlByte(spec)) return error.InvalidPcapTarget;
    if (std.mem.startsWith(u8, spec, "tcp://")) {
        return .{ .tcp = try parseHostPort(spec[6..]) };
    }
    if (std.mem.startsWith(u8, spec, "tcp-listen://")) {
        return .{ .tcp_listen = try parseHostPort(spec[13..]) };
    }
    return .{ .file = spec };
}

/// Open a listening TCP PCAP-NG server sink on `host:port` (0 picks an ephemeral port).
/// Call `acceptClient()` to accept an incoming Wireshark/netcat peer and immediately
/// replay SHB + all registered IDBs.
pub fn listenTcp(io: std.Io, host: []const u8, port: u16) !Sink {
    const addr = try std.Io.net.IpAddress.parse(host, port);
    const server = try addr.listen(io, .{ .reuse_address = true });
    return .{
        .io = io,
        .backend = .{ .tcp_server = .{ .server = server } },
    };
}

pub const Sink = struct {
    io: std.Io,
    stream: pcapng.Stream = .{},
    backend: Backend = .none,
    buf: [4096]u8 = undefined,

    const TcpServer = struct {
        server: std.Io.net.Server,
        client: ?std.Io.net.Stream = null,
    };

    const Backend = union(enum) {
        none,
        file: std.Io.File,
        tcp_stream: std.Io.net.Stream,
        tcp_server: TcpServer,
    };

    /// Open a PCAP-NG file, FIFO pipe, outbound TCP stream, or inbound TCP server target.
    pub fn open(io: std.Io, spec: []const u8) !Sink {
        const target = try parseTarget(spec);
        return switch (target) {
            .file => |path| .{
                .io = io,
                .backend = .{ .file = try std.Io.Dir.cwd().createFile(io, path, .{}) },
            },
            .tcp => |endpoint| blk: {
                const addr = try std.Io.net.IpAddress.parse(endpoint.host, endpoint.port);
                const conn = try addr.connect(io, .{ .mode = .stream });
                break :blk .{ .io = io, .backend = .{ .tcp_stream = conn } };
            },
            .tcp_listen => |endpoint| try listenTcp(io, endpoint.host, endpoint.port),
        };
    }

    /// Return the bound TCP port when opened via `listenTcp` / `tcp-listen://`.
    pub fn listenPort(self: *const Sink) ?u16 {
        return switch (self.backend) {
            .tcp_server => |srv| srv.server.socket.address.getPort(),
            else => null,
        };
    }

    /// Accept one incoming TCP collector client and replay SHB + all registered IDBs.
    pub fn acceptClient(self: *Sink) !void {
        const srv = switch (self.backend) {
            .tcp_server => |*s| s,
            else => return error.NotTcpServer,
        };
        const conn = try srv.server.accept(self.io);
        if (srv.client) |old| old.close(self.io);
        srv.client = conn;
        var sw = conn.writer(self.io, &self.buf);
        try self.stream.writeHeaders(&sw.interface);
        try sw.interface.flush();
    }

    pub fn close(self: *Sink) void {
        switch (self.backend) {
            .none => {},
            .file => |file| file.close(self.io),
            .tcp_stream => |conn| conn.close(self.io),
            .tcp_server => |*srv| {
                if (srv.client) |conn| conn.close(self.io);
                srv.server.deinit(self.io);
            },
        }
        self.backend = .none;
    }

    pub fn addInterface(self: *Sink, link_type: pcapng.LinkType, name: []const u8) !u32 {
        return try self.stream.addInterface(link_type, name);
    }

    /// Write one PCAP-NG packet block (auto-emitting SHB+IDB headers first) and flush.
    pub fn writePacket(self: *Sink, iface_id: u32, timestamp_ns: u64, packet: []const u8) !void {
        switch (self.backend) {
            .none => return,
            .file => |file| {
                var fw = file.writerStreaming(self.io, &self.buf);
                try self.stream.writePacket(&fw.interface, iface_id, timestamp_ns, packet);
                try fw.interface.flush();
            },
            .tcp_stream => |conn| {
                try self.writeToStream(conn, iface_id, timestamp_ns, packet);
            },
            .tcp_server => |srv| {
                const conn = srv.client orelse return;
                try self.writeToStream(conn, iface_id, timestamp_ns, packet);
            },
        }
    }

    fn writeToStream(self: *Sink, conn: std.Io.net.Stream, iface_id: u32, timestamp_ns: u64, packet: []const u8) !void {
        var sw = conn.writer(self.io, &self.buf);
        try self.stream.writePacket(&sw.interface, iface_id, timestamp_ns, packet);
        try sw.interface.flush();
    }
};

test "wireshark parseTarget distinguishes file/pipe paths from tcp:// and tcp-listen:// endpoints" {
    const f = try parseTarget("/tmp/ra8.pcapng");
    try std.testing.expectEqualStrings("/tmp/ra8.pcapng", f.file);

    const t = try parseTarget("tcp://127.0.0.1:19000");
    try std.testing.expectEqualStrings("127.0.0.1", t.tcp.host);
    try std.testing.expectEqual(@as(u16, 19000), t.tcp.port);

    const l = try parseTarget("tcp-listen://127.0.0.1:19001");
    try std.testing.expectEqualStrings("127.0.0.1", l.tcp_listen.host);
    try std.testing.expectEqual(@as(u16, 19001), l.tcp_listen.port);

    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:0"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:+19000"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:19_000"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp-listen://127.0.0.1:0"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("capture\x00.pcapng"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:19000\n"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget(""));
}

test "wireshark Sink streams valid PCAP-NG blocks over loopback TCP" {
    const io = std.testing.io;
    var server = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var spec_buf: [64]u8 = undefined;
    const spec = try std.fmt.bufPrint(&spec_buf, "tcp://127.0.0.1:{d}", .{port});
    var sink = try Sink.open(io, spec);
    defer sink.close();

    var peer = try server.accept(io);
    defer peer.close(io);

    const eth_id = try sink.addInterface(.ethernet, "eth0");
    try sink.writePacket(eth_id, 123_456, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x08, 0x00, 0x42 });
    sink.close();

    var recv_buf: [512]u8 = undefined;
    const total = readAll(io, &peer, &recv_buf);
    try std.testing.expect(total >= 64);
    try std.testing.expectEqual(pcapng.shb_type, std.mem.readInt(u32, recv_buf[0..4], .little));
    try std.testing.expectEqual(pcapng.byte_order_magic, std.mem.readInt(u32, recv_buf[8..12], .little));
}

test "wireshark listenTcp replays SHB and all registered IDBs on each accepted client" {
    const io = std.testing.io;
    var sink = try listenTcp(io, "127.0.0.1", 0);
    defer sink.close();

    const eth_id = try sink.addInterface(.ethernet, "eth0");
    _ = try sink.addInterface(.can_socketcan, "can0");
    const addr = std.Io.net.IpAddress{ .ip4 = .loopback(sink.listenPort().?) };

    // Client 1 connects, receives SHB + 2 IDBs + packet 1
    var c1 = try addr.connect(io, .{ .mode = .stream });
    defer c1.close(io);
    try sink.acceptClient();
    try sink.writePacket(eth_id, 1000, &.{ 0xde, 0xad, 0xbe, 0xef });

    // Client 2 connects, replaces client 1 (closing c1), and also receives fresh SHB + 2 IDBs + packet 2
    var c2 = try addr.connect(io, .{ .mode = .stream });
    defer c2.close(io);
    try sink.acceptClient();
    try sink.writePacket(eth_id, 2000, &.{ 0xca, 0xfe, 0xba, 0xbe });
    sink.close();

    var buf1: [512]u8 = undefined;
    const len1 = readAll(io, &c1, &buf1);
    try expectShbIdbsEpb(buf1[0..len1], 2, 1);

    var buf2: [512]u8 = undefined;
    const len2 = readAll(io, &c2, &buf2);
    try expectShbIdbsEpb(buf2[0..len2], 2, 1);
}

test "wireshark Sink appends multiple PCAP-NG packets to a file without overwriting SHB" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const capture = try std.fs.path.join(std.testing.allocator, &.{ path, "multi.pcapng" });
    defer std.testing.allocator.free(capture);

    var sink = try Sink.open(io, capture);
    const eth_id = try sink.addInterface(.ethernet, "eth0");
    try sink.writePacket(eth_id, 1000, &.{ 0xaa, 0xbb, 0xcc, 0xdd });
    try sink.writePacket(eth_id, 2000, &.{ 0x11, 0x22, 0x33, 0x44 });
    sink.close();

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, capture, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(bytes);

    try expectShbIdbsEpb(bytes, 1, 2);
}

fn readAll(io: std.Io, peer: *std.Io.net.Stream, recv_buf: []u8) usize {
    var total: usize = 0;
    while (total < recv_buf.len) {
        var vec = [_][]u8{recv_buf[total..]};
        const msg = peer.readWithControl(io, &vec, &.{}) catch break;
        if (msg.data_len == 0) break;
        total += msg.data_len;
    }
    return total;
}

fn expectShbIdbsEpb(bytes: []const u8, want_idbs: usize, want_epbs: usize) !void {
    try std.testing.expect(bytes.len >= 64);
    try std.testing.expectEqual(pcapng.shb_type, std.mem.readInt(u32, bytes[0..4], .little));
    try std.testing.expectEqual(pcapng.byte_order_magic, std.mem.readInt(u32, bytes[8..12], .little));
    var idb_count: usize = 0;
    var epb_count: usize = 0;
    var off: usize = 0;
    while (off + 8 <= bytes.len) {
        const btype = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const blen = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        try std.testing.expect(blen >= 12 and off + blen <= bytes.len);
        if (btype == 0x0000_0001) idb_count += 1;
        if (btype == 0x0000_0006) epb_count += 1;
        off += blen;
    }
    try std.testing.expectEqual(want_idbs, idb_count);
    try std.testing.expectEqual(want_epbs, epb_count);
}
