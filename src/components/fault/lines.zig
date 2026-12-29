//! Fault modes for a device on an SPI or UART line (RA8EMU-214, slice
//! RA8EMU-521). The I2C wrapper is fault.zig; this is the same idea on the
//! two seams that have no acknowledge, so there is no NACK mode here.
//!
//! Disconnected means the part hears nothing: an SPI frame reads back the
//! idle-high CIPO (0xFF) and a UART line goes silent. Stuck and garbage let
//! the part hear its bytes and rewrite what it sends back.
const std = @import("std");

const eink = @import("../eink_it8951/panel.zig");
const esp_hosted = @import("../esp32c6_hosted/hosted.zig");
const fault = @import("fault.zig");
const gpio = @import("ra8_chip").periph.gpio;
const modem = @import("../modem_at/modem.zig");
const sci_device = @import("ra8_chip").periph.sci.device;
const spi = @import("ra8_chip").periph.spi;

pub const LineMode = union(enum) {
    none,
    disconnected,
    stuck: u8,
    garbage: u32,
};

/// What an unpulled CIPO reads with nothing driving it.
pub const floating: u8 = 0xFF;

/// The most of one UART reply a fault rewrites. A longer reply is cut here
/// while a stuck or garbage mode is on.
pub const reply_cap: usize = 256;

pub const Spi = struct {
    inner: spi.Device,
    mode: LineMode = .none,
    noise: u32 = 0,

    pub fn wrap(inner: spi.Device) Spi {
        return .{ .inner = inner };
    }

    pub fn set(self: *Spi, mode: LineMode) void {
        self.mode = mode;
        if (mode == .garbage) self.noise = mode.garbage | 1;
    }

    pub fn device(self: *Spi) spi.Device {
        return .{ .context = self, .exchangeFn = exchange };
    }

    fn exchange(context: *anyopaque, byte: u8) u8 {
        const self: *Spi = @ptrCast(@alignCast(context));
        if (self.mode == .disconnected) return floating;
        const back = self.inner.exchange(byte);
        return switch (self.mode) {
            .stuck => |value| value,
            .garbage => fault.noiseByte(&self.noise),
            else => back,
        };
    }
};

pub const Uart = struct {
    inner: sci_device.Device,
    mode: LineMode = .none,
    noise: u32 = 0,
    reply: [reply_cap]u8 = undefined,

    pub fn wrap(inner: sci_device.Device) Uart {
        return .{ .inner = inner };
    }

    pub fn set(self: *Uart, mode: LineMode) void {
        self.mode = mode;
        if (mode == .garbage) self.noise = mode.garbage | 1;
    }

    pub fn device(self: *Uart) sci_device.Device {
        return .{
            .context = self,
            .feedFn = feed,
            .spi_only = self.inner.spi_only,
            .connectFn = if (self.inner.connectFn != null) connect else null,
            .tickFn = if (self.inner.tickFn != null) tick else null,
        };
    }

    fn connect(context: *anyopaque, pins: *gpio.Gpio) void {
        const self: *Uart = @ptrCast(@alignCast(context));
        if (self.mode == .disconnected) return;
        self.inner.connect(pins);
    }

    fn tick(context: *anyopaque, pins: *gpio.Gpio) void {
        const self: *Uart = @ptrCast(@alignCast(context));
        if (self.mode == .disconnected) return;
        self.inner.tick(pins);
    }

    fn feed(context: *anyopaque, byte: u8) []const u8 {
        const self: *Uart = @ptrCast(@alignCast(context));
        if (self.mode == .disconnected) return &.{};
        const said = self.inner.feed(byte);
        const out = self.reply[0..@min(said.len, reply_cap)];
        switch (self.mode) {
            .stuck => |value| @memset(out, value),
            .garbage => for (out) |*b| {
                b.* = fault.noiseByte(&self.noise);
            },
            else => return said,
        }
        return out;
    }
};

/// Clock "AT\r" through a UART device and return the reply to the CR.
fn sayAt(device: anytype) []const u8 {
    _ = device.feed('A');
    _ = device.feed('T');
    return device.feed('\r');
}

test "with no fault the panel and the modem answer as themselves" {
    var panel = eink.Panel.init();
    defer panel.deinit();
    var spi_fault = Spi.wrap(panel.device());
    var plain = eink.Panel.init();
    defer plain.deinit();
    try std.testing.expectEqual(plain.exchange(0x00), spi_fault.device().exchange(0x00));
    var unit = modem.Modem{};
    var uart = Uart.wrap(unit.device());
    try std.testing.expectEqualStrings("\r\nOK\r\n", sayAt(uart.device()));
}

