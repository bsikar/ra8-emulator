//! A push button on a GPIO pin, the part a run attaches with `button`.
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;
const gpio_pins = @import("ra8_chip").periph.gpio.pins;
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;

pub const Polarity = enum(u8) { active_low, active_high };

/// A push button on a GPIO pin with configurable polarity (default active-low,
/// matching SW1/SW2) and optional ICU pin-IRQ edge generation.
pub const Button = struct {
    link: ?gpio_pins.Link = null,
    pressed: bool = false,
    polarity: Polarity = .active_low,
    irq_channel: ?u8 = null,

    pub fn press(self: *Button) void {
        _ = self.setPressed(true);
    }

    pub fn release(self: *Button) void {
        _ = self.setPressed(false);
    }

    pub fn pressEdge(self: *Button) ?pin_irq.Edge {
        return self.setPressed(true);
    }

    pub fn releaseEdge(self: *Button) ?pin_irq.Edge {
        return self.setPressed(false);
    }

    pub fn setPressed(self: *Button, next: bool) ?pin_irq.Edge {
        const was_level = self.pinLevelFor(self.pressed);
        self.pressed = next;
        const next_level = self.pinLevelFor(next);
        const link = self.link orelse return null;
        link.drive(next_level);
        if (was_level == next_level) return null;
        const ch = self.irq_channel orelse return null;
        return .{ .channel = ch, .port = link.port, .pin = link.pin, .falling = !next_level };
    }

    fn pinLevelFor(self: *const Button, is_pressed: bool) bool {
        return switch (self.polarity) {
            .active_low => !is_pressed,
            .active_high => is_pressed,
        };
    }

    fn drive(self: *Button) void {
        if (self.link) |link| link.drive(self.pinLevelFor(self.pressed));
    }

    pub fn device(self: *Button) gpio_pins.Device {
        return .{ .context = self, .connectFn = connect, .heardFn = ignore };
    }

    fn connect(context: *anyopaque, link: gpio_pins.Link) void {
        const self: *Button = @ptrCast(@alignCast(context));
        self.link = link;
        self.drive();
    }

    fn ignore(_: *anyopaque, _: bool) void {}
};

test "button press and release drive active-low GPIO link and sync on connect" {
    var pins = gpio.Gpio.init();
    const link: gpio_pins.Link = .{ .pins = &pins, .port = 0, .pin = 8 };
    var btn = Button{};

    btn.press();
    try std.testing.expect(btn.pressed);

    const dev = btn.device();
    dev.connectFn(dev.context, link);
    try std.testing.expect(!link.level());

    btn.release();
    try std.testing.expect(link.level());

    btn.press();
    try std.testing.expect(!link.level());
    dev.heardFn(dev.context, true);
}

test "button supports active-high polarity and emits ICU pin-IRQ edges" {
    var pins = gpio.Gpio.init();
    const link: gpio_pins.Link = .{ .pins = &pins, .port = 1, .pin = 3 };
    var btn = Button{ .polarity = .active_high, .irq_channel = 12 };
    const dev = btn.device();
    dev.connectFn(dev.context, link);
    try std.testing.expect(!link.level());

    const press_edge = btn.pressEdge().?;
    try std.testing.expect(link.level());
    try std.testing.expectEqual(@as(u8, 12), press_edge.channel);
    try std.testing.expect(!press_edge.falling);
    try std.testing.expect(btn.pressEdge() == null);

    const rel_edge = btn.releaseEdge().?;
    try std.testing.expect(!link.level());
    try std.testing.expect(rel_edge.falling);
}
