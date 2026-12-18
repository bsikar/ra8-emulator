//! The EK-RA8D2's two user switches (UM Tbl 25, RA8EMU-1043), both on PORT0
//! with board pull-ups: SW1 = P009 on IRQ13, SW2 = P008 on IRQ12.
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;
const user_switch = @import("ra8_components").user_switch;

pub const user = [_]user_switch.Switch{
    .{ .name = "sw1", .port = 0, .pin = 9, .irq = 13 },
    .{ .name = "sw2", .port = 0, .pin = 8, .irq = 12 },
};

/// A port block with the switches' pull-ups in place, so a released switch
/// reads high from the first fetch and after every reset.
pub fn pulled() gpio.Gpio {
    var pins = gpio.Gpio.init();
    for (user) |one| {
        pins.pullUp(one.port, one.pin);
    }
    return pins;
}

test "the EK-RA8D2 switches are SW1 on P009 IRQ13 and SW2 on P008 IRQ12" {
    try std.testing.expectEqual(@as(usize, 2), user.len);
    try std.testing.expectEqualStrings("sw1", user[0].name);
    try std.testing.expectEqual(@as(u8, 0), user[0].port);
    try std.testing.expectEqual(@as(u4, 9), user[0].pin);
    try std.testing.expectEqual(@as(u8, 13), user[0].irq);
    try std.testing.expectEqualStrings("sw2", user[1].name);
    try std.testing.expectEqual(@as(u8, 0), user[1].port);
    try std.testing.expectEqual(@as(u4, 8), user[1].pin);
    try std.testing.expectEqual(@as(u8, 12), user[1].irq);
}

test "pulled port blocks read both switches released, before and after reset" {
    var pins = pulled();
    for (user) |one| {
        try std.testing.expect(pins.pinLevel(one.port, one.pin));
    }
    pins.setInput(0, 9, false);
    pins.reset();
    for (user) |one| {
        try std.testing.expect(pins.pinLevel(one.port, one.pin));
    }
    try std.testing.expect(!pins.pinLevel(0, 7));
}
