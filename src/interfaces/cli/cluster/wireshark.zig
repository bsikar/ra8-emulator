//! Host PCAP-NG file, FIFO/named-pipe, and live TCP streaming sink for Wireshark
//! (RA8EMU-1453).
//!
//! Target URI formats:
//! - `path/to/capture.pcapng` or `/tmp/ra8.fifo`: writes PCAP-NG blocks to a
//!   file or pre-created named pipe (`mkfifo /tmp/ra8.fifo && wireshark -k -i /tmp/ra8.fifo`).
//! - `tcp://HOST:PORT`: connects to a TCP collector (or use `listenTcp` to serve
//!   incoming Wireshark/netcat connections with automatic SHB+IDB replay).
const std = @import("std");

const pcapng = @import("ra8_session").lab.pcapng;

pub const Target = union(enum) {
    file: []const u8,
    tcp: struct {
        host: []const u8,
        port: u16,
    },
};

/// Parse a CLI `--pcap` target string into a file/pipe path or `tcp://HOST:PORT`.
pub fn parseTarget(spec: []const u8) error{InvalidPcapTarget}!Target {
    if (spec.len == 0) return error.InvalidPcapTarget;
    if (!std.mem.startsWith(u8, spec, "tcp://")) {
        return .{ .file = spec };
    }
    const rest = spec[6..];
    const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return error.InvalidPcapTarget;
    if (colon == 0 or colon + 1 >= rest.len) return error.InvalidPcapTarget;
    const port = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return error.InvalidPcapTarget;
    return .{ .tcp = .{ .host = rest[0..colon], .port = port } };
}

pub const Sink = struct {
    io: std.Io,
    stream: pcapng.Stream = .{},
    backend: Backend = .none,
    buf: [4096]u8 = undefined,

    const Backend = union(enum) {
        none,
        file: std.Io.File,
        tcp_stream: std.Io.net.Stream,
    };

    /// Open a PCAP-NG file, FIFO pipe, or outbound TCP stream target.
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
        };
    }

    /// Wrap an already accepted TCP stream (e.g. from a live Wireshark listener).
    pub fn fromTcpStream(io: std.Io, conn: std.Io.net.Stream) Sink {
        return .{ .io = io, .backend = .{ .tcp_stream = conn } };
    }

    pub fn close(self: *Sink) void {
        switch (self.backend) {
            .none => {},
            .file => |file| file.close(self.io),
            .tcp_stream => |conn| conn.close(self.io),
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
                var fw = file.writer(self.io, &self.buf);
                try self.stream.writePacket(&fw.interface, iface_id, timestamp_ns, packet);
                try fw.interface.flush();
            },
            .tcp_stream => |conn| {
                var sw = conn.writer(self.io, &self.buf);
                try self.stream.writePacket(&sw.interface, iface_id, timestamp_ns, packet);
                try sw.interface.flush();
            },
        }
    }
};

// --- tests ---

test "wireshark parseTarget distinguishes file/pipe paths from tcp:// endpoints" {
    const f = try parseTarget("/tmp/ra8.pcapng");
    try std.testing.expectEqualStrings("/tmp/ra8.pcapng", f.file);

    const t = try parseTarget("tcp://127.0.0.1:19000");
    try std.testing.expectEqualStrings("127.0.0.1", t.tcp.host);
    try std.testing.expectEqual(@as(u16, 19000), t.tcp.port);

    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1"));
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
    var total: usize = 0;
    while (total < recv_buf.len) {
        var vec = [_][]u8{recv_buf[total..]};
        const msg = peer.readWithControl(io, &vec, &.{}) catch break;
        if (msg.data_len == 0) break;
        total += msg.data_len;
    }
    try std.testing.expect(total >= 64);
    try std.testing.expectEqual(pcapng.shb_type, std.mem.readInt(u32, recv_buf[0..4], .little));
    try std.testing.expectEqual(pcapng.byte_order_magic, std.mem.readInt(u32, recv_buf[8..12], .little));
}
