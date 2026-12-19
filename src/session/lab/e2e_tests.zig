//! Multi-board Virtual Lab end-to-end tests (RA8EMU-1459, ADR 0004 D20).
//!
//! Verifies synchronized two- and three-board scenarios on one `Cluster`:
//! 1. Board A <-> Board B Ethernet framing & TCP 3-way handshake + payload
//!    exchange with programmed packet-drop retransmission and PCAP-NG capture.
//! 2. Board A <-> Board B BLE advertising, connection, and SMP pairing frame
//!    exchange with PCAP-NG LE Link Layer capture.
//! 3. 3-board CAN-FD simultaneous bitwise arbitration + 64-byte FD payload
//!    delivery and SocketCAN PCAP-NG capture.
//! 4. Board A <-> Board B UART crossover + LogicRecorder -> VCD & Sigrok `.sr`.
const std = @import("std");

const ble_air = @import("ble_air.zig");
const canfd_bus = @import("canfd_bus.zig");
const cluster_mod = @import("cluster.zig");
const eth_switch = @import("eth_switch.zig");
const logic = @import("logic.zig");
const pcapng = @import("pcapng.zig");
const sigrok = @import("sigrok.zig");
const uart_cross = @import("uart_cross.zig");
const vcd = @import("vcd.zig");

// --- tests ---

const PcapTapSink = struct {
    stream: *pcapng.Stream,
    writer: *std.Io.Writer,
    iface_id: u32,

    fn ethTap(self: *PcapTapSink) eth_switch.TapCallback {
        return .{ .context = self, .onPacketFn = onPkt };
    }

    fn bleTap(self: *PcapTapSink) ble_air.TapCallback {
        return .{ .context = self, .onBlePacketFn = onPkt };
    }

    fn canTap(self: *PcapTapSink) canfd_bus.TapCallback {
        return .{ .context = self, .onSocketCanFn = onPkt };
    }

    fn onPkt(ctx: *anyopaque, ts_ns: u64, bytes: []const u8) !void {
        const self: *PcapTapSink = @ptrCast(@alignCast(ctx));
        try self.stream.writePacket(self.writer, self.iface_id, ts_ns, bytes);
    }
};

const TcpPeer = struct {
    allocator: std.mem.Allocator,
    sw: *eth_switch.EthSwitch,
    port_id: u16 = 0,
    mac: [6]u8,
    peer_mac: [6]u8,
    is_client: bool,
    state: enum { init, syn_sent, syn_rx, established, done } = .init,
    retransmits: usize = 0,
    last_tx_ns: u64 = 0,
    rx_payload: [32]u8 = @splat(0),
    rx_payload_len: usize = 0,

    fn driver(self: *TcpPeer) cluster_mod.NodeDriver {
        return .{ .context = self, .stepFn = step };
    }

    fn rxCb(self: *TcpPeer) eth_switch.RxCallback {
        return .{ .context = self, .onFrameFn = onFrame };
    }

    fn sendTcp(self: *TcpPeer, now_ns: u64, flags: u8, payload: []const u8) !void {
        var frame: [128]u8 = @splat(0);
        @memcpy(frame[0..6], &self.peer_mac);
        @memcpy(frame[6..12], &self.mac);
        std.mem.writeInt(u16, frame[12..14], 0x0800, .big); // IPv4
        frame[14] = 0x45; // IPv4 header 20B
        frame[23] = 6; // TCP proto
        // Minimal 20-byte TCP header starting at offset 34
        std.mem.writeInt(u16, frame[34..36], if (self.is_client) 40000 else 8080, .big);
        std.mem.writeInt(u16, frame[36..38], if (self.is_client) 8080 else 40000, .big);
        frame[46] = 0x50; // data offset = 5 words
        frame[47] = flags;
        @memcpy(frame[54 .. 54 + payload.len], payload);
        self.last_tx_ns = now_ns;
        try self.sw.transmit(self.allocator, self.port_id, now_ns, frame[0 .. 54 + payload.len]);
    }

    fn step(ctx: *anyopaque, _: u16, now_ns: u64, _: u64) !void {
        const self: *TcpPeer = @ptrCast(@alignCast(ctx));
        if (!self.is_client) return;
        if (self.state == .init) {
            self.state = .syn_sent;
            try self.sendTcp(now_ns, 0x02, "");
        } else if (self.state == .syn_sent and now_ns -| self.last_tx_ns >= 30_000) {
            self.retransmits += 1;
            try self.sendTcp(now_ns, 0x02, "");
        } else if (self.state == .established and now_ns -| self.last_tx_ns >= 30_000) {
            self.retransmits += 1;
            try self.sendTcp(now_ns, 0x18, "RA8-TCP-OK");
        }
    }

    fn onFrame(ctx: *anyopaque, _: u16, now_ns: u64, frame: []const u8) !void {
        const self: *TcpPeer = @ptrCast(@alignCast(ctx));
        if (frame.len < 54 or std.mem.readInt(u16, frame[12..14], .big) != 0x0800) return;
        const flags = frame[47];
        const payload = frame[54..];
        if (!self.is_client and flags == 0x02) {
            self.state = .syn_rx;
            try self.sendTcp(now_ns, 0x12, ""); // SYN+ACK
        } else if (self.is_client and flags == 0x12 and self.state == .syn_sent) {
            self.state = .established;
            try self.sendTcp(now_ns, 0x18, "RA8-TCP-OK"); // PSH+ACK
        } else if (!self.is_client and flags == 0x18) {
            self.state = .done;
            const n = @min(payload.len, self.rx_payload.len);
            @memcpy(self.rx_payload[0..n], payload[0..n]);
            self.rx_payload_len = n;
            try self.sendTcp(now_ns, 0x10, ""); // ACK
        } else if (self.is_client and flags == 0x10 and self.state == .established) {
            self.state = .done;
        }
    }
};

