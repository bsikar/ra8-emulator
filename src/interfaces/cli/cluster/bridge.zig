//! Per-board Virtual Lab peripheral bridge & virtual-time stepping driver (RA8EMU-1599).
//!
//! Connects one `ra8_session.harness.Harness` (plus optional CPU1) to the cluster's
//! virtual fabrics (`EthSwitch`, `CanFdBus`, `BleAirMedium`, `UartCrossover`) and
//! recorders (`RecorderTap`), advancing the board by virtual `now_ns`.
const std = @import("std");

const codecs = @import("bridge_codecs.zig");
const config = @import("config.zig");
const esp_hosted = @import("ra8_components").esp_hosted;
const machine_mod = @import("ra8_chip").core.machine;
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
const recorders = @import("recorders.zig");

const canfd = ra8_chip.periph.canfd;
const gpio = ra8_chip.periph.gpio;
const lab = ra8_session.lab;
const sci = ra8_chip.periph.sci;

const max_board_profile_bytes: usize = 256 * 1024;
const max_step_iterations: usize = 64;
const max_quantum_cycles: u64 = 1_000_000;
const max_node_uarts: usize = 8;

const SciTxEvent = struct { channel: usize, byte: u8, ts_ns: u64 };
const HciTxEvent = struct { len: u16, ts_ns: u64, data: [256]u8 };
const UartBinding = struct { link: *lab.uart_cross.UartCrossover, side: lab.uart_cross.Side, channel: usize };

