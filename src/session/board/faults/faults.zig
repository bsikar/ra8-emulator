//! The session's fault hook for parts on this board's I2C lines (RA8EMU-520).
//!
//! The first set on a part wraps it where it sits in its line's registry, in
//! a fault.I2c on the run's clock. Every later set or clear only changes that
//! same wrapper's mode, so setting and clearing mid-run never stacks
//! wrappers; a cleared part passes straight through. bus_low is a fact about
//! the line, not the part: setting it holds the line low, and clearing any
//! part on that line lets it go. SPI and UART channels go through
//! session_faults_lines.zig.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const endpoint = @import("ra8_components").endpoint;
const fault = @import("ra8_components").fault;
const fault_lines = @import("ra8_components").fault.lines;
const fault_spec = @import("ra8_components").fault.spec;
const lines = @import("lines.zig");
const riic_bus = @import("ra8_chip").periph.riic.bus;
const sci = @import("ra8_chip").periph.sci;
const sci_device = @import("ra8_chip").periph.sci.device;
const spi = @import("ra8_chip").periph.spi;
const test_api = @import("../../api.zig");
const test_ra8_board = @import("ra8_board");
const test_ra8_chip = @import("ra8_chip");
const test_ra8_components = @import("ra8_components");

pub const Error = error{ WrongEndpoint, NothingFitted, TooManyFaults } || lines.Error;

/// Parts that can carry a session fault at once: every slot across all I2C lines.
pub const max_wrapped: usize = endpoint.line_count * riic_bus.max_devices;

pub const Faults = struct {
    board: *Board,
    arena: std.mem.Allocator,
    wrapped: [max_wrapped]?*fault.I2c = @splat(null),
    spi_parts: lines.Wrappers(fault_lines.Spi, spi.Device, spi.channel_count) = .{},
    uart_parts: lines.Wrappers(fault_lines.Uart, sci_device.Device, sci.channels) = .{},

    pub fn init(board: *Board, arena: std.mem.Allocator) Faults {
        return .{ .board = board, .arena = arena };
    }

    /// Put the part on `at` into `mode`, or back to itself when null.
    pub fn set(self: *Faults, at: endpoint.Endpoint, mode: ?fault_spec.Mode) Error!void {
        switch (at) {
            .i2c => try self.setI2c(at, mode),
            .spi => |where| try self.setSpi(where.channel, where.select, mode),
            .uart => |where| {
                const slot = &self.board.serial.channels[where.channel].device;
                try self.uart_parts.set(self.arena, where.channel, slot, try lines.lineMode(mode));
            },
            .gpio => return Error.WrongEndpoint,
        }
    }

    fn setSpi(self: *Faults, channel: usize, select: u2, mode: ?fault_spec.Mode) Error!void {
        const unit = &self.board.spi.channels[channel];
        const slot = if (unit.devices[select] != null) &unit.devices[select] else &unit.device;
        const before = slot.*;
        try self.spi_parts.set(self.arena, channel, slot, try lines.lineMode(mode));
        if (unit.device) |dev| {
            if (before != null and dev.context == before.?.context) unit.device = slot.*;
        }
        if (select == 0 and unit.devices[0] == null) unit.devices[0] = unit.device;
    }

    fn setI2c(self: *Faults, at: endpoint.Endpoint, mode: ?fault_spec.Mode) Error!void {
        const registry = self.line(at.i2c.line);
        const found = registry.find(at.i2c.address) orelse return Error.NothingFitted;
        const wanted = mode orelse {
            registry.hold(false);
            if (self.wrapperOf(found)) |wrapper| wrapper.set(.none);
            return;
        };
        if (wanted == .bus_low) return registry.hold(true);
        const wrapper = try self.wrap(found);
        wrapper.set(fault_spec.i2cMode(wanted));
    }

    fn line(self: *Faults, which: endpoint.Line) *riic_bus.Registry {
        return switch (which) {
            .riic => &self.board.wire.controller.devices,
            .riic0 => &self.board.wire.controller.channel_devices[0],
            .riic1 => &self.board.wire.controller.channel_devices[1],
            .riic2 => &self.board.wire.controller.channel_devices[2],
            .touch => &self.board.wire.touchline.devices,
        };
    }

    /// The wrapper this hook already put around `slot`, if any.
    fn wrapperOf(self: *Faults, slot: *riic_bus.Device) ?*fault.I2c {
        for (self.wrapped) |entry| {
            const wrapper = entry orelse continue;
            if (slot.context == @as(*anyopaque, wrapper)) return wrapper;
        }
        return null;
    }

    fn wrap(self: *Faults, slot: *riic_bus.Device) Error!*fault.I2c {
        if (self.wrapperOf(slot)) |wrapper| return wrapper;
        for (&self.wrapped) |*entry| {
            if (entry.* != null) continue;
            const wrapper = try self.arena.create(fault.I2c);
            wrapper.* = fault.I2c.timed(slot.*, &self.board.time.base);
            slot.* = wrapper.device();
            entry.* = wrapper;
            return wrapper;
        }
        return Error.TooManyFaults;
    }
};

const test_self = @This();