test "E2E: Board A <-> B Ethernet TCP handshake recovers from drop and captures PCAP-NG" {
    const alloc = std.testing.allocator;
    var pcap_out: std.Io.Writer.Allocating = .init(alloc);
    defer pcap_out.deinit();
    var pcap_stream: pcapng.Stream = .{};
    const eth_if = try pcap_stream.addInterface(.ethernet, "vswitch0");
    var tap_sink: PcapTapSink = .{ .stream = &pcap_stream, .writer = &pcap_out.writer, .iface_id = eth_if };

    // Drop every 3rd packet to prove TCP retransmission over impaired L2 switch!
    var sw = eth_switch.EthSwitch.init(.{ .base_latency_ns = 5_000, .drop_every_n = 3 });
    defer sw.deinit(alloc);
    sw.tap = tap_sink.ethTap();

    const mac_a = [_]u8{ 0x02, 0xAA, 0x00, 0x00, 0x00, 0x01 };
    const mac_b = [_]u8{ 0x02, 0xBB, 0x00, 0x00, 0x00, 0x02 };
    var board_a: TcpPeer = .{ .allocator = alloc, .sw = &sw, .mac = mac_a, .peer_mac = mac_b, .is_client = true };
    var board_b: TcpPeer = .{ .allocator = alloc, .sw = &sw, .mac = mac_b, .peer_mac = mac_a, .is_client = false };
    board_a.port_id = try sw.addPort(board_a.rxCb());
    board_b.port_id = try sw.addPort(board_b.rxCb());

    var cluster = cluster_mod.Cluster.init(10_000);
    cluster.eth = &sw;
    _ = try cluster.addNode("board-a", board_a.driver());
    _ = try cluster.addNode("board-b", board_b.driver());
    _ = try cluster.runUntil(alloc, 200_000);

    try std.testing.expect(board_b.state == .done);
    try std.testing.expectEqualStrings("RA8-TCP-OK", board_b.rx_payload[0..board_b.rx_payload_len]);
    try std.testing.expect(sw.queue.stats.dropped >= 1);
    try std.testing.expect(pcap_stream.packets_written >= 4);
    try std.testing.expectEqual(pcapng.shb_type, std.mem.readInt(u32, pcap_out.written()[0..4], .little));
}

