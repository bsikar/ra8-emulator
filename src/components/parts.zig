//! The parts the catalog knows: the Click module's LSM6DSO IMU and MAX17048
//! fuel gauge on I2C, the e-paper panel on SPI, the AT modem on a UART, and
//! a push button and an LED on GPIO pins.
//!
//! The part files stay about the part. This file only says how one is made,
//! freed, and put on a line at an address, so a second gauge at 0x37 is the
//! same model at a different endpoint.
const std = @import("std");

const button = @import("button/button.zig");
const catalog = @import("catalog.zig");
const eink = @import("eink_it8951/panel.zig");
const endpoint = @import("endpoint.zig");
const esp_hosted = @import("esp32c6_hosted/hosted.zig");
const led = @import("led/led.zig");
const lsm6dso = @import("imu_lsm6dso/lsm6dso.zig");
const max17048 = @import("gauge_max17048/max17048.zig");
const modem = @import("modem_at/modem.zig");
const ov5640 = @import("camera_ov5640/sccb.zig");

pub const imu_name = "lsm6dso";
pub const gauge_name = "max17048";
pub const panel_name = "eink";
pub const modem_name = "modem";
pub const c6_name = "c6";
pub const button_name = "button";
pub const led_name = "led";
pub const camera_name = "ov5640";

/// Every model a run can name.
pub const all: catalog.Catalog = .{ .models = &models };

const models = [_]catalog.Model{
    I2cPart(lsm6dso.Imu).model(imu_name),
    I2cPart(max17048.Gauge).model(gauge_name),
    ChannelPart(eink.Panel, .spi).model(panel_name),
    ChannelPart(modem.Modem, .uart).model(modem_name),
    ChannelPart(esp_hosted.C6, .uart).model(c6_name),
    ChannelPart(button.Button, .gpio).model(button_name),
    ChannelPart(led.Led, .gpio).model(led_name),
    I2cPart(ov5640.Sensor).model(camera_name),
};

/// A part with a default state and a `device()` on the SPI, SCI or pin seam.
/// The channel or pin is the board's business (src/board/plug.zig), so bind
/// only wraps.
fn ChannelPart(comptime State: type, comptime kind: endpoint.Kind) type {
    return struct {
        fn model(comptime name: []const u8) catalog.Model {
            return .{
                .name = name,
                .kind = kind,
                .createFn = Owned(State).create,
                .destroyFn = Owned(State).destroy,
                .bindFn = bind,
            };
        }

        fn bind(state: *anyopaque, _: endpoint.Endpoint) catalog.Device {
            const part: *State = @ptrCast(@alignCast(state));
            return @unionInit(catalog.Device, @tagName(kind), part.device());
        }
    };
}

/// Make and free one default-initialised `State`.
fn Owned(comptime State: type) type {
    return struct {
        fn create(allocator: std.mem.Allocator) catalog.Error!*anyopaque {
            const state = try allocator.create(State);
            state.* = .{};
            return state;
        }

        fn destroy(allocator: std.mem.Allocator, state: *anyopaque) void {
            const part: *State = @ptrCast(@alignCast(state));
            if (@hasDecl(State, "deinit")) part.deinit();
            allocator.destroy(part);
        }
    };
}

/// A part with a default state and a `device()` on the I2C seam, moved to
/// the endpoint's address. A part whose register file has a power-on state
/// declares `powerOn`, so a plugged gauge reads a battery rather than zeros.
fn I2cPart(comptime Part: type) type {
    return struct {
        fn model(comptime name: []const u8) catalog.Model {
            return .{ .name = name, .kind = .i2c, .createFn = create, .destroyFn = destroy, .bindFn = bind };
        }

        fn create(allocator: std.mem.Allocator) catalog.Error!*anyopaque {
            const part = try allocator.create(Part);
            part.* = if (@hasDecl(Part, "powerOn")) Part.powerOn() else .{};
            return part;
        }

        fn destroy(allocator: std.mem.Allocator, state: *anyopaque) void {
            allocator.destroy(@as(*Part, @ptrCast(@alignCast(state))));
        }

        fn bind(state: *anyopaque, at: endpoint.Endpoint) catalog.Device {
            const part: *Part = @ptrCast(@alignCast(state));
            var device = part.device();
            device.address = at.i2c.address;
            return .{ .i2c = device };
        }
    };
}

