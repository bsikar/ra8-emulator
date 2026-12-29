//! Closed catalog payloads. Addresses, allocators and callbacks are wiring.
const std = @import("std");

const Button = @import("button/button.zig").Button;
const button_mod = @import("button/button.zig");
const C6 = @import("esp32c6_hosted/hosted.zig").C6;
const c6_snapshot = @import("esp32c6_hosted/snapshot.zig");
const catalog = @import("catalog.zig");
const chip = @import("ra8_chip");
const endpoint = @import("endpoint.zig");
const fields = @import("ra8_snapshot").fields;
const Gauge = @import("gauge_max17048/max17048.zig").Gauge;
const Imu = @import("imu_lsm6dso/lsm6dso.zig").Imu;
const Led = @import("led/led.zig").Led;
const lsm6dso = @import("imu_lsm6dso/lsm6dso.zig");
const Modem = @import("modem_at/modem.zig").Modem;
const modem_snapshot = @import("modem_at/snapshot.zig");
const ov5640 = @import("camera_ov5640/sccb.zig");
const Panel = @import("eink_it8951/panel.zig").Panel;
const panel_snapshot = @import("eink_it8951/snapshot.zig");
const parts = @import("parts.zig");

pub const Tag = enum { imu, gauge, panel, modem, c6, button, led, camera };
pub const names = .{
    parts.imu_name,
    parts.gauge_name,
    parts.panel_name,
    parts.modem_name,
    parts.c6_name,
    parts.button_name,
    parts.led_name,
    parts.camera_name,
};

pub fn name(tag: Tag) []const u8 {
    return switch (tag) {
        inline else => |one| names[@backingInt(one)],
    };
}

pub fn ofModel(model: *const catalog.Model) !Tag {
    inline for (std.meta.tags(Tag)) |tag| if (model == parts.all.find(name(tag)).?) return tag;
    return error.UnsupportedAttachment;
}

pub fn cast(comptime T: type, state: *anyopaque) *T {
    return @ptrCast(@alignCast(state));
}

/// Each model's own state type, in `Tag` order.
const states = .{ Imu, Gauge, Panel, Modem, C6, Button, Led, ov5640.Sensor };

/// A model binds this to hand back its callbacks. Only its address is taken.
fn Probe(comptime State: type) type {
    return struct {
        var state: State = undefined;
    };
}

/// Identify a known factory by its full device callback shape, not its name.
/// `device`'s context may be any foreign pointer, so it is never cast here.
pub fn identify(device: catalog.Device, at: endpoint.Endpoint) ?Tag {
    inline for (states, 0..) |State, index| {
        const tag: Tag = @fromBackingInt(index);
        const model = parts.all.find(name(tag)).?;
        if (model.kind == at.kind()) {
            const bound = model.bindFn(&Probe(State).state, at);
            if (sameCallbacks(device, bound)) return tag;
        }
    }
    return null;
}

pub fn kindOf(device: catalog.Device) endpoint.Kind {
    return switch (device) {
        .i2c => .i2c,
        .spi => .spi,
        .uart => .uart,
        .gpio => .gpio,
    };
}

pub fn context(device: catalog.Device) *anyopaque {
    return switch (device) {
        inline else => |part| part.context,
    };
}

pub fn sameCallbacks(a: catalog.Device, b: catalog.Device) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .i2c => |p| p.writeFn == b.i2c.writeFn and
            p.readFn == b.i2c.readFn and
            p.stopFn == b.i2c.stopFn and
            p.ackFn == b.i2c.ackFn and
            p.stretchFn == b.i2c.stretchFn,
        .spi => |p| p.exchangeFn == b.spi.exchangeFn,
        .uart => |p| p.feedFn == b.uart.feedFn and
            p.connectFn == b.uart.connectFn and
            p.tickFn == b.uart.tickFn and
            p.spi_only == b.uart.spi_only,
        .gpio => |p| p.connectFn == b.gpio.connectFn and p.heardFn == b.gpio.heardFn,
    };
}

