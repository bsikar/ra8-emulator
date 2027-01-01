//! Where a catalog model's device goes on this board, and the run's
//! `--attach` asks waiting to be plugged.
//!
//! The endpoint names the line; this file names the block behind it. I2C
//! goes to the Wire (the RIIC line or the touch line). SPI goes to an SPI_B
//! channel and UART to an SCI channel. Those two channel models carry one
//! device per channel, so a channel that already has something on it is
//! refused rather than replaced: SPI0 holds the e-ink panel, SCI0 the
//! microSD line and SCI7 the modem. The SPI select is kept on the endpoint,
//! but the channel has no per-select routing yet, so it does not change
//! which device answers. GPIO goes to the port block's pin table, one model
//! per pin.
const std = @import("std");

const Board = @import("board.zig").Board;
const button_mod = @import("ra8_components").button;
const catalog = @import("ra8_components").catalog;
const eink = @import("ra8_components").eink;
const endpoint = @import("ra8_components").endpoint;
const fault_spec = @import("ra8_components").fault.spec;
const parts = @import("ra8_components").parts;
const periph = @import("ra8_chip").periph.registry;
const profile = @import("profile.zig");
const ra8_chip = @import("ra8_chip");
const request = @import("ra8_components").request;

pub const Error = error{ ChannelTaken, NothingFitted, TooManyOwnedParts, UnsupportedBus };

pub const Owned = struct { instance: catalog.Instance, at: endpoint.Endpoint };

/// The `--attach` asks, kept from before the board is wired until wiring
/// plugs them after the fitted parts. Instances come from `arena`.
pub const Asks = struct {
    asked: [request.max + profile.max_fits]request.Request = undefined,
    count: usize = 0,
    arena: ?std.mem.Allocator = null,
    attached_eink: ?*eink.Panel = null,
    /// Actual factory allocations, independent of current slots and ask names.
    owned: [request.max + profile.max_fits]Owned = undefined,
    owned_count: usize = 0,

    /// `asks` is at most `request.max` long, as the command line allows.
    pub fn keep(self: *Asks, arena: std.mem.Allocator, asks: []const request.Request) void {
        @memcpy(self.asked[0..asks.len], asks);
        self.count = asks.len;
        self.arena = arena;
    }

    /// True when the kept asks hold attachment state a plain snapshot cannot
    /// carry (RA8EMU-1185): an owned catalog instance or a fault wrapper
    /// lives in the arena, so only the owner's typed graph carries it. A
    /// board-native fit and the c6 companion (its state is `board.c6`) ride
    /// the board sections, so they let a plain save through.
    pub fn needsOwner(self: *const Asks) bool {
        if (self.owned_count != 0) return true;
        for (self.asked[0..self.count]) |asked| {
            if (asked.fault != null) return true;
        }
        return false;
    }
};

/// Make and plug every kept ask. A clash prints which ask caused it.
pub fn all(board: *Board) !void {
    const arena = board.asks.arena orelse return;
    for (board.asks.asked[0..board.asks.count]) |wanted| {
        try applyAsk(board, arena, wanted);
    }
}

fn applyAsk(board: *Board, arena: std.mem.Allocator, wanted: request.Request) !void {
    if (wanted.name.len == 0) {
        fitted(board, arena, wanted) catch |err| {
            std.debug.print("--fault on a fitted part: not applied ({s})\n", .{@errorName(err)});
            return err;
        };
        return;
    }
    if (board.asks.owned_count == board.asks.owned.len) return Error.TooManyOwnedParts;
    const made = try makeInstance(board, arena, wanted);
    const device = faulted(board, arena, made.device, wanted) catch |err| {
        std.debug.print("--fault {s}: not applied ({s})\n", .{ wanted.name, @errorName(err) });
        return err;
    };
    one(board, device, wanted.at) catch |err| {
        std.debug.print("--attach {s}: nothing put on the line ({s})\n", .{ wanted.name, @errorName(err) });
        return err;
    };
    recordAttached(board, made, wanted);
}

fn makeInstance(board: *Board, arena: std.mem.Allocator, wanted: request.Request) !catalog.Instance {
    if (!std.mem.eql(u8, wanted.name, parts.c6_name)) return parts.all.make(arena, wanted.name, wanted.at);
    if (wanted.at != .uart or wanted.at.uart.channel != 2) return catalog.Error.WrongEndpoint;
    return .{
        .model = parts.all.find(parts.c6_name).?,
        .device = try parts.all.bind(parts.c6_name, &board.c6, wanted.at),
        .state = &board.c6,
    };
}

fn recordAttached(board: *Board, made: catalog.Instance, wanted: request.Request) void {
    if (made.state != @as(*anyopaque, &board.c6)) {
        board.asks.owned[board.asks.owned_count] = .{ .instance = made, .at = wanted.at };
        board.asks.owned_count += 1;
    }
    if (std.mem.eql(u8, wanted.name, parts.panel_name)) {
        const panel: *eink.Panel = @ptrCast(@alignCast(made.state));
        if (wanted.geometry) |geometry| panel.planes.resize(geometry);
        board.asks.attached_eink = panel;
    }
}