test "the catalog knows the IMU and the fuel gauge as I2C models" {
    const imu = all.find(imu_name) orelse return error.Missing;
    const gauge = all.find(gauge_name) orelse return error.Missing;
    try std.testing.expectEqual(endpoint.Kind.i2c, imu.kind);
    try std.testing.expectEqual(endpoint.Kind.i2c, gauge.kind);
}

test "a made IMU answers WHO_AM_I at the endpoint's address" {
    const allocator = std.testing.allocator;
    const made = try all.make(allocator, imu_name, try endpoint.parse("i2c:touch@0x6A"));
    defer catalog.Catalog.destroy(allocator, made);
    const device = made.device.i2c;
    try std.testing.expectEqual(@as(u7, 0x6A), device.address);
    device.write(lsm6dso.reg.who_am_i);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), device.read(&byte));
    try std.testing.expectEqual(lsm6dso.identity, byte[0]);
    device.stop();
}

test "two gauges are two parts" {
    const allocator = std.testing.allocator;
    const first = try all.make(allocator, gauge_name, try endpoint.parse("i2c:touch@0x36"));
    defer catalog.Catalog.destroy(allocator, first);
    const second = try all.make(allocator, gauge_name, try endpoint.parse("i2c:touch@0x37"));
    defer catalog.Catalog.destroy(allocator, second);
    try std.testing.expect(first.state != second.state);
    try std.testing.expectEqual(@as(u7, max17048.address), first.device.i2c.address);
    try std.testing.expectEqual(@as(u7, 0x37), second.device.i2c.address);
}

test "binding a part the board holds leaves it the one that answers" {
    var held: lsm6dso.Imu = .{};
    const device = try all.bind(imu_name, &held, try endpoint.parse("i2c:touch@0x6B"));
    device.i2c.write(lsm6dso.reg.who_am_i);
    var byte: [1]u8 = undefined;
    _ = device.i2c.read(&byte);
    try std.testing.expectEqual(lsm6dso.identity, byte[0]);
    try std.testing.expect(held.reads != 0 or held.writes != 0 or !held.quiet());
}

test "a made gauge comes up at power-on, not zeroed" {
    const allocator = std.testing.allocator;
    const made = try all.make(allocator, gauge_name, try endpoint.parse("i2c:touch@0x36"));
    defer catalog.Catalog.destroy(allocator, made);
    const gauge: *const max17048.Gauge = @ptrCast(@alignCast(made.state));
    const soc: u16 = @as(u16, max17048.cell.default_soc) << max17048.cell.percent_shift;
    try std.testing.expectEqual(soc, gauge.word(max17048.reg.soc));
    try std.testing.expectEqual(max17048.cell.vcell, gauge.word(max17048.reg.vcell));
    const rate: u16 = @bitCast(-max17048.cell.crate_magnitude);
    try std.testing.expectEqual(rate, gauge.word(max17048.reg.crate));
}

test "the catalog knows the OV5640 camera as an I2C model" {
    const allocator = std.testing.allocator;
    const made = try all.make(allocator, camera_name, try endpoint.parse("i2c:riic@0x3C"));
    defer catalog.Catalog.destroy(allocator, made);
    const device = made.device.i2c;
    try std.testing.expectEqual(ov5640.address, device.address);
    device.write(@truncate(ov5640.reg.id_high >> 8));
    device.write(@truncate(ov5640.reg.id_high));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), device.read(&byte));
    try std.testing.expectEqual(ov5640.reg.id_high_value, byte[0]);
    device.stop();
}
