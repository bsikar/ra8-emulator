//! Virtual BLE 5.x Air Medium (RA8EMU-1457, ADR 0004 D20).
//!
//! Routes BLE advertising (`ADV_IND`, `SCAN_REQ`/`SCAN_RSP`, `CONNECT_IND`) and
//! connected data/SMP/ATT PDUs between 2+ virtual boards with simulated RSSI,
//! access-address filtering, link impairment, and PCAP-NG LE Link Layer tapping
//! (`LINKTYPE_BLUETOOTH_LE_LL_WITH_PHDR` = 256).
const std = @import("std");

const impairment = @import("impairment.zig");
const pcapng = @import("pcapng.zig");

pub const max_radios: usize = 16;
pub const adv_access_addr: u32 = 0x8E89_BED6;

pub const Role = enum(u8) {
    idle = 0,
    advertising = 1,
    scanning = 2,
    connected = 3,
};

pub const PduType = enum(u8) {
    adv_ind = 0,
    adv_nonconn_ind = 2,
    scan_req = 3,
    scan_rsp = 4,
    connect_ind = 5,
    ll_data = 16,
    smp_pairing_req = 17,
    smp_pairing_rsp = 18,
    smp_pairing_confirm = 19,
    smp_pairing_random = 20,
    att_pdu = 21,

    pub fn isAdvertising(self: PduType) bool {
        return @backingInt(self) <= 5;
    }
};

pub const Frame = struct {
    src_addr: [6]u8 = @splat(0),
    dst_addr: [6]u8 = @splat(0),
    channel: u8 = 37,
    access_addr: u32 = adv_access_addr,
    pdu_type: PduType = .adv_ind,
    rssi_dbm: i8 = -50,
    len: u8 = 0,
    payload_buf: [240]u8 = @splat(0),
    timestamp_ns: u64 = 0,

    pub fn payload(self: *const Frame) []const u8 {
        return self.payload_buf[0..@min(self.len, 240)];
    }

    pub fn make(
        src: [6]u8,
        dst: [6]u8,
        channel: u8,
        access_addr: u32,
        pdu_type: PduType,
        data: []const u8,
    ) Frame {
        var f: Frame = .{
            .src_addr = src,
            .dst_addr = dst,
            .channel = channel,
            .access_addr = access_addr,
            .pdu_type = pdu_type,
            .len = @intCast(@min(data.len, 240)),
        };
        @memcpy(f.payload_buf[0..f.len], data[0..f.len]);
        return f;
    }
};

pub const RxCallback = struct {
    context: *anyopaque,
    onFrameFn: *const fn (*anyopaque, u16, *const Frame) anyerror!void,
};

pub const TapCallback = struct {
    context: *anyopaque,
    onBlePacketFn: *const fn (*anyopaque, u64, []const u8) anyerror!void,
};

pub const Radio = struct {
    id: u16,
    bd_addr: [6]u8,
    role: Role = .idle,
    tx_power_dbm: i8 = 0,
    path_loss_db: i8 = 55,
    conn_access_addr: u32 = 0,
    peer_id: ?u16 = null,
    rx: ?RxCallback = null,
    tx_count: u64 = 0,
    rx_count: u64 = 0,
};

const wire_hdr_len: usize = 20;