test "a disconnected panel reads back a floating line and hears nothing" {
    var panel = eink.Panel.init();
    defer panel.deinit();
    var spi_fault = Spi.wrap(panel.device());
    spi_fault.set(.disconnected);
    const device = spi_fault.device();
    for (0..4) |_| {
        try std.testing.expectEqual(floating, device.exchange(0x12));
    }
    try std.testing.expect(panel.high == null);
}

test "a disconnected modem goes silent and hears nothing" {
    var unit = modem.Modem{};
    var uart = Uart.wrap(unit.device());
    uart.set(.disconnected);
    try std.testing.expectEqual(@as(usize, 0), sayAt(uart.device()).len);
    try std.testing.expect(unit.quiet());
}

test "a stuck line reads back one value, and the part still hears" {
    var panel = eink.Panel.init();
    defer panel.deinit();
    var spi_fault = Spi.wrap(panel.device());
    spi_fault.set(.{ .stuck = 0x5A });
    try std.testing.expectEqual(@as(u8, 0x5A), spi_fault.device().exchange(0x12));
    try std.testing.expectEqual(@as(?u8, 0x12), panel.high);
    var unit = modem.Modem{};
    var uart = Uart.wrap(unit.device());
    uart.set(.{ .stuck = '#' });
    try std.testing.expectEqualStrings("######", sayAt(uart.device()));
    try std.testing.expectEqual(@as(u32, 1), unit.answered);
}

test "garbage is the same noise for the same seed, on both lines" {
    var first = modem.Modem{};
    var a = Uart.wrap(first.device());
    a.set(.{ .garbage = 9 });
    var second = modem.Modem{};
    var b = Uart.wrap(second.device());
    b.set(.{ .garbage = 9 });
    const noise = sayAt(a.device());
    try std.testing.expectEqualSlices(u8, noise, sayAt(b.device()));
    try std.testing.expect(!std.mem.eql(u8, noise, "\r\nOK\r\n"));
    var p1 = eink.Panel.init();
    defer p1.deinit();
    var s1 = Spi.wrap(p1.device());
    s1.set(.{ .garbage = 9 });
    var p2 = eink.Panel.init();
    defer p2.deinit();
    var s2 = Spi.wrap(p2.device());
    s2.set(.{ .garbage = 9 });
    for (0..8) |_| {
        try std.testing.expectEqual(s1.device().exchange(0), s2.device().exchange(0));
    }
}

test "a UART wrapper keeps the part's wiring" {
    var unit = modem.Modem{};
    var uart = Uart.wrap(unit.device());
    try std.testing.expect(!uart.device().spi_only);
    try std.testing.expect(uart.device().connectFn == null);
    try std.testing.expect(uart.device().tickFn == null);
}

test "a fault-wrapped C6 preserves connectFn and tickFn unless disconnected" {
    var pins = gpio.Gpio.init();
    var c6: esp_hosted.C6 = .{};
    defer c6.deinit();
    var wrapped = Uart.wrap(c6.device());
    wrapped.set(.{ .stuck = 0xAA });
    const dev = wrapped.device();
    try std.testing.expect(dev.spi_only);
    try std.testing.expect(dev.connectFn != null);
    try std.testing.expect(dev.tickFn != null);

    dev.connect(&pins);
    try std.testing.expect(pins.pinLevel(esp_hosted.handshake_port, esp_hosted.handshake_pin));
    try std.testing.expect(!pins.pinLevel(esp_hosted.data_ready_port, esp_hosted.data_ready_pin));
    try std.testing.expect(esp_hosted.snapshot.observerMatches(&c6, &pins));

    var pending: [esp_hosted.frame.frame_size]u8 = undefined;
    esp_hosted.frame.filler(&pending);
    try std.testing.expect(c6.wire.queue.push(&pending));
    dev.tick(&pins);
    try std.testing.expect(pins.pinLevel(esp_hosted.data_ready_port, esp_hosted.data_ready_pin));

    // Disconnected mode suppresses both connectFn and tickFn sideband effects.
    var disc_pins = gpio.Gpio.init();
    var disc_c6: esp_hosted.C6 = .{};
    defer disc_c6.deinit();
    var disc = Uart.wrap(disc_c6.device());
    disc.set(.disconnected);
    const disc_dev = disc.device();
    disc_dev.connect(&disc_pins);
    try std.testing.expect(disc_pins.observers.isEmpty());
    try std.testing.expect(!disc_pins.pinLevel(esp_hosted.handshake_port, esp_hosted.handshake_pin));
    try std.testing.expect(disc_c6.wire.queue.push(&pending));
    disc_dev.tick(&disc_pins);
    try std.testing.expect(!disc_pins.pinLevel(esp_hosted.data_ready_port, esp_hosted.data_ready_pin));
}
