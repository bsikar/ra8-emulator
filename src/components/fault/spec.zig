//! One `--fault NAME@ENDPOINT=MODE` ask, and putting a made device into it
//! (RA8EMU-518).
//!
//! The split is at the last '=': an endpoint carries ':' and '@' of its own
//! (`i2c:riic@0x37`) and so does a mode's argument (`stuck:0xA5`), so '=' is
//! the one place the two halves can meet. The left half is an `--attach`
//! ask and goes through that parser, so a typo fails the same way.
//!
//! `@ENDPOINT=MODE` with no name is the part the board fitted at that I2C
//! endpoint (RA8EMU-536), so a stock image's own I2C path can be faulted.
//!
//! Modes: disconnected, nack:N, stuck:0xHH, garbage:SEED, slow:NS,
//! stretch:NS, bus_low.
//! A mode that does not fit the device's bus is refused here, before the
//! run starts, rather than quietly doing nothing.
const std = @import("std");

const catalog = @import("../catalog.zig");
const endpoint = @import("../endpoint.zig");
const fault = @import("fault.zig");
const fault_lines = @import("lines.zig");
const gpio = @import("ra8_chip").periph.gpio;
const gpio_pins = @import("ra8_chip").periph.gpio.pins;
const parts = @import("../parts.zig");
const request = @import("../request.zig");
const timebase = @import("ra8_chip").periph.timebase;

pub const Mode = union(enum) {
    disconnected,
    nack_every: u32,
    stuck: u8,
    garbage: u32,
    slow_ns: u64,
    stretch_ns: u64,
    /// Holds the shared I2C bus low rather than wrapping the part.
    bus_low,
};

pub const Fault = struct {
    target: request.Request,
    mode: Mode,
};

pub const Error = error{ NoMode, UnknownMode, BadArgument, WrongBus, NoSuchAttach } ||
    request.Error || std.mem.Allocator.Error;

pub fn parse(text: []const u8) Error!Fault {
    const split = std.mem.lastIndexOfScalar(u8, text, '=') orelse return Error.NoMode;
    return .{
        .target = try target(text[0..split]),
        .mode = try parseMode(text[split + 1 ..]),
    };
}

/// A named `--attach` ask, or `@ENDPOINT` for the fitted part there. Fitted
/// parts are only reachable on the I2C lines' registries.
fn target(text: []const u8) Error!request.Request {
    if (text.len == 0 or text[0] != '@') return request.parse(text);
    const at = try endpoint.parse(text[1..]);
    if (at != .i2c) return Error.WrongBus;
    return .{ .name = "", .at = at };
}

/// Put a fault on the `--attach` ask it names, same model at the same
/// endpoint. The ask has to come first; a later fault replaces an earlier.
pub fn place(asks: []request.Request, wanted: Fault) Error!void {
    for (asks) |*ask| {
        if (!std.mem.eql(u8, ask.name, wanted.target.name)) continue;
        if (!std.meta.eql(ask.at, wanted.target.at)) continue;
        ask.fault = wanted.mode;
        return;
    }
    return Error.NoSuchAttach;
}

pub fn parseMode(text: []const u8) Error!Mode {
    if (text.len == 0) return Error.NoMode;
    const colon = std.mem.indexOfScalar(u8, text, ':');
    const word = text[0 .. colon orelse text.len];
    const arg: ?[]const u8 = if (colon) |at| text[at + 1 ..] else null;
    if (std.mem.eql(u8, word, "disconnected")) return bare(arg, .disconnected);
    if (std.mem.eql(u8, word, "bus_low")) return bare(arg, .bus_low);
    if (std.mem.eql(u8, word, "nack")) {
        // A period of zero would never NACK: a typo, not a mode.
        const every = try number(u32, arg);
        return if (every == 0) Error.BadArgument else .{ .nack_every = every };
    }
    if (std.mem.eql(u8, word, "stuck_low")) return bare(arg, .{ .stuck = 0 });
    if (std.mem.eql(u8, word, "stuck_high")) return bare(arg, .{ .stuck = 1 });
    if (std.mem.eql(u8, word, "stuck")) return .{ .stuck = try number(u8, arg) };
    if (std.mem.eql(u8, word, "garbage")) return .{ .garbage = try number(u32, arg) };
    if (std.mem.eql(u8, word, "slow")) return .{ .slow_ns = try number(u64, arg) };
    if (std.mem.eql(u8, word, "stretch")) return .{ .stretch_ns = try number(u64, arg) };
    return Error.UnknownMode;
}

fn bare(arg: ?[]const u8, mode: Mode) Error!Mode {
    if (arg != null) return Error.BadArgument;
    return mode;
}

/// A mode's argument: required, and 0x/0b/0o prefixes are taken.
fn number(comptime T: type, arg: ?[]const u8) Error!T {
    const text = arg orelse return Error.BadArgument;
    return std.fmt.parseInt(T, text, 0) catch Error.BadArgument;
}