const test_Board = test_ra8_board.board.Board;
const plug = test_Board.plug;
const model = test_ra8_components.model;
const api = test_api;
const session_faults = test_self;

const test_spec = "max17048@i2c:riic@0x37";

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    board: test_Board,
    faults: session_faults.Faults = undefined,
    session: api.Session = .{ .live = undefined },
    at: model.endpoint.Endpoint = undefined,
    subscription: usize = undefined,

    fn setUp(self: *Rig) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.board = test_Board.init(std.testing.allocator);
        const ask = try model.request.parse(test_spec);
        const made = try model.parts.all.make(self.arena.allocator(), ask.name, ask.at);
        try plug.one(&self.board, made.device, ask.at);
        self.at = ask.at;
        self.faults = session_faults.Faults.init(&self.board, self.arena.allocator());
        self.session.attachFaults(&self.faults);
        self.subscription = try self.session.subscribe();
    }

    fn tearDown(self: *Rig) void {
        self.board.deinit();
        self.arena.deinit();
    }

    fn registry(self: *Rig) *test_ra8_chip.periph.riic.bus.Registry {
        return &self.board.wire.controller.devices;
    }

    fn part(self: *Rig) test_ra8_chip.periph.riic.bus.Device {
        return self.registry().find(0x37).?.*;
    }

    fn readByte(self: *Rig) u8 {
        const device = self.part();
        device.write(0x08); // VERSION register
        var into = [_]u8{0};
        _ = device.read(&into);
        device.stop();
        return into[0];
    }

    fn set(self: *Rig, mode: api.FaultMode) !void {
        try self.session.setFault(.cpu0, self.at, mode);
    }

    fn clear(self: *Rig) !void {
        try self.session.clearFault(.cpu0, self.at);
    }
};

test "disconnected refuses the address phase, and clearing brings it back" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try std.testing.expect(rig.part().acks());
    try rig.set(.disconnected);
    try std.testing.expect(!rig.part().acks());
    try rig.clear();
    try std.testing.expect(rig.part().acks());
    var events: [2]api.Event = undefined;
    const got = rig.session.pollEvents(rig.subscription, &events).?;
    try std.testing.expectEqual(@as(usize, 2), got.count);
    try std.testing.expectEqual(api.Event.Kind.fault_set, events[0].kind);
    try std.testing.expectEqual(api.Event.Kind.fault_cleared, events[1].kind);
}

test "stuck and garbage rewrite reads; clearing restores the part's own byte" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    const own = rig.readByte();
    try rig.set(.{ .stuck = 0xA5 });
    try std.testing.expectEqual(@as(u8, 0xA5), rig.readByte());
    try rig.set(.{ .garbage = 7 });
    const first = rig.readByte();
    try rig.set(.{ .garbage = 7 });
    try std.testing.expectEqual(first, rig.readByte()); // seeded: repeats
    try rig.clear();
    try std.testing.expectEqual(own, rig.readByte());
}

test "nack every second phase, then cleared" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.set(.{ .nack_every = 2 });
    var refused: u32 = 0;
    for (0..4) |_| {
        if (!rig.part().acks()) refused += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), refused);
    try rig.clear();
    for (0..4) |_| {
        try std.testing.expect(rig.part().acks());
    }
}

test "slow is busy after a write until virtual time passes" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.set(.{ .slow_ns = 1000 });
    const device = rig.part();
    _ = device.acks();
    device.write(0x06);
    device.write(0x00);
    device.stop();
    try std.testing.expect(!rig.part().acks());
    try rig.clear();
    try std.testing.expect(rig.part().acks());
}

test "stretch holds the clock, and clearing ends it" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.set(.{ .stretch_ns = 500 });
    try std.testing.expectEqual(@as(u64, 500), rig.part().stretch());
    try rig.clear();
    try std.testing.expectEqual(@as(u64, 0), rig.part().stretch());
}

test "bus_low holds the line; clearing releases it; set/clear never stacks wrappers" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.set(.bus_low);
    try std.testing.expect(rig.registry().held_low);
    try rig.clear();
    try std.testing.expect(!rig.registry().held_low);
    try rig.set(.disconnected);
    const wrapped = rig.part().context;
    try rig.set(.{ .stuck = 1 });
    try rig.clear();
    try std.testing.expectEqual(wrapped, rig.part().context);
}

test "no hook, a GPIO endpoint and an empty address are refused" {
    var bare: api.Session = .{ .live = undefined };
    const at = (try model.request.parse(test_spec)).at;
    try std.testing.expectError(api.Error.NoFaults, bare.setFault(.cpu0, at, .disconnected));
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    const pin: model.endpoint.Endpoint = .{ .gpio = .{ .port = 0, .pin = 0 } };
    try std.testing.expectError(session_faults.Error.WrongEndpoint, rig.session.setFault(.cpu0, pin, .disconnected));
    const empty = (try model.request.parse("max17048@i2c:riic@0x50")).at;
    try std.testing.expectError(session_faults.Error.NothingFitted, rig.session.setFault(.cpu0, empty, .disconnected));
}

test {
    _ = lines;
}