/// The device as `--fault` asked it to misbehave, timed on the run's clock.
/// bus_low leaves the part alone and holds its I2C line low instead.
fn faulted(board: *Board, arena: std.mem.Allocator, device: catalog.Device, wanted: request.Request) !catalog.Device {
    const mode = wanted.fault orelse return device;
    const out = try fault_spec.apply(arena, device, mode, &board.time.base);
    if (mode == .bus_low) {
        if (wanted.at != .i2c) return catalog.Error.WrongEndpoint;
        (try i2cRegistryFor(board, wanted.at.i2c.line)).hold(true);
    }
    return out;
}

fn i2cRegistryFor(board: *Board, line: endpoint.Line) !*@TypeOf(board.wire.controller.devices) {
    if (board.desc().memory.resolvedPeripherals() == .ra4t1) {
        return &board.ra4t1.i3c.devices;
    }
    return switch (line) {
        .riic => &board.wire.controller.devices,
        .touch => &board.wire.touchline.devices,
    };
}

/// `--fault @ENDPOINT=MODE`: the part the board fitted at that I2C address
/// is wrapped where it sits in its line's registry (RA8EMU-536).
pub fn fitted(board: *Board, arena: std.mem.Allocator, wanted: request.Request) !void {
    if (wanted.at != .i2c) return catalog.Error.WrongEndpoint;
    const mode = wanted.fault orelse return;
    const registry = try i2cRegistryFor(board, wanted.at.i2c.line);
    const found = registry.find(wanted.at.i2c.address) orelse return Error.NothingFitted;
    const out = try fault_spec.apply(arena, .{ .i2c = found.* }, mode, &board.time.base);
    if (mode == .bus_low) return registry.hold(true);
    found.* = out.i2c;
}

fn oneRa4t1(board: *Board, device: catalog.Device, at: endpoint.Endpoint) !void {
    switch (device) {
        .i2c => |part| {
            if (at != .i2c) return catalog.Error.WrongEndpoint;
            try board.ra4t1.i3c.attachDevice(part);
        },
        .spi => |part| {
            if (at != .spi or at.spi.channel >= board.ra4t1.spi.channels.len) return catalog.Error.WrongEndpoint;
            const unit = &board.ra4t1.spi.channels[at.spi.channel];
            if (unit.device != null) return Error.ChannelTaken;
            board.ra4t1.spi.attachDevice(@intCast(at.spi.channel), part);
        },
        .uart, .gpio => return Error.UnsupportedBus,
    }
}

/// Put one device on the line its endpoint names.
pub fn one(board: *Board, device: catalog.Device, at: endpoint.Endpoint) !void {
    if (board.desc().memory.resolvedPeripherals() == .ra4t1) return oneRa4t1(board, device, at);
    switch (device) {
        .i2c => try board.wire.plug(device, at),
        .spi => |part| {
            if (at != .spi or at.spi.channel >= board.spi.channels.len) return catalog.Error.WrongEndpoint;
            const unit = &board.spi.channels[at.spi.channel];
            if (unit.device != null) return Error.ChannelTaken;
            board.spi.attachDevice(at.spi.channel, part);
        },
        .uart => |part| {
            if (at != .uart or at.uart.channel >= board.serial.channels.len) return catalog.Error.WrongEndpoint;
            const unit = &board.serial.channels[at.uart.channel];
            if (unit.device != null) return Error.ChannelTaken;
            part.connect(&board.pins);
            board.serial.attachDevice(at.uart.channel, part);
        },
        .gpio => |part| {
            if (at != .gpio) return catalog.Error.WrongEndpoint;
            try board.pins.wired.attach(&board.pins, at.gpio.port, at.gpio.pin, part);
        },
    }
}

fn testMake(arena: std.mem.Allocator, spec: []const u8) !struct { catalog.Instance, endpoint.Endpoint } {
    const ask = try request.parse(spec);
    return .{ try parts.all.make(arena, ask.name, ask.at), ask.at };
}

test "an SPI model on spi1 exchanges frames through the channel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const made, const at = try testMake(arena.allocator(), "eink@spi:spi1@ssl0");
    try one(&board, made.device, at);
    const line = board.spi.channels[1].device orelse return error.NotPlugged;
    const panel: *eink.Panel = @ptrCast(@alignCast(made.state));
    try std.testing.expectEqual(panel.exchange(0x00), line.exchange(0x00));
    try std.testing.expect(board.spi.channels[0].device == null);
}