const BlePairingNode = struct {
    allocator: std.mem.Allocator,
    air: *ble_air.BleAirMedium,
    radio_id: u16 = 0,
    addr: [6]u8,
    peer_addr: [6]u8,
    is_central: bool,
    step_done: bool = false,
    paired: bool = false,
    frames_seen: usize = 0,

    fn driver(self: *BlePairingNode) cluster_mod.NodeDriver {
        return .{ .context = self, .stepFn = step };
    }

    fn rxCb(self: *BlePairingNode) ble_air.RxCallback {
        return .{ .context = self, .onFrameFn = onFrame };
    }

    fn step(ctx: *anyopaque, _: u16, now_ns: u64, _: u64) !void {
        const self: *BlePairingNode = @ptrCast(@alignCast(ctx));
        if (!self.is_central and !self.step_done) {
            self.step_done = true;
            try self.air.transmit(
                self.allocator,
                self.radio_id,
                now_ns,
                ble_air.Frame.make(self.addr, @splat(0xFF), 37, ble_air.adv_access_addr, .adv_ind, "RA8-BLE"),
            );
        }
    }

    fn onFrame(ctx: *anyopaque, _: u16, frame: *const ble_air.Frame) !void {
        const self: *BlePairingNode = @ptrCast(@alignCast(ctx));
        self.frames_seen += 1;
        const aa: u32 = 0x5065_5DAB;
        switch (frame.pdu_type) {
            .adv_ind => if (self.is_central) {
                try self.air.transmit(
                    self.allocator,
                    self.radio_id,
                    frame.timestamp_ns,
                    ble_air.Frame.make(self.addr, self.peer_addr, 37, aa, .connect_ind, &.{ 0x10, 0x00 }),
                );
            },
            .connect_ind => if (!self.is_central) {
                try self.air.transmit(
                    self.allocator,
                    self.radio_id,
                    frame.timestamp_ns,
                    ble_air.Frame.make(self.addr, self.peer_addr, 5, aa, .smp_pairing_req, &.{ 0x01, 0x03, 0x00 }),
                );
            },
            .smp_pairing_req => if (self.is_central) {
                try self.air.transmit(
                    self.allocator,
                    self.radio_id,
                    frame.timestamp_ns,
                    ble_air.Frame.make(self.addr, self.peer_addr, 6, aa, .smp_pairing_rsp, &.{ 0x02, 0x03, 0x00 }),
                );
            },
            .smp_pairing_rsp => if (!self.is_central) {
                try self.air.transmit(
                    self.allocator,
                    self.radio_id,
                    frame.timestamp_ns,
                    ble_air.Frame.make(self.addr, self.peer_addr, 7, aa, .smp_pairing_confirm, &.{ 0x03, 0xCA, 0xFE }),
                );
            },
            .smp_pairing_confirm => if (self.is_central) {
                self.paired = true;
                try self.air.transmit(
                    self.allocator,
                    self.radio_id,
                    frame.timestamp_ns,
                    ble_air.Frame.make(self.addr, self.peer_addr, 8, aa, .smp_pairing_random, &.{ 0x04, 0xBE, 0xEF }),
                );
            },
            .smp_pairing_random => if (!self.is_central) {
                self.paired = true;
            },
            else => {},
        }
    }
};

test "E2E: Board A <-> B BLE advertising, connect, and SMP pairing exchange + PCAP-NG" {
    const alloc = std.testing.allocator;
    var pcap_out: std.Io.Writer.Allocating = .init(alloc);
    defer pcap_out.deinit();
    var pcap_stream: pcapng.Stream = .{};
    const ble_if = try pcap_stream.addInterface(.bluetooth_le_ll, "ble-air0");
    var tap_sink: PcapTapSink = .{ .stream = &pcap_stream, .writer = &pcap_out.writer, .iface_id = ble_if };

    var air = ble_air.BleAirMedium.init(.{ .base_latency_ns = 2_000 });
    defer air.deinit(alloc);
    air.tap = tap_sink.bleTap();

    const addr_a = [_]u8{ 0xA0, 0x00, 0x00, 0x00, 0x00, 0x01 };
    const addr_b = [_]u8{ 0xB0, 0x00, 0x00, 0x00, 0x00, 0x02 };
    var periph: BlePairingNode = .{
        .allocator = alloc,
        .air = &air,
        .addr = addr_a,
        .peer_addr = addr_b,
        .is_central = false,
    };
    var central: BlePairingNode = .{
        .allocator = alloc,
        .air = &air,
        .addr = addr_b,
        .peer_addr = addr_a,
        .is_central = true,
    };
    periph.radio_id = try air.addRadio(addr_a, .advertising, periph.rxCb());
    central.radio_id = try air.addRadio(addr_b, .scanning, central.rxCb());

    var cluster = cluster_mod.Cluster.init(5_000);
    cluster.ble = &air;
    _ = try cluster.addNode("ble-periph", periph.driver());
    _ = try cluster.addNode("ble-central", central.driver());
    _ = try cluster.runUntil(alloc, 100_000);

    try std.testing.expect(periph.paired);
    try std.testing.expect(central.paired);
    try std.testing.expectEqual(@as(u64, 6), pcap_stream.packets_written);
}