/// One booted board inside a multi-board cluster run. Heap-allocated so
/// peripheral taps and fabric RX callbacks hold stable pointers.
pub const BoardActor = struct {
    allocator: std.mem.Allocator = undefined,
    node_id: u16 = 0,
    name: []const u8 = "",
    harness: ra8_session.harness.Harness = undefined,
    cpu1: ?ra8_session.cpu1.bringup.Cpu1 = null,
    board_profile_owned: ?[]u8 = null,
    opened: bool = false,

    eth: ?*lab.eth_switch.EthSwitch = null,
    eth_port: ?u16 = null,
    can: ?*lab.canfd_bus.CanFdBus = null,
    can_node: ?u16 = null,
    ble: ?*lab.ble_air.BleAirMedium = null,
    ble_radio: ?u16 = null,
    ble_addr: [6]u8 = @splat(0),
    ble_role: lab.ble_air.Role = .advertising,
    uart_links: [max_node_uarts]UartBinding = undefined,
    uart_link_count: usize = 0,
    recorders: recorders.RecorderTap = .{},

    can_tx_seen: [2]u32 = .{ 0, 0 },
    sci_tx_buf: [256]SciTxEvent = undefined,
    sci_tx_len: usize = 0,

    c6_tx_frame: [esp_hosted.frame.frame_size]u8 = @splat(0),
    c6_tx_offset: u16 = 0,
    c6_hci_buf: [8]HciTxEvent = undefined,
    c6_hci_len: usize = 0,
    c6_rx_seq: u16 = 0,

    /// Open a board harness with optional per-node `--part`, `--board`, and `--cpu1`.
    pub fn open(
        self: *BoardActor,
        allocator: std.mem.Allocator,
        io: std.Io,
        file_ops: ra8_session.file_ops.Ops,
        node_id: u16,
        spec: config.NodeSpec,
    ) !void {
        self.* = .{ .allocator = allocator, .node_id = node_id, .name = spec.name };
        const machine = if (spec.part) |part_name|
            machine_mod.catalog.find(part_name) orelse return error.UnknownPart
        else
            null;
        const profile_text = try loadProfile(allocator, io, file_ops, spec, &self.board_profile_owned);
        errdefer if (self.board_profile_owned) |buf| allocator.free(buf);

        self.harness = try ra8_session.harness.open(allocator, io, .{
            .elf_path = spec.elf_path,
            .elf_bytes = spec.elf_bytes,
            .machine = machine,
            .board_profile = profile_text,
            .files = file_ops,
        });
        self.opened = true;
        errdefer self.deinit();

        try self.openCpu1(allocator, io, file_ops, spec);
        self.ble_addr = .{ 0x02, 0x52, 0xA8, 0x00, @truncate(node_id >> 8), @truncate(node_id) };
    }

    fn openCpu1(
        self: *BoardActor,
        allocator: std.mem.Allocator,
        io: std.Io,
        file_ops: ra8_session.file_ops.Ops,
        spec: config.NodeSpec,
    ) !void {
        if (spec.cpu1_elf_bytes) |bytes| {
            self.cpu1 = .{};
            try self.cpu1.?.openBytes(allocator, &self.harness, bytes);
            return;
        }
        if (spec.cpu1_elf_path) |path| {
            self.cpu1 = .{};
            try self.cpu1.?.open(allocator, io, file_ops.reader, &self.harness, path);
        }
    }

    pub fn deinit(self: *BoardActor) void {
        if (!self.opened) return;
        self.recorders.detach();
        self.harness.board().serial.tap = null;
        if (self.cpu1) |*c1| c1.close(self.allocator);
        self.cpu1 = null;
        self.harness.deinit();
        if (self.board_profile_owned) |buf| self.allocator.free(buf);
        self.board_profile_owned = null;
        self.opened = false;
    }

    pub fn driver(self: *BoardActor) lab.cluster.NodeDriver {
        return .{ .context = self, .stepFn = step, .flushTxFn = flushTx };
    }

    pub fn attachRecorders(self: *BoardActor, rec: *lab.logic.LogicRecorder, audio: *lab.audio_ring.AudioRing) void {
        const board = self.harness.board();
        board.serial.tap = .{ .ctx = self, .sent = onSciSent };
        self.recorders.attach(self.name, board, rec, audio);
    }

    pub fn attachEth(self: *BoardActor, sw: *lab.eth_switch.EthSwitch) !void {
        self.eth = sw;
        self.eth_port = try sw.addPort(.{ .context = self, .onFrameFn = onEthRx });
    }

    pub fn attachCan(self: *BoardActor, bus: *lab.canfd_bus.CanFdBus) !void {
        self.can = bus;
        self.can_node = try bus.addNode(.{ .context = self, .onFrameFn = onCanRx }, .{});
    }

    pub fn attachBle(self: *BoardActor, air: *lab.ble_air.BleAirMedium) !void {
        const board = self.harness.board();
        if (board.serial.channels[esp_hosted.channel].device == null) {
            board.c6.init(&board.serial, &board.pins);
        }
        board.serial.attachDevice(esp_hosted.channel, self.c6ProxyDevice());
        self.ble = air;
        self.ble_radio = try air.addRadio(self.ble_addr, self.ble_role, .{ .context = self, .onFrameFn = onBleRx });
    }

    pub fn attachUart(
        self: *BoardActor,
        link: *lab.uart_cross.UartCrossover,
        side: lab.uart_cross.Side,
        channel_override: ?usize,
    ) !void {
        if (self.uart_link_count >= max_node_uarts) return error.TooManyLinks;
        const ch = channel_override orelse self.harness.board().serial.console_index;
        self.uart_links[self.uart_link_count] = .{ .link = link, .side = side, .channel = ch };
        self.uart_link_count += 1;
        const cb: lab.uart_cross.ByteCallback = .{ .context = self, .onByteFn = onUartRx };
        if (side == .a) link.rx_a = cb else link.rx_b = cb;
    }

    fn step(ctx: *anyopaque, _: u16, now_ns: u64, quantum_ns: u64) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        const target_ns = now_ns +| quantum_ns;
        const board = self.harness.board();
        const session = self.harness.session();

        var iter: usize = 0;
        while (board.time.base.now() < target_ns and iter < max_step_iterations) : (iter += 1) {
            const carry = self.harness.grid().stretch.carry;
            const remaining = board.time.base.cyclesUntil(target_ns) -| carry;
            const budget = @max(@as(u64, 1), @min(max_quantum_cycles, remaining));
            session.setRunBudget(.cpu0, budget) catch |err| {
                if (err == error.CoreNotAttached) return;
                return err;
            };
            const before = board.time.base.now();
            const ended = session.run(.cpu0, .cont) catch |err| {
                if (err == error.CoreNotAttached) return;
                return err;
            };
            if (board.time.base.now() <= before or ended != .count) break;
        }
    }

    fn flushTx(ctx: *anyopaque, _: u16, now_ns: u64) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        try self.flushEth(now_ns);
        try self.flushCan();
        try self.flushBle(now_ns);
        try self.flushSci();
        try self.recorders.flush(self.allocator, now_ns);
    }

    fn flushEth(self: *BoardActor, now_ns: u64) !void {
        const sw = self.eth orelse return;
        const port = self.eth_port orelse return;
        const peer = &self.harness.board().rswitch.peer;
        while (peer.sent.peek()) |frame| {
            var copy: [ra8_chip.periph.eth.desc.limits.frame_max]u8 = undefined;
            const len = @min(frame.len, copy.len);
            @memcpy(copy[0..len], frame[0..len]);
            peer.sent.drop();
            sw.transmit(self.allocator, port, now_ns, copy[0..len]) catch |err| {
                if (err == error.InvalidFrameLength) continue;
                return err;
            };
        }
    }

    fn flushCan(self: *BoardActor) !void {
        const bus = self.can orelse return;
        const node = self.can_node orelse return;
        const board = self.harness.board();
        for (&board.can.units, 0..) |*unit, idx| {
            if (unit.sent == self.can_tx_seen[idx]) continue;
            self.can_tx_seen[idx] = unit.sent;
            const start = canfd.regs.off_tm0 / 4;
            const words: *const [canfd.fifo.frame_words]u32 = unit.shadow[start..][0..canfd.fifo.frame_words];
            try bus.submitTx(self.allocator, node, codecs.decodeHwCanFrame(words));
        }
    }

    fn flushBle(self: *BoardActor, now_ns: u64) !void {
        const air = self.ble orelse return;
        const radio = self.ble_radio orelse return;
        const count = self.c6_hci_len;
        self.c6_hci_len = 0;
        for (self.c6_hci_buf[0..count]) |ev| {
            const conn_aa = air.radios[radio].conn_access_addr;
            const maybe_frame = codecs.hciToBleFrame(self.ble_addr, conn_aa, ev.data[0..ev.len], &self.ble_role);
            try air.setRole(radio, self.ble_role);
            if (maybe_frame) |frame| {
                try air.transmit(self.allocator, radio, @max(ev.ts_ns, now_ns), frame);
            }
        }
    }

    fn flushSci(self: *BoardActor) !void {
        const count = self.sci_tx_len;
        self.sci_tx_len = 0;
        for (self.sci_tx_buf[0..count]) |ev| {
            const routed = try self.routeUartByte(ev);
            if (!routed) try self.recorders.recordUnroutedSci(self.allocator, ev.channel, ev.ts_ns, ev.byte);
        }
    }

    fn routeUartByte(self: *BoardActor, ev: SciTxEvent) !bool {
        var routed = false;
        for (self.uart_links[0..self.uart_link_count]) |binding| {
            if (binding.channel != ev.channel) continue;
            _ = try binding.link.sendByte(self.allocator, binding.side, ev.ts_ns, ev.byte);
            routed = true;
        }
        return routed;
    }

    fn onEthRx(ctx: *anyopaque, _: u16, _: u64, frame: []const u8) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        const rswitch = &self.harness.board().rswitch;
        _ = rswitch.peer.offer(frame);
        rswitch.tick();
    }

    fn onCanRx(ctx: *anyopaque, _: u16, frame: *const lab.canfd_bus.Frame) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        const hw = codecs.encodeHwCanFrame(frame);
        const board = self.harness.board();
        for (&board.can.units, 0..) |*unit, idx| {
            if (!unit.running() or !unit.rx.enabled() or !unit.accepts(hw.id())) continue;
            if (unit.queue.push(hw)) {
                unit.received +%= 1;
                if (idx == 0) board.can.raised = true;
            } else {
                unit.lost +%= 1;
                unit.rx_sts.lose();
            }
        }
    }

    fn onBleRx(ctx: *anyopaque, _: u16, frame: *const lab.ble_air.Frame) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        var hci_buf: [260]u8 = undefined;
        const hci = codecs.bleFrameToHci(frame, &hci_buf);
        if (hci.len == 0) return;
        var out: [esp_hosted.frame.frame_size]u8 = undefined;
        self.c6_rx_seq +%= 1;
        esp_hosted.frame.build(&out, .{ .interface = .hci, .seq = self.c6_rx_seq }, hci) catch return;
        const board = self.harness.board();
        _ = board.c6.wire.queue.push(&out);
        board.c6.tick(&board.pins);
    }

    fn onUartRx(ctx: *anyopaque, side: lab.uart_cross.Side, _: u64, byte: u8) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        const board = self.harness.board();
        for (self.uart_links[0..self.uart_link_count]) |binding| {
            if (binding.side == side) {
                board.serial.feed(binding.channel, &.{byte});
                return;
            }
        }
    }

    fn onSciSent(ctx: *anyopaque, channel: usize, byte: u8) void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        if (self.sci_tx_len >= self.sci_tx_buf.len) return;
        self.sci_tx_buf[self.sci_tx_len] = .{
            .channel = channel,
            .byte = byte,
            .ts_ns = self.harness.board().time.base.now(),
        };
        self.sci_tx_len += 1;
    }

    fn c6ProxyDevice(self: *BoardActor) sci.Device {
        return .{
            .context = self,
            .feedFn = c6ProxyFeed,
            .spi_only = true,
            .connectFn = c6ProxyConnect,
            .tickFn = c6ProxyTick,
        };
    }

    fn c6ProxyConnect(ctx: *anyopaque, pins: *gpio.Gpio) void {
        @as(*BoardActor, @ptrCast(@alignCast(ctx))).harness.board().c6.connect(pins);
    }

    fn c6ProxyTick(ctx: *anyopaque, pins: *gpio.Gpio) void {
        @as(*BoardActor, @ptrCast(@alignCast(ctx))).harness.board().c6.tick(pins);
    }

    fn c6ProxyFeed(ctx: *anyopaque, byte: u8) []const u8 {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        const board = self.harness.board();
        self.c6_tx_frame[self.c6_tx_offset] = byte;
        self.c6_tx_offset += 1;
        if (self.c6_tx_offset == esp_hosted.frame.frame_size) {
            self.c6_tx_offset = 0;
            self.captureC6HciFrame();
        }
        return board.c6.device().feed(byte);
    }

    fn captureC6HciFrame(self: *BoardActor) void {
        const parsed = esp_hosted.frame.parse(&self.c6_tx_frame) catch return;
        if (parsed.header.interface != .hci or parsed.payload.len == 0) return;
        if (self.c6_hci_len >= self.c6_hci_buf.len) return;
        var ev: HciTxEvent = .{
            .len = @intCast(@min(parsed.payload.len, 256)),
            .ts_ns = self.harness.board().time.base.now(),
            .data = @splat(0),
        };
        @memcpy(ev.data[0..ev.len], parsed.payload[0..ev.len]);
        self.c6_hci_buf[self.c6_hci_len] = ev;
        self.c6_hci_len += 1;
    }
};

fn loadProfile(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_ops: ra8_session.file_ops.Ops,
    spec: config.NodeSpec,
    owned: *?[]u8,
) !?[]const u8 {
    if (spec.board_profile_bytes) |text| return text;
    const path = spec.board_profile_path orelse return null;
    const text = try file_ops.reader.readAlloc(io, path, allocator, max_board_profile_bytes);
    owned.* = text;
    return text;
}