/// Whether `mode` is something a device on this bus can do. bus_low is an
/// I2C bus fact the caller applies to the bus, not to the part.
pub fn fits(mode: Mode, device: catalog.Device) bool {
    return switch (device) {
        .i2c => true,
        .spi, .uart => switch (mode) {
            .disconnected, .stuck, .garbage => true,
            else => false,
        },
        .gpio => mode == .stuck,
    };
}

/// Wrap a made device in its fault. The wrapper comes from `arena` and
/// lives as long as the run. bus_low has nothing to wrap, so the device
/// goes back as it was and the caller holds the bus.
pub fn apply(
    arena: std.mem.Allocator,
    device: catalog.Device,
    mode: Mode,
    clock: *const timebase.TimeBase,
) Error!catalog.Device {
    if (!fits(mode, device)) return Error.WrongBus;
    if (mode == .bus_low) return device;
    return switch (device) {
        .i2c => |inner| blk: {
            const wrapper = try arena.create(fault.I2c);
            wrapper.* = fault.I2c.timed(inner, clock);
            wrapper.set(i2cMode(mode));
            break :blk .{ .i2c = wrapper.device() };
        },
        .spi => |inner| blk: {
            const wrapper = try arena.create(fault_lines.Spi);
            wrapper.* = fault_lines.Spi.wrap(inner);
            wrapper.set(lineMode(mode));
            break :blk .{ .spi = wrapper.device() };
        },
        .uart => |inner| blk: {
            const wrapper = try arena.create(fault_lines.Uart);
            wrapper.* = fault_lines.Uart.wrap(inner);
            wrapper.set(lineMode(mode));
            break :blk .{ .uart = wrapper.device() };
        },
        .gpio => |inner| blk: {
            const wrapper = try arena.create(Gpio);
            wrapper.* = Gpio.wrap(inner, mode.stuck != 0);
            break :blk .{ .gpio = wrapper.device() };
        },
    };
}

/// The I2C wrapper's mode for a `--fault` mode; bus_low is the line's, so
/// the part itself behaves.
pub fn i2cMode(mode: Mode) fault.Mode {
    return switch (mode) {
        .disconnected => .disconnected,
        .nack_every => |n| .{ .nack_every = n },
        .stuck => |v| .{ .stuck = v },
        .garbage => |s| .{ .garbage = s },
        .slow_ns => |ns| .{ .slow_ns = ns },
        .stretch_ns => |ns| .{ .stretch_ns = ns },
        .bus_low => .none,
    };
}

fn lineMode(mode: Mode) fault_lines.LineMode {
    return switch (mode) {
        .disconnected => .disconnected,
        .stuck => |v| .{ .stuck = v },
        .garbage => |s| .{ .garbage = s },
        else => .none,
    };
}

/// GPIO pin fault wrapper forcing a pin stuck-high or stuck-low.
pub const Gpio = struct {
    inner: gpio_pins.Device,
    level: bool,
    link: ?gpio_pins.Link = null,

    pub fn wrap(inner: gpio_pins.Device, high: bool) Gpio {
        return .{ .inner = inner, .level = high };
    }

    pub fn device(self: *Gpio) gpio_pins.Device {
        return .{ .context = self, .connectFn = connect, .heardFn = heard };
    }

    fn connect(context: *anyopaque, link: gpio_pins.Link) void {
        const self: *Gpio = @ptrCast(@alignCast(context));
        self.link = link;
        self.inner.connectFn(self.inner.context, link);
        link.drive(self.level);
        self.inner.heardFn(self.inner.context, self.level);
    }

    fn heard(context: *anyopaque, _: bool) void {
        const self: *Gpio = @ptrCast(@alignCast(context));
        if (self.link) |link| link.drive(self.level);
        self.inner.heardFn(self.inner.context, self.level);
    }
};

test "a fault splits at the last '=' and keeps the endpoint whole" {
    const ask = try parse("max17048@i2c:riic@0x37=nack:3");
    try std.testing.expectEqualStrings("max17048", ask.target.name);
    try std.testing.expectEqual(@as(u32, 3), ask.mode.nack_every);
    const line = try parse("modem@uart:sci3=stuck:0xA5");
    try std.testing.expectEqual(@as(u8, 0xA5), line.mode.stuck);
}

test "every mode parses, with its argument where it has one" {
    try std.testing.expect(try parseMode("disconnected") == .disconnected);
    try std.testing.expect(try parseMode("bus_low") == .bus_low);
    try std.testing.expectEqual(@as(u32, 7), (try parseMode("garbage:7")).garbage);
    try std.testing.expectEqual(@as(u64, 5000), (try parseMode("slow:5000")).slow_ns);
}

test "a bad fault is refused, and says why" {
    try std.testing.expectError(Error.NoMode, parse("max17048@i2c:riic@0x37"));
    try std.testing.expectError(Error.NoMode, parse("max17048@i2c:riic@0x37="));
    try std.testing.expectError(Error.UnknownMode, parseMode("melt"));
    try std.testing.expectError(Error.BadArgument, parseMode("nack:0"));
    try std.testing.expectError(Error.BadArgument, parseMode("stuck:0x100"));
    try std.testing.expectError(Error.BadArgument, parseMode("slow"));
    try std.testing.expectError(Error.BadArgument, parseMode("disconnected:1"));
    try std.testing.expectError(Error.UnknownModel, parse("nope@i2c:riic@0x37=disconnected"));
}