pub fn writePayload(writer: *std.Io.Writer, tag: Tag, state: *anyopaque) !void {
    switch (tag) {
        .imu => try fields.write(writer, cast(Imu, state).*),
        .gauge => try fields.write(writer, cast(Gauge, state).*),
        .panel => try panel_snapshot.writePayload(writer, cast(Panel, state).*),
        .modem => try modem_snapshot.writePayload(writer, cast(Modem, state)),
        .c6 => try c6_snapshot.writePayload(writer, cast(C6, state)),
        .button => {
            const button = cast(Button, state);
            try fields.write(writer, button.pressed);
            try fields.write(writer, button.polarity);
            try fields.write(writer, button.irq_channel);
            const link: ?ButtonLink = if (button.link) |held| .{ .port = held.port, .pin = held.pin } else null;
            try fields.write(writer, link);
        },
        .led => try fields.write(writer, cast(Led, state).*),
        .camera => try fields.write(writer, cast(ov5640.Sensor, state).*),
    }
}

const ButtonLink = struct { port: u8, pin: u4 };

pub fn readPayload(tag: Tag, state: *anyopaque, pins: *chip.periph.gpio.Gpio, cursor: *fields.Cursor) !void {
    switch (tag) {
        .imu => {
            const value = try fields.read(Imu, cursor);
            if (!cursor.done() or value.pointer > value.registers.len) return error.BadValue;
            cast(Imu, state).* = value;
        },
        .gauge => {
            const value = try fields.read(Gauge, cursor);
            const bad_ptr = value.pointer > value.registers.len - 2 and value.pointer != 0xfe;
            if (!cursor.done() or bad_ptr or value.battery.soc_pct > 100) return error.BadValue;
            cast(Gauge, state).* = value;
        },
        .panel => try panel_snapshot.readPayload(cast(Panel, state), cursor),
        .modem => try modem_snapshot.readPayload(cast(Modem, state), cursor),
        .c6 => try c6_snapshot.readPayload(cast(C6, state), cursor),
        .button => try readButton(cast(Button, state), pins, cursor),
        .led => {
            const value = try fields.read(Led, cursor);
            if (!cursor.done()) return error.BadValue;
            cast(Led, state).* = value;
        },
        .camera => {
            const value = try fields.read(ov5640.Sensor, cursor);
            if (!cursor.done() or value.pointer_bytes > ov5640.reg.pointer_bytes) return error.BadValue;
            cast(ov5640.Sensor, state).* = value;
        },
    }
}

fn readButton(button: *Button, pins: *chip.periph.gpio.Gpio, cursor: *fields.Cursor) !void {
    const pressed = try fields.read(bool, cursor);
    const polarity = try fields.read(button_mod.Polarity, cursor);
    const irq_channel = try fields.read(?u8, cursor);
    const link = try fields.read(?ButtonLink, cursor);
    if (!cursor.done()) return error.BadValue;
    const resolved: ?@TypeOf(button.link.?) = if (link) |held| blk: {
        if (held.port >= chip.periph.gpio.port_count) return error.BadValue;
        break :blk .{ .pins = pins, .port = held.port, .pin = held.pin };
    } else null;
    button.pressed = pressed;
    button.polarity = polarity;
    button.irq_channel = irq_channel;
    button.link = resolved;
}

fn roundtrip(tag: Tag, source: *anyopaque, target: *anyopaque, pins: *chip.periph.gpio.Gpio) !void {
    var saved = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer saved.deinit();
    try writePayload(&saved.writer, tag, source);
    var cursor: fields.Cursor = .{ .bytes = saved.written() };
    try readPayload(tag, target, pins, &cursor);
}