const CanNodeActor = struct {
    allocator: std.mem.Allocator,
    bus: *canfd_bus.CanFdBus,
    node_id: u16 = 0,
    tx_frame: canfd_bus.Frame,
    sent: bool = false,
    rx_ids: [8]u32 = @splat(0),
    rx_lens: [8]u8 = @splat(0),
    rx_count: usize = 0,

    fn driver(self: *CanNodeActor) cluster_mod.NodeDriver {
        return .{ .context = self, .stepFn = step };
    }

    fn rxCb(self: *CanNodeActor) canfd_bus.RxCallback {
        return .{ .context = self, .onFrameFn = onFrame };
    }

    fn step(ctx: *anyopaque, _: u16, _: u64, _: u64) !void {
        const self: *CanNodeActor = @ptrCast(@alignCast(ctx));
        if (!self.sent) {
            self.sent = true;
            try self.bus.submitTx(self.allocator, self.node_id, self.tx_frame);
        }
    }

    fn onFrame(ctx: *anyopaque, _: u16, frame: *const canfd_bus.Frame) !void {
        const self: *CanNodeActor = @ptrCast(@alignCast(ctx));
        if (self.rx_count < self.rx_ids.len) {
            self.rx_ids[self.rx_count] = frame.can_id;
            self.rx_lens[self.rx_count] = frame.len;
            self.rx_count += 1;
        }
    }
};

test "E2E: 3-board CAN-FD bitwise arbitration with 64-byte FD payload and PCAP-NG" {
    const alloc = std.testing.allocator;
    var pcap_out: std.Io.Writer.Allocating = .init(alloc);
    defer pcap_out.deinit();
    var pcap_stream: pcapng.Stream = .{};
    const can_if = try pcap_stream.addInterface(.can_socketcan, "vcan0");
    var tap_sink: PcapTapSink = .{ .stream = &pcap_stream, .writer = &pcap_out.writer, .iface_id = can_if };

    var bus = canfd_bus.CanFdBus.init(.{});
    defer bus.deinit(alloc);
    bus.tap = tap_sink.canTap();

    const fd64: [64]u8 = @splat(0x5A);
    var n0: CanNodeActor = .{
        .allocator = alloc,
        .bus = &bus,
        .tx_frame = canfd_bus.Frame.make(0x300, false, true, "lowest"),
    };
    var n1: CanNodeActor = .{
        .allocator = alloc,
        .bus = &bus,
        .tx_frame = canfd_bus.Frame.make(0x100, false, true, &fd64),
    };
    var n2: CanNodeActor = .{
        .allocator = alloc,
        .bus = &bus,
        .tx_frame = canfd_bus.Frame.make((0x100 << 18) | 0x22, true, true, "ext-frame"),
    };
    n0.node_id = try bus.addNode(n0.rxCb(), .{});
    n1.node_id = try bus.addNode(n1.rxCb(), .{});
    n2.node_id = try bus.addNode(n2.rxCb(), .{});

    var cluster = cluster_mod.Cluster.init(200_000);
    cluster.canfd = &bus;
    _ = try cluster.addNode("ecu-low", n0.driver());
    _ = try cluster.addNode("ecu-hi", n1.driver());
    _ = try cluster.addNode("ecu-ext", n2.driver());
    _ = try cluster.runUntil(alloc, 2_000_000);

    try std.testing.expectEqual(@as(u64, 3), bus.total_frames);
    try std.testing.expectEqual(@as(usize, 2), n0.rx_count);
    try std.testing.expectEqual(@as(u32, 0x100), n0.rx_ids[0]);
    try std.testing.expectEqual(@as(u8, 64), n0.rx_lens[0]);
    try std.testing.expectEqual(@as(u32, (0x100 << 18) | 0x22), n0.rx_ids[1]);
    try std.testing.expectEqual(@as(u64, 3), pcap_stream.packets_written);
}