test "a disconnected I2C model stops acknowledging once applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock = timebase.TimeBase{};
    const made = try parts.all.make(arena.allocator(), "max17048", try endpoint.parse("i2c:riic@0x37"));
    try std.testing.expect(made.device.i2c.acks());
    const faulty = try apply(arena.allocator(), made.device, .disconnected, &clock);
    try std.testing.expect(!faulty.i2c.acks());
}

test "a mode that does not fit the bus is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock = timebase.TimeBase{};
    const modem = try parts.all.make(arena.allocator(), "modem", try endpoint.parse("uart:sci3"));
    try std.testing.expectError(Error.WrongBus, apply(arena.allocator(), modem.device, .{ .nack_every = 2 }, &clock));
    try std.testing.expectError(Error.WrongBus, apply(arena.allocator(), modem.device, .bus_low, &clock));
    const button = try parts.all.make(arena.allocator(), "button", try endpoint.parse("gpio:P006"));
    try std.testing.expectError(Error.WrongBus, apply(arena.allocator(), button.device, .disconnected, &clock));
}

test "a stuck UART model answers with the stuck byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock = timebase.TimeBase{};
    const made = try parts.all.make(arena.allocator(), "modem", try endpoint.parse("uart:sci3"));
    const faulty = try apply(arena.allocator(), made.device, .{ .stuck = '#' }, &clock);
    _ = faulty.uart.feed('A');
    _ = faulty.uart.feed('T');
    try std.testing.expectEqualStrings("######", faulty.uart.feed('\r'));
}

test "bus_low leaves an I2C part as it was, for the caller to hold the bus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock = timebase.TimeBase{};
    const made = try parts.all.make(arena.allocator(), "max17048", try endpoint.parse("i2c:riic@0x37"));
    const same = try apply(arena.allocator(), made.device, .bus_low, &clock);
    try std.testing.expectEqual(made.device.i2c.context, same.i2c.context);
}

test "a fault lands on the --attach ask that names the same part" {
    var asks = [_]request.Request{
        try request.parse("max17048@i2c:riic@0x37"),
        try request.parse("modem@uart:sci3"),
    };
    try place(&asks, try parse("modem@uart:sci3=garbage:9"));
    try std.testing.expect(asks[0].fault == null);
    try std.testing.expectEqual(@as(u32, 9), asks[1].fault.?.garbage);
}

test "a fault with no matching --attach is refused" {
    var asks = [_]request.Request{try request.parse("max17048@i2c:riic@0x37")};
    try std.testing.expectError(Error.NoSuchAttach, place(&asks, try parse("max17048@i2c:riic@0x36=disconnected")));
    try std.testing.expectError(
        Error.NoSuchAttach,
        place(asks[0..0], try parse("max17048@i2c:riic@0x37=disconnected")),
    );
}

test "stretch parses and wraps an I2C part that stretches" {
    try std.testing.expectEqual(@as(u64, 900), (try parseMode("stretch:900")).stretch_ns);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock = timebase.TimeBase{};
    const made = try parts.all.make(arena.allocator(), "max17048", try endpoint.parse("i2c:riic@0x37"));
    const faulty = try apply(arena.allocator(), made.device, .{ .stretch_ns = 900 }, &clock);
    try std.testing.expectEqual(@as(u64, 900), faulty.i2c.stretch());
}

test "a fault with no model name targets the part fitted at that I2C endpoint" {
    const ask = try parse("@i2c:touch@0x5D=disconnected");
    try std.testing.expectEqualStrings("", ask.target.name);
    try std.testing.expectEqual(@as(u7, 0x5D), ask.target.at.i2c.address);
    try std.testing.expect(ask.target.at.i2c.line == .touch);
    try std.testing.expect(ask.mode == .disconnected);
    try std.testing.expectError(Error.WrongBus, parse("@uart:sci3=disconnected"));
}

test "GPIO stuck_high and stuck_low parse and force pin level" {
    try std.testing.expectEqual(@as(u8, 0), (try parseMode("stuck_low")).stuck);
    try std.testing.expectEqual(@as(u8, 1), (try parseMode("stuck_high")).stuck);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock = timebase.TimeBase{};
    var pins = gpio.Gpio.init();
    const link: gpio_pins.Link = .{ .pins = &pins, .port = 0, .pin = 6 };

    const made_btn = try parts.all.make(arena.allocator(), "button", try endpoint.parse("gpio:P006"));
    const stuck_lo = try apply(arena.allocator(), made_btn.device, try parseMode("stuck_low"), &clock);
    stuck_lo.gpio.connectFn(stuck_lo.gpio.context, link);
    try std.testing.expect(!link.level());

    const made_led = try parts.all.make(arena.allocator(), "led", try endpoint.parse("gpio:P006"));
    const stuck_hi = try apply(arena.allocator(), made_led.device, try parseMode("stuck_high"), &clock);
    stuck_hi.gpio.connectFn(stuck_hi.gpio.context, link);
    try std.testing.expect(link.level());
}
