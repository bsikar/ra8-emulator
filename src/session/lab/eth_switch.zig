//! Virtual L2 learning Ethernet switch (RA8EMU-1457, ADR 0004 D20).
//!
//! Connects 2..16 virtual boards on a shared Layer-2 fabric with dynamic MAC
//! learning, broadcast/multicast/unknown-unicast flooding, link-impairment
//! scheduling, and optional PCAP-NG capture tapping (`LINKTYPE_ETHERNET`).
const std = @import("std");

const impairment = @import("impairment.zig");

pub const max_ports: usize = 16;
pub const max_mac_entries: usize = 64;
pub const min_frame_bytes: usize = 14;
pub const max_frame_bytes: usize = 1522;
pub const default_mac_age_ns: u64 = 300 * std.time.ns_per_s;

pub const RxCallback = struct {
    context: *anyopaque,
    onFrameFn: *const fn (*anyopaque, u16, u64, []const u8) anyerror!void,
};

pub const TapCallback = struct {
    context: *anyopaque,
    onPacketFn: *const fn (*anyopaque, u64, []const u8) anyerror!void,
};

pub const MacEntry = struct {
    mac: [6]u8,
    port_id: u16,
    last_seen_ns: u64,
    valid: bool = false,
};

pub const PortStats = struct {
    tx_frames: u64 = 0,
    rx_frames: u64 = 0,
    flooded_frames: u64 = 0,
    dropped_frames: u64 = 0,
};

pub const Port = struct {
    id: u16,
    link_up: bool = true,
    rx: ?RxCallback = null,
    stats: PortStats = .{},
};

pub const EthSwitch = struct {
    ports: [max_ports]Port = undefined,
    port_count: usize = 0,
    mac_table: [max_mac_entries]MacEntry = @splat(.{ .mac = @splat(0), .port_id = 0, .last_seen_ns = 0 }),
    mac_age_ns: u64 = default_mac_age_ns,
    queue: impairment.Queue,
    tap: ?TapCallback = null,

    pub fn init(profile: impairment.Profile) EthSwitch {
        return .{ .queue = impairment.Queue.init(profile) };
    }

    pub fn deinit(self: *EthSwitch, allocator: std.mem.Allocator) void {
        self.queue.deinit(allocator);
    }

    pub fn addPort(self: *EthSwitch, rx: ?RxCallback) error{TooManyPorts}!u16 {
        if (self.port_count >= max_ports) return error.TooManyPorts;
        const id: u16 = @intCast(self.port_count);
        self.ports[self.port_count] = .{ .id = id, .rx = rx };
        self.port_count += 1;
        return id;
    }

    /// Submit an Ethernet frame transmitted by `src_port` at `now_ns`.
    pub fn transmit(
        self: *EthSwitch,
        allocator: std.mem.Allocator,
        src_port: u16,
        now_ns: u64,
        frame: []const u8,
    ) !void {
        if (src_port >= self.port_count) return error.InvalidPort;
        if (!self.ports[src_port].link_up) return;
        if (frame.len < min_frame_bytes or frame.len > max_frame_bytes) return error.InvalidFrameLength;

        self.ports[src_port].stats.tx_frames += 1;
        if (self.tap) |tap| {
            try tap.onPacketFn(tap.context, now_ns, frame);
        }

        const dst_mac: [6]u8 = frame[0..6].*;
        const src_mac: [6]u8 = frame[6..12].*;
        self.learnMac(src_mac, src_port, now_ns);

        if (isBroadcastOrMulticast(dst_mac)) {
            try self.flood(allocator, src_port, now_ns, frame);
            return;
        }
        if (self.lookupMac(dst_mac, now_ns)) |dst_port| {
            if (dst_port == src_port) return;
            try self.enqueueToPort(allocator, src_port, dst_port, now_ns, frame);
            return;
        }
        try self.flood(allocator, src_port, now_ns, frame);
    }

    /// Deliver all scheduled Ethernet frames due at or before `now_ns`.
    pub fn pump(self: *EthSwitch, now_ns: u64) !usize {
        return try self.queue.drainDue(now_ns, self, deliverOne);
    }

    pub fn lookupMac(self: *const EthSwitch, mac: [6]u8, now_ns: u64) ?u16 {
        for (self.mac_table) |entry| {
            if (!entry.valid) continue;
            if (now_ns -| entry.last_seen_ns > self.mac_age_ns) continue;
            if (std.mem.eql(u8, &entry.mac, &mac)) return entry.port_id;
        }
        return null;
    }

    fn learnMac(self: *EthSwitch, mac: [6]u8, port_id: u16, now_ns: u64) void {
        if (isBroadcastOrMulticast(mac)) return;
        var oldest_idx: usize = 0;
        var oldest_ts: u64 = std.math.maxInt(u64);
        for (&self.mac_table, 0..) |*entry, idx| {
            if (entry.valid and std.mem.eql(u8, &entry.mac, &mac)) {
                entry.port_id = port_id;
                entry.last_seen_ns = now_ns;
                return;
            }
            if (!entry.valid) {
                entry.* = .{ .mac = mac, .port_id = port_id, .last_seen_ns = now_ns, .valid = true };
                return;
            }
            if (entry.last_seen_ns < oldest_ts) {
                oldest_ts = entry.last_seen_ns;
                oldest_idx = idx;
            }
        }
        self.mac_table[oldest_idx] = .{ .mac = mac, .port_id = port_id, .last_seen_ns = now_ns, .valid = true };
    }

    fn flood(self: *EthSwitch, allocator: std.mem.Allocator, src_port: u16, now_ns: u64, frame: []const u8) !void {
        self.ports[src_port].stats.flooded_frames += 1;
        var dst: u16 = 0;
        while (dst < self.port_count) : (dst += 1) {
            if (dst == src_port) continue;
            try self.enqueueToPort(allocator, src_port, dst, now_ns, frame);
        }
    }

    fn enqueueToPort(
        self: *EthSwitch,
        allocator: std.mem.Allocator,
        src_port: u16,
        dst_port: u16,
        now_ns: u64,
        frame: []const u8,
    ) !void {
        if (!self.ports[dst_port].link_up) return;
        const outcome = try self.queue.submit(allocator, now_ns, src_port, dst_port, 0, frame);
        if (outcome == .dropped) {
            self.ports[dst_port].stats.dropped_frames += 1;
        }
    }

    fn deliverOne(self: *EthSwitch, pkt: *const impairment.QueuedPacket) !void {
        if (pkt.dst_id >= self.port_count) return;
        const port = &self.ports[pkt.dst_id];
        if (!port.link_up) return;
        port.stats.rx_frames += 1;
        if (port.rx) |cb| {
            try cb.onFrameFn(cb.context, pkt.dst_id, pkt.deliver_at_ns, pkt.payload());
        }
    }
};

