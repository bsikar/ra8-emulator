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

/// Parse a CLI `--pcap` target string into a file/pipe path or `tcp://HOST:PORT`.
pub fn parseTarget(spec: []const u8) error{InvalidPcapTarget}!Target {
    if (spec.len == 0 or hasControlByte(spec)) return error.InvalidPcapTarget;
    if (!std.mem.startsWith(u8, spec, "tcp://")) {
        return .{ .file = spec };
    }
    const rest = spec[6..];
    const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return error.InvalidPcapTarget;
    if (colon == 0 or colon + 1 >= rest.len) return error.InvalidPcapTarget;
    const port_text = rest[colon + 1 ..];
    if (!isDecimalDigits(port_text)) return error.InvalidPcapTarget;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidPcapTarget;
    if (port == 0) return error.InvalidPcapTarget;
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
                var fw = file.writerStreaming(self.io, &self.buf);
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

test "wireshark parseTarget distinguishes file/pipe paths from tcp:// endpoints" {
    const f = try parseTarget("/tmp/ra8.pcapng");
    try std.testing.expectEqualStrings("/tmp/ra8.pcapng", f.file);

    const t = try parseTarget("tcp://127.0.0.1:19000");
    try std.testing.expectEqualStrings("127.0.0.1", t.tcp.host);
    try std.testing.expectEqual(@as(u16, 19000), t.tcp.port);

    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:0"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:+19000"));
    try std.testing.expectError(error.InvalidPcapTarget, parseTarget("tcp://127.0.0.1:19_000"));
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

    try std.testing.expect(bytes.len >= 64);
    try std.testing.expectEqual(pcapng.shb_type, std.mem.readInt(u32, bytes[0..4], .little));
    try std.testing.expectEqual(pcapng.byte_order_magic, std.mem.readInt(u32, bytes[8..12], .little));
    var epb_count: usize = 0;
    var off: usize = 0;
    while (off + 8 <= bytes.len) {
        const btype = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const blen = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        try std.testing.expect(blen >= 12 and off + blen <= bytes.len);
        if (btype == 0x0000_0006) epb_count += 1;
        off += blen;
    }
    try std.testing.expectEqual(@as(usize, 2), epb_count);
}
