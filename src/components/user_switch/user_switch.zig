//! A board user switch (RA8EMU-1043): a push button to ground on a GPIO pin
//! the board pulls high, whose pin also feeds one ICU IRQ channel. Which
//! pins and channels a board wires is the board's to say
//! (src/board/switches.zig for the EK-RA8D2).
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;

pub const Switch = struct {
    /// The host-side name, as the touch stream spells it ("sw1").
    name: []const u8,
    port: u8,
    pin: u4,
    /// The IRQ channel the pin feeds.
    irq: u8,
};

/// Hold or let go of `one`. Active-low with a pull-up, so a held switch
/// reads low. The edge for the ICU comes back only when the level changed.
pub fn set(pins: *gpio.Gpio, one: Switch, pressed: bool) ?pin_irq.Edge {
    const was_low = !pins.pinLevel(one.port, one.pin);
    pins.setInput(one.port, one.pin, !pressed);
    if (was_low == pressed) return null;
    return .{ .channel = one.irq, .port = one.port, .pin = one.pin, .falling = pressed };
}

const sw: Switch = .{ .name = "sw", .port = 2, .pin = 5, .irq = 7 };

fn pulled() gpio.Gpio {
    var pins = gpio.Gpio.init();
    pins.pullUp(sw.port, sw.pin);
    return pins;
}

test "holding a switch pulls its pin low and hands back a falling edge" {
    var pins = pulled();
    const edge = set(&pins, sw, true).?;
    try std.testing.expect(!pins.pinLevel(sw.port, sw.pin));
    try std.testing.expectEqual(@as(u8, 7), edge.channel);
    try std.testing.expectEqual(sw.port, edge.port);
    try std.testing.expectEqual(sw.pin, edge.pin);
    try std.testing.expect(edge.falling);
}

test "letting go raises the pin and hands back a rising edge" {
    var pins = pulled();
    _ = set(&pins, sw, true);
    const edge = set(&pins, sw, false).?;
    try std.testing.expect(pins.pinLevel(sw.port, sw.pin));
    try std.testing.expect(!edge.falling);
}

test "a set that leaves the level where it was hands back no edge" {
    var pins = pulled();
    try std.testing.expect(set(&pins, sw, false) == null);
    _ = set(&pins, sw, true);
    try std.testing.expect(set(&pins, sw, true) == null);
}
