//! The EK-RA8D2's SPI peer: the idle frame and sideband lines of esp-hosted.
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;
const sci = @import("ra8_chip").periph.sci;

pub const dhcp = @import("dhcp.zig");
pub const dns = @import("dns/dns.zig");
pub const eth = @import("eth.zig");
pub const event = @import("event.zig");
pub const frame = @import("frame.zig");
pub const gateway = @import("gateway.zig");
pub const hold = @import("hold.zig");
pub const host_net = @import("host_net.zig");
pub const landing = @import("landing.zig");
pub const link = @import("link.zig");
pub const net = @import("net.zig");
pub const queue = @import("queue.zig");
pub const rpc = @import("rpc.zig");
pub const scan = @import("scan.zig");
pub const snapshot = @import("snapshot.zig");
pub const sock = @import("sock.zig");
pub const station = @import("station.zig");
pub const tape = @import("tape/tape.zig");
pub const udp = @import("udp.zig");
pub const worker = @import("worker.zig");

pub const channel: usize = 2;
pub const handshake_port: u8 = 0;
pub const handshake_pin: u4 = 6;
pub const data_ready_port: u8 = 4;
pub const data_ready_pin: u4 = 2;
pub const chip_select_port: u8 = 8;
pub const chip_select_pin: u4 = 4;
pub const frame_size: u16 = 1600;
pub const idle_header: u8 = 0xF8;

/// Board-configurable SCI channel and sideband GPIO pin assignment.
pub const PinConfig = struct {
    sci_channel: usize = channel,
    handshake_port: u8 = handshake_port,
    handshake_pin: u4 = handshake_pin,
    data_ready_port: u8 = data_ready_port,
    data_ready_pin: u4 = data_ready_pin,
    chip_select_port: u8 = chip_select_port,
    chip_select_pin: u4 = chip_select_pin,
};

/// The ESP32-C6 endpoint wired to a configurable SCI channel and sideband pins.
pub const C6 = struct {
    reply: [1]u8 = .{0},
    pins: ?*gpio.Gpio = null,
    config: PinConfig = .{},
    wire: link.Link = .{},

    pub fn init(self: *C6, serial: *sci.Sci, pins: *gpio.Gpio) void {
        self.connect(pins);
        serial.attachDevice(self.config.sci_channel, self.device());
    }

    pub fn connect(self: *C6, pins: *gpio.Gpio) void {
        self.pins = pins;
        pins.addObserver(self, pinChanged) catch |err| {
            std.log.warn("c6 gpio observer full: {s}", .{@errorName(err)});
        };
        pins.setInput(self.config.handshake_port, self.config.handshake_pin, true);
        pins.setInput(self.config.data_ready_port, self.config.data_ready_pin, false);
        pins.setInput(4, 12, true);
        pins.setInput(4, 13, true);
    }

    pub fn deinit(self: *C6) void {
        self.wire.deinit();
    }
    /// Hands the C6's DNS bridge the host Io it resolves names with.
    pub fn useIo(self: *C6, io: std.Io) void {
        self.wire.bridge.resolver.io = io;
    }
    /// Hands the C6's bridge the host network it opens sockets on
    /// (RA8EMU-1010), filled by the application from its socket layer.
    pub fn useNet(self: *C6, host: host_net.Net) void {
        self.wire.bridge.net = host;
    }
    /// Hands the C6's DNS bridge the background worker it resolves names
    /// on (RA8EMU-1020), filled by the application from its host threads.
    pub fn useWorker(self: *C6, background: worker.Worker) void {
        self.wire.bridge.worker = background;
    }
    /// Records or replays the C6's host traffic (RA8EMU-560).
    pub fn useTape(self: *C6, run: tape.Tape) void {
        self.wire.bridge.tape = run;
    }
    /// Replay requests that had no recording; a run with any must fail.
    pub fn tapeMisses(self: *const C6) u32 {
        return self.wire.bridge.tape.missed();
    }
    pub fn quiet(self: *const C6) bool {
        return !self.wire.networkActive();
    }

    pub fn device(self: *C6) sci.Device {
        return .{ .context = self, .feedFn = feed, .spi_only = true, .connectFn = connectDevice, .tickFn = tickDevice };
    }

    fn connectDevice(context: *anyopaque, pins: *gpio.Gpio) void {
        const self: *C6 = @ptrCast(@alignCast(context));
        self.connect(pins);
    }

    fn tickDevice(context: *anyopaque, pins: *gpio.Gpio) void {
        const self: *C6 = @ptrCast(@alignCast(context));
        self.tick(pins);
    }

    /// Polls host network traffic and refreshes the C6 sideband pins.
    pub fn tick(self: *C6, pins: *gpio.Gpio) void {
        self.wire.poll();
        self.updatePins(pins);
    }

    fn updatePins(self: *C6, pins: *gpio.Gpio) void {
        const cfg = self.config;
        const direction = pins.readReg(gpio.regAddress(cfg.chip_select_port, gpio.pcntr1), 4);
        const selected = direction & (@as(u32, 1) << cfg.chip_select_pin) != 0;
        const handshake = !selected or pins.pinLevel(cfg.chip_select_port, cfg.chip_select_pin);
        pins.setInput(cfg.handshake_port, cfg.handshake_pin, handshake);
        pins.setInput(cfg.data_ready_port, cfg.data_ready_pin, self.wire.dataReady());
    }

    fn pinChanged(context: *anyopaque, pins: *gpio.Gpio, port: u8) void {
        const self: *C6 = @ptrCast(@alignCast(context));
        if (port != self.config.chip_select_port) return;
        self.updatePins(pins);
    }

    fn feed(context: *anyopaque, byte: u8) []const u8 {
        const self: *C6 = @ptrCast(@alignCast(context));
        self.reply[0] = self.wire.exchange(byte);
        if (self.pins) |pins| {
            pins.setInput(self.config.handshake_port, self.config.handshake_pin, false);
            pins.setInput(self.config.data_ready_port, self.config.data_ready_pin, self.wire.dataReady());
        }
        return &self.reply;
    }
};