pub const BleAirMedium = struct {
    radios: [max_radios]Radio = undefined,
    radio_count: usize = 0,
    tap: ?TapCallback = null,
    queue: impairment.Queue,

    pub fn init(profile: impairment.Profile) BleAirMedium {
        return .{ .queue = impairment.Queue.init(profile) };
    }

    pub fn deinit(self: *BleAirMedium, allocator: std.mem.Allocator) void {
        self.queue.deinit(allocator);
    }

    pub fn addRadio(self: *BleAirMedium, bd_addr: [6]u8, role: Role, rx: ?RxCallback) error{TooManyRadios}!u16 {
        if (self.radio_count >= max_radios) return error.TooManyRadios;
        const id: u16 = @intCast(self.radio_count);
        self.radios[self.radio_count] = .{ .id = id, .bd_addr = bd_addr, .role = role, .rx = rx };
        self.radio_count += 1;
        return id;
    }

    pub fn setRole(self: *BleAirMedium, radio_id: u16, role: Role) !void {
        if (radio_id >= self.radio_count) return error.InvalidRadio;
        self.radios[radio_id].role = role;
    }

    pub fn connect(self: *BleAirMedium, a: u16, b: u16, access_addr: u32) !void {
        if (a >= self.radio_count or b >= self.radio_count) return error.InvalidRadio;
        self.radios[a].role = .connected;
        self.radios[a].peer_id = b;
        self.radios[a].conn_access_addr = access_addr;
        self.radios[b].role = .connected;
        self.radios[b].peer_id = a;
        self.radios[b].conn_access_addr = access_addr;
    }

    /// Transmit a BLE frame over the virtual air medium at `now_ns`.
    pub fn transmit(self: *BleAirMedium, allocator: std.mem.Allocator, src_id: u16, now_ns: u64, frame: Frame) !void {
        if (src_id >= self.radio_count) return error.InvalidRadio;
        self.radios[src_id].tx_count += 1;

        var raw_buf: [wire_hdr_len + 240]u8 = undefined;
        const raw = serializeFrame(&frame, &raw_buf);

        if (self.tap) |tap| {
            var ll_buf: [320]u8 = undefined;
            const ll_pkt = try pcapng.encodeBleLeLl(frame.channel, frame.rssi_dbm, frame.access_addr, raw, &ll_buf);
            try tap.onBlePacketFn(tap.context, now_ns, ll_pkt);
        }

        var dst_idx: u16 = 0;
        while (dst_idx < self.radio_count) : (dst_idx += 1) {
            if (dst_idx == src_id) continue;
            if (!self.canReceive(dst_idx, &frame)) continue;
            _ = try self.queue.submit(allocator, now_ns, src_id, dst_idx, frame.access_addr, raw);
        }
    }

    pub fn pump(self: *BleAirMedium, now_ns: u64) !usize {
        return try self.queue.drainDue(now_ns, self, deliverOne);
    }

    fn canReceive(self: *const BleAirMedium, dst_id: u16, frame: *const Frame) bool {
        const radio = &self.radios[dst_id];
        if (frame.pdu_type == .connect_ind) {
            return std.mem.eql(u8, &radio.bd_addr, &frame.dst_addr);
        }
        if (frame.pdu_type.isAdvertising()) {
            return radio.role == .scanning or radio.role == .advertising;
        }
        return radio.role == .connected and radio.conn_access_addr == frame.access_addr;
    }

    fn deliverOne(self: *BleAirMedium, pkt: *const impairment.QueuedPacket) !void {
        if (pkt.dst_id >= self.radio_count or pkt.len < wire_hdr_len) return;
        var frame = deserializeFrame(pkt.payload(), pkt.deliver_at_ns);
        const src_r = &self.radios[pkt.src_id];
        const dst_r = &self.radios[pkt.dst_id];
        const rssi = @as(i16, src_r.tx_power_dbm) - @as(i16, dst_r.path_loss_db);
        frame.rssi_dbm = @intCast(std.math.clamp(rssi, -120, 0));

        if (frame.pdu_type == .connect_ind and std.mem.eql(u8, &dst_r.bd_addr, &frame.dst_addr)) {
            self.radios[pkt.src_id].role = .connected;
            self.radios[pkt.src_id].peer_id = pkt.dst_id;
            self.radios[pkt.src_id].conn_access_addr = frame.access_addr;
            self.radios[pkt.dst_id].role = .connected;
            self.radios[pkt.dst_id].peer_id = pkt.src_id;
            self.radios[pkt.dst_id].conn_access_addr = frame.access_addr;
        }

        dst_r.rx_count += 1;
        if (dst_r.rx) |cb| {
            try cb.onFrameFn(cb.context, pkt.dst_id, &frame);
        }
    }
};

