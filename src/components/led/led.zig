//! An LED on a GPIO pin, the part a run attaches with `led`.
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;
const gpio_pins = @import("ra8_chip").periph.gpio.pins;

pub const Polarity = enum(u8) { active_high, active_low };

/// An LED on a pin the firmware drives: whether it is lit, its polarity
/// (default active-high), and how many times the lit state changed.
pub const Led = struct {
    lit: bool = false,
    polarity: Polarity = .active_high,
    edges: u32 = 0,

    pub fn device(self: *Led) gpio_pins.Device {
        return .{ .context = self, .connectFn = connect, .heardFn = heard };
    }

    fn isLitFor(self: *const Led, high: bool) bool {
        return switch (self.polarity) {
            .active_high => high,
            .active_low => !high,
        };
    }

    fn connect(context: *anyopaque, link: gpio_pins.Link) void {
        const self: *Led = @ptrCast(@alignCast(context));
        self.lit = self.isLitFor(link.level());
    }

    fn heard(context: *anyopaque, high: bool) void {
        const self: *Led = @ptrCast(@alignCast(context));
        const next = self.isLitFor(high);
        if (self.lit == next) return;
        self.lit = next;
        self.edges +|= 1;
    }
};

test "led tracks state changes, ignores duplicate levels, and saturates edge count" {
    var led = Led{};
    const dev = led.device();
    dev.heardFn(dev.context, false);
    try std.testing.expect(!led.lit);
    try std.testing.expectEqual(@as(u32, 0), led.edges);
    dev.heardFn(dev.context, true);
    dev.heardFn(dev.context, true);
    try std.testing.expect(led.lit);
    try std.testing.expectEqual(@as(u32, 1), led.edges);
    led.edges = std.math.maxInt(u32);
    dev.heardFn(dev.context, false);
    try std.testing.expect(!led.lit);
    try std.testing.expectEqual(std.math.maxInt(u32), led.edges);
}

test "active-low led lights when GPIO pin drives low" {
    var pins = gpio.Gpio.init();
    pins.pullUp(0, 4);
    var led = Led{ .polarity = .active_low };
    const dev = led.device();
    dev.connectFn(dev.context, .{ .pins = &pins, .port = 0, .pin = 4 });
    try std.testing.expect(!led.lit);
    dev.heardFn(dev.context, false);
    try std.testing.expect(led.lit);
    try std.testing.expectEqual(@as(u32, 1), led.edges);
}