test "an empty C6 transmit queue answers with esp-hosted idle filler" {
    var serial = sci.Sci.init();
    var pins = gpio.Gpio.init();
    var peer = C6{};
    peer.init(&serial, &pins);
    const line = peer.device();
    var response: []const u8 = &.{};
    for (0..frame_size) |i| {
        response = line.feed(0);
        if (i == 0) {
            try std.testing.expectEqual(idle_header, response[0]);
        } else {
            try std.testing.expectEqual(@as(u8, 0), response[0]);
        }
    }
    response = line.feed(0);
    try std.testing.expectEqual(idle_header, response[0]);
}

test "HANDSHAKE follows Pmod1 chip select while DATA_READY idles low" {
    var serial = sci.Sci.init();
    var pins = gpio.Gpio.init();
    var peer = C6{};
    peer.init(&serial, &pins);
    try std.testing.expect(pins.pinLevel(handshake_port, handshake_pin));
    try std.testing.expect(!pins.pinLevel(data_ready_port, data_ready_pin));

    const pdr: u32 = @as(u32, 1) << chip_select_pin;
    const high = (pdr << 16) | pdr;
    pins.applyWrite(gpio.regAddress(chip_select_port, gpio.pcntr1), 4, high);
    try std.testing.expect(pins.pinLevel(handshake_port, handshake_pin));

    pins.applyWrite(gpio.regAddress(chip_select_port, gpio.pcntr1), 4, pdr);
    try std.testing.expect(!pins.pinLevel(handshake_port, handshake_pin));
}

test "SCI2 receives the C6 idle header in Simple-SPI mode" {
    var serial = sci.Sci.init();
    var pins = gpio.Gpio.init();
    var peer = C6{};
    peer.init(&serial, &pins);
    serial.write(
        sci.regAddress(channel, sci.off_ccr3),
        4,
        sci.spi.mod.simple_spi << sci.spi.mod.shift,
    );
    serial.write(
        sci.regAddress(channel, sci.off_ccr0),
        4,
        sci.ccr0.te | sci.ccr0.re,
    );
    serial.write(sci.regAddress(channel, sci.off_tdr), 4, 0);
    try std.testing.expectEqual(
        @as(u32, idle_header),
        serial.read(sci.regAddress(channel, sci.off_rdr), 4),
    );
}

test "a board tick raises DATA_READY for an asynchronously queued frame" {
    var serial = sci.Sci.init();
    var pins = gpio.Gpio.init();
    var peer = C6{};
    peer.init(&serial, &pins);
    var pending: [frame.frame_size]u8 = undefined;
    frame.filler(&pending);
    try std.testing.expect(peer.wire.queue.push(&pending));
    try std.testing.expect(!pins.pinLevel(data_ready_port, data_ready_pin));
    peer.tick(&pins);
    try std.testing.expect(pins.pinLevel(data_ready_port, data_ready_pin));
}

test "the C6 companion hooks leave DATA_READY low with an empty queue" {
    var pins = gpio.Gpio.init();
    var peer: C6 = .{};
    const device = peer.device();
    device.connect(&pins);
    device.tick(&pins);
    try std.testing.expect(!pins.pinLevel(data_ready_port, data_ready_pin));
}

test {
    _ = dhcp;
    _ = dns;
    _ = eth;
    _ = event;
    _ = frame;
    _ = gateway;
    _ = hold;
    _ = host_net;
    _ = landing;
    _ = link;
    _ = net;
    _ = queue;
    _ = rpc;
    _ = scan;
    _ = snapshot;
    _ = sock;
    _ = station;
    _ = tape;
    _ = udp;
    _ = worker;
}

test "C6 honors custom SCI channel and sideband pin configuration" {
    var serial = sci.Sci.init();
    var pins = gpio.Gpio.init();
    var peer = C6{ .config = .{
        .sci_channel = 3,
        .handshake_port = 1,
        .handshake_pin = 2,
        .data_ready_port = 2,
        .data_ready_pin = 5,
        .chip_select_port = 3,
        .chip_select_pin = 1,
    } };
    peer.init(&serial, &pins);
    try std.testing.expect(pins.pinLevel(1, 2));
    try std.testing.expect(!pins.pinLevel(2, 5));
    const pdr: u32 = @as(u32, 1) << 1;
    pins.applyWrite(gpio.regAddress(3, gpio.pcntr1), 4, pdr);
    try std.testing.expect(!pins.pinLevel(1, 2));
    serial.write(sci.regAddress(3, sci.off_ccr3), 4, sci.spi.mod.simple_spi << sci.spi.mod.shift);
    serial.write(sci.regAddress(3, sci.off_ccr0), 4, sci.ccr0.te | sci.ccr0.re);
    serial.write(sci.regAddress(3, sci.off_tdr), 4, 0);
    try std.testing.expectEqual(@as(u32, idle_header), serial.read(sci.regAddress(3, sci.off_rdr), 4));
}