pub fn isBroadcastOrMulticast(mac: [6]u8) bool {
    return (mac[0] & 1) != 0;
}

// --- tests ---

const Sink = struct {
    rx_count: usize = 0,
    last_len: usize = 0,

    fn cb(self: *Sink) RxCallback {
        return .{ .context = self, .onFrameFn = onFrame };
    }

    fn onFrame(ctx: *anyopaque, _: u16, _: u64, frame: []const u8) !void {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        self.rx_count += 1;
        self.last_len = frame.len;
    }
};

fn buildEthFrame(dst: [6]u8, src: [6]u8, ethertype: u16, payload: []const u8, out: []u8) []const u8 {
    @memcpy(out[0..6], &dst);
    @memcpy(out[6..12], &src);
    std.mem.writeInt(u16, out[12..14], ethertype, .big);
    @memcpy(out[14 .. 14 + payload.len], payload);
    return out[0 .. 14 + payload.len];
}

test "ethernet switch floods unknown unicast, learns MACs, and unicasts replies" {
    const alloc = std.testing.allocator;
    var sw = EthSwitch.init(.{ .base_latency_ns = 1_000 });
    defer sw.deinit(alloc);

    var s0: Sink = .{};
    var s1: Sink = .{};
    var s2: Sink = .{};
    const p0 = try sw.addPort(s0.cb());
    const p1 = try sw.addPort(s1.cb());
    const p2 = try sw.addPort(s2.cb());

    const mac_a = [_]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 };
    const mac_b = [_]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x02 };
    var buf: [64]u8 = undefined;

    // A -> B before B is learned: floods to p1 and p2
    try sw.transmit(alloc, p0, 100, buildEthFrame(mac_b, mac_a, 0x0800, "hello", &buf));
    _ = try sw.pump(1_100);
    try std.testing.expectEqual(@as(usize, 0), s0.rx_count);
    try std.testing.expectEqual(@as(usize, 1), s1.rx_count);
    try std.testing.expectEqual(@as(usize, 1), s2.rx_count);
    try std.testing.expectEqual(@as(?u16, p0), sw.lookupMac(mac_a, 1_100));

    // B -> A: A is learned on p0, so ONLY p0 receives (p2 does not!)
    try sw.transmit(alloc, p1, 2_000, buildEthFrame(mac_a, mac_b, 0x0800, "reply", &buf));
    _ = try sw.pump(3_000);
    try std.testing.expectEqual(@as(usize, 1), s0.rx_count);
    try std.testing.expectEqual(@as(usize, 1), s1.rx_count);
    try std.testing.expectEqual(@as(usize, 1), s2.rx_count);
    try std.testing.expectEqual(@as(?u16, p1), sw.lookupMac(mac_b, 3_000));
    _ = p2;
}
