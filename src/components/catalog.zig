//! The device models a run can attach by name, and how one is made.
//!
//! A model is a part that is not soldered to the board: a sensor on a Click
//! module, a flash chip, a second fuel gauge. The bus controllers already
//! take their devices through one seam each (riic_bus.Device, spi.Device,
//! sci_device.Device, gpio_pins.Device), so the catalog adds no seam of its own. It names a
//! model, says which kind of endpoint it plugs into, and makes an instance
//! that hands back that bus's Device. The controllers never learn that a
//! model exists.
const std = @import("std");

const endpoint = @import("endpoint.zig");
const gpio_pins = @import("ra8_chip").periph.gpio.pins;
const riic_bus = @import("ra8_chip").periph.riic.bus;
const sci_device = @import("ra8_chip").periph.sci.device;
const spi = @import("ra8_chip").periph.spi;

/// What an instance offers its bus or pin.
pub const Device = union(enum) {
    i2c: riic_bus.Device,
    spi: spi.Device,
    uart: sci_device.Device,
    gpio: gpio_pins.Device,
};

/// One attached model: the device its bus talks to and the state behind
/// it, which `Catalog.destroy` gives back.
pub const Instance = struct {
    model: *const Model,
    device: Device,
    state: *anyopaque,
};

/// A model owns its state (create, destroy) apart from where it sits on a
/// bus (bind), so a board can bind storage it already holds and a run can
/// make a fresh instance for each extra endpoint.
pub const Model = struct {
    name: []const u8,
    kind: endpoint.Kind,
    createFn: *const fn (std.mem.Allocator) Error!*anyopaque,
    destroyFn: *const fn (std.mem.Allocator, *anyopaque) void,
    /// The device for this state at this endpoint. The endpoint is already
    /// known to be of `kind`.
    bindFn: *const fn (*anyopaque, endpoint.Endpoint) Device,
};

pub const Error = error{
    UnknownModel,
    WrongEndpoint,
    OutOfMemory,
};

pub const Catalog = struct {
    models: []const Model,

    pub fn find(self: Catalog, name: []const u8) ?*const Model {
        for (self.models) |*model| {
            if (std.mem.eql(u8, model.name, name)) return model;
        }
        return null;
    }

    /// A model that exists and plugs into this kind of endpoint.
    fn fitting(self: Catalog, name: []const u8, at: endpoint.Endpoint) Error!*const Model {
        const model = self.find(name) orelse return Error.UnknownModel;
        if (model.kind != at.kind()) return Error.WrongEndpoint;
        return model;
    }

    /// A fresh instance of `name` at `at`; give it back with `destroy`.
    pub fn make(
        self: Catalog,
        allocator: std.mem.Allocator,
        name: []const u8,
        at: endpoint.Endpoint,
    ) Error!Instance {
        const model = try self.fitting(name, at);
        const state = try model.createFn(allocator);
        return .{ .model = model, .device = model.bindFn(state, at), .state = state };
    }

    /// The device of `name` over state the caller holds. `state` must be
    /// that model's own state type.
    pub fn bind(self: Catalog, name: []const u8, state: *anyopaque, at: endpoint.Endpoint) Error!Device {
        const model = try self.fitting(name, at);
        return model.bindFn(state, at);
    }

    pub fn destroy(allocator: std.mem.Allocator, instance: Instance) void {
        instance.model.destroyFn(allocator, instance.state);
    }
};

/// A one-register I2C part: a write stores the byte, a read returns it.
const Latch = struct {
    value: u8 = 0,

    fn write(context: *anyopaque, byte: u8) void {
        const self: *Latch = @ptrCast(@alignCast(context));
        self.value = byte;
    }

    fn read(context: *anyopaque, into: []u8) usize {
        const self: *Latch = @ptrCast(@alignCast(context));
        if (into.len == 0) return 0;
        into[0] = self.value;
        return 1;
    }

    fn stop(_: *anyopaque) void {}

    fn create(allocator: std.mem.Allocator) Error!*anyopaque {
        const self = try allocator.create(Latch);
        self.* = .{};
        return self;
    }

    fn bind(state: *anyopaque, at: endpoint.Endpoint) Device {
        const device: riic_bus.Device = .{
            .address = at.i2c.address,
            .context = state,
            .writeFn = write,
            .readFn = read,
            .stopFn = stop,
        };
        return .{ .i2c = device };
    }

    fn destroy(allocator: std.mem.Allocator, state: *anyopaque) void {
        allocator.destroy(@as(*Latch, @ptrCast(@alignCast(state))));
    }
};

const models = [_]Model{
    .{ .name = "latch", .kind = .i2c, .createFn = Latch.create, .destroyFn = Latch.destroy, .bindFn = Latch.bind },
};
const parts: Catalog = .{ .models = &models };

test "a model is found by its name and nothing else" {
    try std.testing.expect(parts.find("latch") != null);
    try std.testing.expect(parts.find("latc") == null);
    try std.testing.expect(parts.find("") == null);
}

test "an unknown name or a wrong-kind endpoint makes nothing" {
    const allocator = std.testing.allocator;
    const uart = try endpoint.parse("uart:sci3");
    const i2c = try endpoint.parse("i2c:touch@0x37");
    try std.testing.expectError(error.WrongEndpoint, parts.make(allocator, "latch", uart));
    try std.testing.expectError(error.UnknownModel, parts.make(allocator, "gauge", i2c));
}

test "two instances of one model keep their own state and address" {
    const allocator = std.testing.allocator;
    const first = try parts.make(allocator, "latch", try endpoint.parse("i2c:touch@0x36"));
    defer Catalog.destroy(allocator, first);
    const second = try parts.make(allocator, "latch", try endpoint.parse("i2c:touch@0x37"));
    defer Catalog.destroy(allocator, second);

    try std.testing.expectEqual(@as(u7, 0x36), first.device.i2c.address);
    try std.testing.expectEqual(@as(u7, 0x37), second.device.i2c.address);
    first.device.i2c.write(0xA5);
    second.device.i2c.write(0x5A);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), first.device.i2c.read(&byte));
    try std.testing.expectEqual(@as(u8, 0xA5), byte[0]);
    _ = second.device.i2c.read(&byte);
    try std.testing.expectEqual(@as(u8, 0x5A), byte[0]);
}

test "an instance attaches to the RIIC registry like any compiled-in part" {
    const allocator = std.testing.allocator;
    const made = try parts.make(allocator, "latch", try endpoint.parse("i2c:riic@0x50"));
    defer Catalog.destroy(allocator, made);
    var registry: riic_bus.Registry = .{};
    try registry.attach(made.device.i2c);
    try std.testing.expect(registry.find(0x50) != null);
}

test "binding puts a model on state the caller holds" {
    var held: Latch = .{};
    const at = try endpoint.parse("i2c:riic@0x51");
    const device = try parts.bind("latch", &held, at);
    device.i2c.write(0x3C);
    try std.testing.expectEqual(@as(u8, 0x3C), held.value);
    try std.testing.expectEqual(@as(u7, 0x51), device.i2c.address);
    try std.testing.expectError(error.WrongEndpoint, parts.bind("latch", &held, try endpoint.parse("uart:sci0")));
    try std.testing.expectError(error.UnknownModel, parts.bind("gauge", &held, at));
}