const UartEchoActor = struct {
    allocator: std.mem.Allocator,
    link: *uart_cross.UartCrossover,
    side: uart_cross.Side,
    sent: bool = false,
    rx_buf: [16]u8 = @splat(0),
    rx_len: usize = 0,

    fn driver(self: *UartEchoActor) cluster_mod.NodeDriver {
        return .{ .context = self, .stepFn = step };
    }

    fn rxCb(self: *UartEchoActor) uart_cross.ByteCallback {
        return .{ .context = self, .onByteFn = onByte };
    }

    fn step(ctx: *anyopaque, _: u16, now_ns: u64, _: u64) !void {
        const self: *UartEchoActor = @ptrCast(@alignCast(ctx));
        if (self.side == .a and !self.sent) {
            self.sent = true;
            _ = try self.link.sendSlice(self.allocator, .a, now_ns, "AB");
        }
    }

    fn onByte(ctx: *anyopaque, _: uart_cross.Side, now_ns: u64, byte: u8) !void {
        const self: *UartEchoActor = @ptrCast(@alignCast(ctx));
        if (self.rx_len < self.rx_buf.len) {
            self.rx_buf[self.rx_len] = byte;
            self.rx_len += 1;
        }
        if (self.side == .b) {
            _ = try self.link.sendByte(self.allocator, .b, now_ns, byte);
        }
    }
};

test "E2E: UART crossover echo populates LogicRecorder and exports VCD + Sigrok .sr" {
    const alloc = std.testing.allocator;
    var rec: logic.LogicRecorder = .{};
    defer rec.deinit(alloc);
    const a_tx = try rec.addChannel("BOARD_A_TX", .uart, 1, 1);
    const b_tx = try rec.addChannel("BOARD_B_TX", .uart, 1, 1);

    var link = uart_cross.UartCrossover.init(1_000_000, .{});
    defer link.deinit(alloc);
    link.logic_tap = .{ .recorder = &rec, .allocator = alloc, .a_tx_ch = a_tx, .b_tx_ch = b_tx };

    var board_a: UartEchoActor = .{ .allocator = alloc, .link = &link, .side = .a };
    var board_b: UartEchoActor = .{ .allocator = alloc, .link = &link, .side = .b };
    link.rx_a = board_a.rxCb();
    link.rx_b = board_b.rxCb();

    var cluster = cluster_mod.Cluster.init(5_000);
    try cluster.addUartLink(&link);
    _ = try cluster.addNode("uart-a", board_a.driver());
    _ = try cluster.addNode("uart-b", board_b.driver());
    _ = try cluster.runUntil(alloc, 100_000);

    try std.testing.expectEqualStrings("AB", board_b.rx_buf[0..board_b.rx_len]);
    try std.testing.expectEqualStrings("AB", board_a.rx_buf[0..board_a.rx_len]);

    var vcd_out: std.Io.Writer.Allocating = .init(alloc);
    defer vcd_out.deinit();
    try vcd.write(&vcd_out.writer, &rec, .{});
    try std.testing.expect(std.mem.indexOf(u8, vcd_out.written(), "BOARD_A_TX") != null);
    try std.testing.expect(std.mem.indexOf(u8, vcd_out.written(), "BOARD_B_TX") != null);

    var sr_out: std.Io.Writer.Allocating = .init(alloc);
    defer sr_out.deinit();
    try sigrok.write(&sr_out.writer, alloc, &rec, .{ .sample_rate_hz = 1_000_000 });
    try std.testing.expect(sr_out.written().len > 100);
    try std.testing.expectEqual(@as(u32, 0x0403_4B50), std.mem.readInt(u32, sr_out.written()[0..4], .little));
}