test "attachment strict IMU button LED and gauge pointed guest state" {
    var pins: chip.periph.gpio.Gpio = .{};
    var imu: Imu = .{};
    imu.write(lsm6dso.reg.ctrl1_xl);
    imu.write(0x40);
    imu.stop();
    imu.write(lsm6dso.reg.outz_l_a);
    var restored_imu: Imu = .{};
    try roundtrip(.imu, &imu, &restored_imu, &pins);
    var expected: [2]u8 = undefined;
    var actual: [2]u8 = undefined;
    try std.testing.expectEqual(imu.read(&expected), restored_imu.read(&actual));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0x40 }, &actual);
    var button: Button = .{ .pressed = true, .link = .{ .pins = &pins, .port = 1, .pin = 4 } };
    var restored_button: Button = .{};
    try roundtrip(.button, &button, &restored_button, &pins);
    try std.testing.expect(restored_button.pressed);
    try std.testing.expect(restored_button.link.?.pins == &pins);
    try std.testing.expectEqual(@as(u8, 1), restored_button.link.?.port);
    var led: Led = .{ .lit = true, .edges = 55 };
    var restored_led: Led = .{};
    try roundtrip(.led, &led, &restored_led, &pins);
    try std.testing.expect(restored_led.lit);
    try std.testing.expectEqual(@as(u32, 55), restored_led.edges);
    var gauge = Gauge.powerOn();
    gauge.write(0x0c);
    gauge.write(0x12);
    var restored_gauge = Gauge.powerOn();
    try roundtrip(.gauge, &gauge, &restored_gauge, &pins);
    restored_gauge.write(0x34);
    try std.testing.expectEqual(@as(u16, 0x1234), restored_gauge.word(0x0c));
}

test "attachment strict panel pixels modem partial line and C6 next byte" {
    var pins: chip.periph.gpio.Gpio = .{};
    var panel: Panel = .{};
    panel.planes.allocator = std.testing.allocator;
    panel.planes.geometry = .{ .width = 3, .height = 2 };
    defer panel.deinit();
    try std.testing.expect(panel.planes.ready());
    panel.planes.image.set(2, 1, 0xa5);
    panel.planes.glass.set(1, 0, 0x5a);
    panel.high = 0x60;
    var restored: Panel = .{};
    restored.planes.allocator = std.testing.allocator;
    defer restored.deinit();
    try roundtrip(.panel, &panel, &restored, &pins);
    try std.testing.expectEqual(@as(u8, 0xa5), restored.planes.image.pixel(2, 1));
    try std.testing.expectEqual(@as(u8, 0x5a), restored.planes.glass.pixel(1, 0));
    try std.testing.expectEqual(panel.exchange(0), restored.exchange(0));
    var modem: Modem = .{};
    _ = modem.feed('A');
    _ = modem.feed('T');
    var restored_modem: Modem = .{};
    try roundtrip(.modem, &modem, &restored_modem, &pins);
    try std.testing.expectEqualSlices(u8, modem.feed(13), restored_modem.feed(13));
    var c6: C6 = .{};
    _ = c6.wire.exchange(0);
    var restored_c6: C6 = .{};
    try roundtrip(.c6, &c6, &restored_c6, &pins);
    try std.testing.expectEqual(c6.wire.exchange(0x56), restored_c6.wire.exchange(0x56));
}

test "attachment strict malformed pointed and panel burst payloads reject safely" {
    var pins: chip.periph.gpio.Gpio = .{};
    var imu: Imu = .{ .pointer = 200 };
    var target: Imu = .{};
    try std.testing.expectError(error.BadValue, roundtrip(.imu, &imu, &target, &pins));
    var panel: Panel = .{};
    panel.burst.len = panel.burst.buf.len + 1;
    var target_panel: Panel = .{};
    defer target_panel.deinit();
    try std.testing.expectError(error.BadValue, roundtrip(.panel, &panel, &target_panel, &pins));
    try std.testing.expectEqual(@as(usize, 0), target_panel.burst.len);
}

test "attachment strict IMU pointer at 0x80 after writing last register round-trips cleanly" {
    var pins: chip.periph.gpio.Gpio = .{};
    var imu: Imu = .{};
    imu.write(lsm6dso.reg.count - 1);
    imu.write(0x55);
    try std.testing.expectEqual(@as(u8, lsm6dso.reg.count), imu.pointer);
    var restored: Imu = .{};
    try roundtrip(.imu, &imu, &restored, &pins);
    try std.testing.expectEqual(@as(u8, lsm6dso.reg.count), restored.pointer);
    try std.testing.expectEqual(@as(u8, 0x55), restored.registers[lsm6dso.reg.count - 1]);
}