test "a UART model on sci3 answers what the channel sends it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const made, const at = try testMake(arena.allocator(), "modem@uart:sci3");
    try one(&board, made.device, at);
    const line = board.serial.channels[3].device orelse return error.NotPlugged;
    try std.testing.expectEqual(@as(usize, 0), line.feed('A').len);
    try std.testing.expectEqual(@as(usize, 0), line.feed('T').len);
    try std.testing.expectEqualStrings("\r\nOK\r\n", line.feed('\r'));
}

test "a channel that already has a device is refused, not replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const first, const at = try testMake(arena.allocator(), "modem@uart:sci5");
    try one(&board, first.device, at);
    const second, _ = try testMake(arena.allocator(), "modem@uart:sci5");
    try std.testing.expectError(error.ChannelTaken, one(&board, second.device, at));
    const kept = board.serial.channels[5].device orelse return error.NotPlugged;
    try std.testing.expectEqual(first.state, kept.context);
}

test "the kept asks are plugged on their lines, I2C included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const asks = [_]request.Request{
        try request.parse("max17048@i2c:riic@0x37"),
        try request.parse("eink@spi:spi1@ssl2"),
        try request.parse("modem@uart:sci4"),
    };
    board.asks.keep(arena.allocator(), &asks);
    try all(&board);
    try std.testing.expect(board.wire.controller.devices.find(0x37) != null);
    try std.testing.expect(board.spi.channels[1].device != null);
    try std.testing.expect(board.asks.attached_eink != null);
    try std.testing.expectEqual(
        board.spi.channels[1].device.?.context,
        @as(*anyopaque, @ptrCast(board.asks.attached_eink.?)),
    );
    try std.testing.expect(board.serial.channels[4].device != null);
    try std.testing.expectEqual(@as(usize, 3), board.asks.owned_count);
    try std.testing.expectEqualDeep(asks[1].at, board.asks.owned[1].at);
    try std.testing.expect(board.asks.owned[1].instance.state == board.spi.channels[1].device.?.context);
}

test "an ask that lands on a fitted Click part is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    board.wire.click = true;
    try board.wire.attach(&bus);
    board.asks.keep(arena.allocator(), &.{try request.parse("max17048@i2c:touch@0x36")});
    try std.testing.expectError(error.AddressTaken, all(&board));
}

test "a button on a GPIO pin drives what the firmware reads there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const made, const at = try testMake(arena.allocator(), "button@gpio:P106");
    try one(&board, made.device, at);
    const button: *button_mod.Button = @ptrCast(@alignCast(made.state));
    try std.testing.expect(board.pins.pinLevel(1, 6));
    button.press();
    try std.testing.expect(!board.pins.pinLevel(1, 6));
    const again, _ = try testMake(arena.allocator(), "led@gpio:P106");
    try std.testing.expectError(error.PinTaken, one(&board, again.device, at));
}

test "a model that does not fit the endpoint kind is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ask = try request.parse("led@uart:sci3");
    try std.testing.expectError(error.WrongEndpoint, parts.all.make(arena.allocator(), ask.name, ask.at));
}

test "a fault on a fitted part wraps it where it sits, and NACKs when disconnected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try board.wire.attach(&bus);
    const registry = &board.wire.touchline.devices;
    try std.testing.expect(registry.answering(0x5D) != null);
    const ask = try fault_spec.parse("@i2c:touch@0x5D=disconnected");
    var wanted = ask.target;
    wanted.fault = ask.mode;
    try fitted(&board, arena.allocator(), wanted);
    try std.testing.expect(registry.find(0x5D) != null);
    try std.testing.expect(registry.answering(0x5D) == null);
}

test "a fault on an empty endpoint has nothing fitted to wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try board.wire.attach(&bus);
    const ask = try fault_spec.parse("@i2c:riic@0x37=nack:2");
    var wanted = ask.target;
    wanted.fault = ask.mode;
    try std.testing.expectError(Error.NothingFitted, fitted(&board, arena.allocator(), wanted));
}

test "plug.one refuses out-of-range UART channel instead of panicking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const made, _ = try testMake(arena.allocator(), "modem@uart:sci4");
    const bad_at: endpoint.Endpoint = .{ .uart = .{ .channel = 10 } };
    try std.testing.expectError(catalog.Error.WrongEndpoint, one(&board, made.device, bad_at));
}

test "plug.one routes FPB-RA4T1 SPI/I3C to board.ra4t1 and rejects unsupported buses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var board = Board.init(std.testing.allocator);
    board.machine = &ra8_chip.core.machine.catalog.ra4t1;
    defer board.deinit();

    const spi_made, const spi_at = try testMake(arena.allocator(), "eink@spi:spi1@ssl0");
    try one(&board, spi_made.device, spi_at);
    try std.testing.expect(board.ra4t1.spi.channels[1].device != null);
    try std.testing.expect(board.spi.channels[1].device == null);

    const uart_made, const uart_at = try testMake(arena.allocator(), "modem@uart:sci0");
    try std.testing.expectError(Error.UnsupportedBus, one(&board, uart_made.device, uart_at));
}