fn serializeFrame(frame: *const Frame, out: *[wire_hdr_len + 240]u8) []const u8 {
    @memcpy(out[0..6], &frame.src_addr);
    @memcpy(out[6..12], &frame.dst_addr);
    out[12] = frame.channel;
    out[13] = @backingInt(frame.pdu_type);
    out[14] = @bitCast(frame.rssi_dbm);
    out[15] = frame.len;
    std.mem.writeInt(u32, out[16..20], frame.access_addr, .little);
    const n: usize = @min(frame.len, 240);
    @memcpy(out[wire_hdr_len .. wire_hdr_len + n], frame.payload_buf[0..n]);
    return out[0 .. wire_hdr_len + n];
}

fn deserializeFrame(raw: []const u8, ts_ns: u64) Frame {
    var f: Frame = .{
        .src_addr = raw[0..6].*,
        .dst_addr = raw[6..12].*,
        .channel = raw[12],
        .pdu_type = std.enums.fromInt(PduType, raw[13]) orelse .ll_data,
        .rssi_dbm = @bitCast(raw[14]),
        .len = @min(raw[15], @as(u8, @intCast(@min(raw.len - wire_hdr_len, 240)))),
        .access_addr = std.mem.readInt(u32, raw[16..20], .little),
        .timestamp_ns = ts_ns,
    };
    @memcpy(f.payload_buf[0..f.len], raw[wire_hdr_len .. wire_hdr_len + f.len]);
    return f;
}

// --- tests ---

const BleSink = struct {
    last_type: ?PduType = null,
    count: usize = 0,

    fn cb(self: *BleSink) RxCallback {
        return .{ .context = self, .onFrameFn = onFrame };
    }

    fn onFrame(ctx: *anyopaque, _: u16, frame: *const Frame) !void {
        const self: *BleSink = @ptrCast(@alignCast(ctx));
        self.last_type = frame.pdu_type;
        self.count += 1;
    }
};

test "ble air medium routes advertising, establishes connection, and delivers SMP frames" {
    const alloc = std.testing.allocator;
    var air = BleAirMedium.init(.{ .base_latency_ns = 500 });
    defer air.deinit(alloc);

    var periph_sink: BleSink = .{};
    var central_sink: BleSink = .{};
    const addr_p = [_]u8{ 0xAA, 0xBB, 0xCC, 0x01, 0x02, 0x03 };
    const addr_c = [_]u8{ 0x11, 0x22, 0x33, 0x04, 0x05, 0x06 };

    const periph = try air.addRadio(addr_p, .advertising, periph_sink.cb());
    const central = try air.addRadio(addr_c, .scanning, central_sink.cb());

    try air.transmit(alloc, periph, 100, Frame.make(addr_p, @splat(0xFF), 37, adv_access_addr, .adv_ind, "RA8-SENSOR"));
    _ = try air.pump(600);
    try std.testing.expectEqual(@as(?PduType, .adv_ind), central_sink.last_type);

    const conn_aa: u32 = 0x5065_5DAB;
    try air.transmit(alloc, central, 1_000, Frame.make(addr_c, addr_p, 37, conn_aa, .connect_ind, &.{ 0x01, 0x02 }));
    _ = try air.pump(1_500);
    try std.testing.expectEqual(Role.connected, air.radios[periph].role);
    try std.testing.expectEqual(Role.connected, air.radios[central].role);

    try air.transmit(alloc, central, 2_000, Frame.make(addr_c, addr_p, 12, conn_aa, .smp_pairing_req, &.{ 0x01, 0x04, 0x00 }));
    _ = try air.pump(2_500);
    try std.testing.expectEqual(@as(?PduType, .smp_pairing_req), periph_sink.last_type);
}
