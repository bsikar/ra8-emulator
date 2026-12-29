//! Versioned board composition files: fitted devices, external memory and
//! front-panel parts (RA8EMU-1151).
const std = @import("std");

const chip_gpio = @import("ra8_chip").periph.gpio;
const chip_pfs = @import("ra8_chip").periph.pfs;
const external = @import("external/memory.zig");
const panels = @import("panels.zig");
const Part = @import("ra8_chip").core.part.Part;
const request = @import("ra8_components").request;
const touch_input = @import("ra8_components").touch_input;
const user_switch = @import("ra8_components").user_switch;

pub const max_fits: usize = 4;
pub const max_leds: usize = 8;
pub const max_switches: usize = 8;

/// The shipped board profiles.
pub const ek_ra8d2 = @embedFile("ek_ra8d2.board");
pub const ek_ra8p1 = @embedFile("boards/ek_ra8p1.board");
pub const fpb_ra8e1 = @embedFile("boards/fpb_ra8e1.board");
pub const fpb_ra4t1 = @embedFile("boards/fpb_ra4t1.board");

pub const Led = struct {
    port: u8,
    pin: u4,
    rgb565: u16,
    label: []const u8,
};

pub const Switch = struct {
    port: u8,
    pin: u4,
    label: []const u8,
};

pub const Profile = struct {
    fits: [max_fits]request.Request = undefined,
    count: usize = 0,
    memory: external.Config = .{},
    leds: [max_leds]Led = undefined,
    led_count: usize = 0,
    switches: [max_switches]Switch = undefined,
    switch_count: usize = 0,
    panel: ?panels.Panel = null,

    /// The LED entry for the chip's LED at `port`.`pin`, or null (RA8EMU-1151).
    pub fn ledAt(self: Profile, port: u8, pin: u4) ?Led {
        for (self.leds[0..self.led_count]) |led| if (led.port == port and led.pin == pin) return led;
        return null;
    }

    /// The switch entry for `port`.`pin`, or null (RA8EMU-1151).
    pub fn switchAt(self: Profile, port: u8, pin: u4) ?Switch {
        for (self.switches[0..self.switch_count]) |one| if (one.port == port and one.pin == pin) return one;
        return null;
    }

    /// Apply this profile's LED and switch declarations onto GPIO and touch/switch input.
    pub fn applyFrontPanel(self: Profile, pins: *chip_gpio.Gpio, touch_in: *touch_input.Input) void {
        if (self.led_count > 0) {
            var tracked: [max_leds]chip_gpio.TrackedLed = undefined;
            for (self.leds[0..self.led_count], 0..) |led, i| {
                tracked[i] = .{ .port = led.port, .pin = led.pin };
            }
            pins.configureLeds(tracked[0..self.led_count]);
        }
        if (self.switch_count > 0) {
            var sws: [max_switches]user_switch.Switch = undefined;
            for (self.switches[0..self.switch_count], 0..) |sw, i| {
                pins.pullUp(sw.port, sw.pin);
                const irq = chip_pfs.capabilities.get(sw.port, sw.pin).irq orelse 0;
                sws[i] = .{ .name = sw.label, .port = sw.port, .pin = sw.pin, .irq = irq };
            }
            touch_in.setSwitches(sws[0..self.switch_count]);
        }
    }
};

const Where = struct { port: u8, pin: u4 };

pub const Error = error{
    BadVersion,
    BadEntry,
    TooManyFits,
    BadMemory,
    DuplicateMemory,
    BadLed,
    BadSwitch,
    BadPanel,
    UntrackedLed,
    UntrackedSwitch,
    TooManyLeds,
    TooManySwitches,
} || request.Error || external.Error;

/// Parse `text` when supplied, or default to EK-RA8D2 only when `attach_ra8` is true.
pub fn resolveDefault(text: ?[]const u8, attach_ra8: bool) Error!Profile {
    return resolveForPart(text, .ra8d2, attach_ra8);
}

/// Parse `text` when supplied, or resolve the shipped board profile for `which`.
pub fn resolveForPart(text: ?[]const u8, which: Part, attach_ra8: bool) Error!Profile {
    if (text) |supplied| return parse(supplied);
    return switch (which) {
        .ra8d2 => if (attach_ra8) parse(ek_ra8d2) else .{},
        .ra8p1 => if (attach_ra8) parse(ek_ra8p1) else .{},
        .ra8e1 => parse(fpb_ra8e1),
        .ra4t1 => parse(fpb_ra4t1),
        .hx6538, .generic => .{},
    };
}

/// Read the stable version-1 profile. Memory and front-panel keys are
/// optional so existing profiles retain the generous defaults; unknown and
/// duplicate keys fail closed rather than silently selecting a different
/// board.
const EntryKey = enum {
    version,
    ospi,
    sdram,
    memory_window_cycles,
    led,
    @"switch",
    panel,
    sensor,
    companion,
};

const SeenFlags = struct {
    version: bool = false,
    ospi: bool = false,
    sdram: bool = false,
    window: bool = false,
    panel: bool = false,
};

pub fn parse(text: []const u8) Error!Profile {
    var result: Profile = .{};
    var seen: SeenFlags = .{};
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try parseEntry(&result, &seen, line);
    }
    if (!seen.version) return Error.BadVersion;
    try result.memory.validate();
    return result;
}

fn parseEntry(result: *Profile, seen: *SeenFlags, line: []const u8) Error!void {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return Error.BadEntry;
    const key = std.meta.stringToEnum(EntryKey, line[0..eq]) orelse return Error.BadEntry;
    const value = line[eq + 1 ..];
    switch (key) {
        .version => try setVersion(&seen.version, value),
        .ospi => try setRegion(&result.memory.ospi, &seen.ospi, value),
        .sdram => try setRegion(&result.memory.sdram, &seen.sdram, value),
        .memory_window_cycles => try setWindowCycles(&result.memory.window_cycles, &seen.window, value),
        .led => try addLed(result, value),
        .@"switch" => try addSwitch(result, value),
        .panel => try setPanel(&result.panel, &seen.panel, value),
        .sensor, .companion => try addFit(result, value),
    }
}

fn setVersion(seen: *bool, value: []const u8) Error!void {
    if (seen.* or !std.mem.eql(u8, value, "1")) return Error.BadVersion;
    seen.* = true;
}

fn setRegion(target: anytype, seen: *bool, value: []const u8) Error!void {
    if (seen.*) return Error.DuplicateMemory;
    target.* = try parseRegion(value);
    seen.* = true;
}

fn setWindowCycles(target: *u32, seen: *bool, value: []const u8) Error!void {
    if (seen.*) return Error.DuplicateMemory;
    target.* = std.fmt.parseInt(u32, value, 10) catch return Error.BadMemory;
    seen.* = true;
}

fn setPanel(target: *?panels.Panel, seen: *bool, stem: []const u8) Error!void {
    if (seen.*) return Error.BadPanel;
    seen.* = true;
    if (!std.mem.eql(u8, stem, "none")) target.* = panels.byName(stem) orelse return Error.BadPanel;
}

fn addFit(profile: *Profile, entry: []const u8) Error!void {
    if (profile.count == profile.fits.len) return Error.TooManyFits;
    profile.fits[profile.count] = try request.parse(entry);
    profile.count += 1;
}

/// `P600,0x001F,LED1 BLUE`: a chip-tracked LED pad, its colour and label.
fn addLed(profile: *Profile, entry: []const u8) Error!void {
    var fields = std.mem.splitScalar(u8, entry, ',');
    const where = parsePin(nextField(&fields)) catch return Error.BadLed;
    const rgb565 = std.fmt.parseInt(u16, nextField(&fields), 0) catch return Error.BadLed;
    const label = std.mem.trim(u8, nextField(&fields), " \t");
    if (label.len == 0 or fields.next() != null) return Error.BadLed;
    try checkedAdd(
        profile.leds[0..],
        &profile.led_count,
        max_leds,
        Error.TooManyLeds,
        where,
        Error.BadLed,
        isTrackedLed(where),
        Error.UntrackedLed,
    );
    profile.leds[profile.led_count - 1] = .{ .port = where.port, .pin = where.pin, .rgb565 = rgb565, .label = label };
}

/// `P009,SW1`: a chip-tracked switch pad and its label.
fn addSwitch(profile: *Profile, entry: []const u8) Error!void {
    var fields = std.mem.splitScalar(u8, entry, ',');
    const where = parsePin(nextField(&fields)) catch return Error.BadSwitch;
    const label = std.mem.trim(u8, nextField(&fields), " \t");
    if (label.len == 0 or fields.next() != null) return Error.BadSwitch;
    try checkedAdd(
        profile.switches[0..],
        &profile.switch_count,
        max_switches,
        Error.TooManySwitches,
        where,
        Error.BadSwitch,
        isTrackedSwitch(where),
        Error.UntrackedSwitch,
    );
    profile.switches[profile.switch_count - 1] = .{ .port = where.port, .pin = where.pin, .label = label };
}

fn nextField(fields: *std.mem.SplitIterator(u8, .scalar)) []const u8 {
    return fields.next() orelse "";
}

fn checkedAdd(
    slots: anytype,
    count: *usize,
    cap: usize,
    too_many: Error,
    where: Where,
    duplicate: Error,
    tracked: bool,
    untracked: Error,
) Error!void {
    for (slots[0..count.*]) |one| {
        if (one.port == where.port and one.pin == where.pin) return duplicate;
    }
    if (count.* == cap) return too_many;
    if (!tracked) return untracked;
    count.* += 1;
}

/// A pad name: `P600` is port 6 pin 0, `PA07` is port 10 pin 7.
fn parsePin(text: []const u8) error{BadPin}!Where {
    if (text.len != 4 or text[0] != 'P') return error.BadPin;
    const port: u8 = switch (text[1]) {
        '0'...'9' => text[1] - '0',
        'A'...'F' => text[1] - 'A' + 10,
        else => return error.BadPin,
    };
    if (text[2] < '0' or text[2] > '9' or text[3] < '0' or text[3] > '9') return error.BadPin;
    const pin = std.fmt.parseInt(u4, text[2..4], 10) catch return error.BadPin;
    return .{ .port = port, .pin = pin };
}

fn isTrackedLed(where: Where) bool {
    return where.port < chip_gpio.port_count;
}

fn isTrackedSwitch(where: Where) bool {
    return where.port < chip_gpio.port_count;
}

fn parseRegion(text: []const u8) Error!external.RegionConfig {
    const names = [_][]const u8{ "size:", "width:", "clock_hz:", "latency_cycles:", "burst:" };
    var values: [names.len][]const u8 = undefined;
    var fields = std.mem.splitScalar(u8, text, ',');
    for (names, 0..) |name, index| {
        const field = fields.next() orelse return Error.BadMemory;
        if (!std.mem.startsWith(u8, field, name) or field.len == name.len) return Error.BadMemory;
        values[index] = field[name.len..];
    }
    if (fields.next() != null) return Error.BadMemory;
    return .{
        .size = std.fmt.parseInt(u32, values[0], 10) catch return Error.BadMemory,
        .width = std.fmt.parseInt(u8, values[1], 10) catch return Error.BadMemory,
        .clock_hz = std.fmt.parseInt(u32, values[2], 10) catch return Error.BadMemory,
        .latency_cycles = std.fmt.parseInt(u8, values[3], 10) catch return Error.BadMemory,
        .burst = external.Burst.parse(values[4]) orelse return Error.BadMemory,
    };
}

test "versioned profiles parse sensor and companion endpoints" {
    const parsed = try parse(
        "version=1\nsensor=max17048@i2c:riic@0x37\ncompanion=c6@uart:sci2\n",
    );
    try std.testing.expectEqual(@as(usize, 2), parsed.count);
    try std.testing.expectEqualStrings("max17048", parsed.fits[0].name);
    try std.testing.expectEqualStrings("c6", parsed.fits[1].name);
    try std.testing.expect(parsed.fits[1].at == .uart);
    try std.testing.expectEqual(@as(u4, 2), parsed.fits[1].at.uart.channel);
    try std.testing.expectEqual(@as(u32, 256 * 1024 * 1024), parsed.memory.ospi.size);
}

test "profiles reject unsupported versions and malformed fitted models" {
    try std.testing.expectError(error.BadVersion, parse("version=2\n"));
    try std.testing.expectError(error.UnknownModel, parse("version=1\nsensor=missing@uart:sci1\n"));
}

test "profiles parse controller-supported external memory" {
    const parsed = try parse(
        "version=1\n" ++
            "ospi=size:67108864,width:4,clock_hz:80000000,latency_cycles:6,burst:single\n" ++
            "sdram=size:33554432,width:16,clock_hz:66500000,latency_cycles:2,burst:incrementing16\n" ++
            "memory_window_cycles=5000\n",
    );
    try std.testing.expectEqual(@as(u32, 67_108_864), parsed.memory.ospi.size);
    try std.testing.expectEqual(@as(u8, 4), parsed.memory.ospi.width);
    try std.testing.expectEqual(external.Burst.single, parsed.memory.ospi.burst);
    try std.testing.expectEqual(@as(u32, 33_554_432), parsed.memory.sdram.size);
    try std.testing.expectEqual(@as(u32, 5000), parsed.memory.window_cycles);
}

test "profiles reject malformed and impossible external memory" {
    try std.testing.expectError(error.BadMemory, parse("version=1\nospi=size:1048576,width:8\n"));
    try std.testing.expectError(
        error.DuplicateMemory,
        parse("version=1\nmemory_window_cycles=1\nmemory_window_cycles=2\n"),
    );
    try std.testing.expectError(
        error.BadWidth,
        parse("version=1\nsdram=size:1048576,width:4,clock_hz:1,latency_cycles:1,burst:single\n"),
    );
    try std.testing.expectError(
        error.BadSize,
        parse("version=1\nospi=size:3145728,width:8,clock_hz:1,latency_cycles:1,burst:single\n"),
    );
    try std.testing.expectError(
        error.BadClock,
        parse("version=1\nsdram=size:1048576,width:32,clock_hz:133000001,latency_cycles:1,burst:single\n"),
    );
    try std.testing.expectError(
        error.BadLatency,
        parse("version=1\nsdram=size:1048576,width:32,clock_hz:1,latency_cycles:0,burst:single\n"),
    );
    try std.testing.expectError(error.BadWindow, parse("version=1\nmemory_window_cycles=0\n"));
}

test "the shipped EK-RA8D2 profile lists its LEDs, switches and panel" {
    const parsed = try parse(ek_ra8d2);
    try std.testing.expectEqual(@as(usize, 3), parsed.led_count);
    try std.testing.expectEqualStrings("LED1 BLUE", parsed.leds[0].label);
    try std.testing.expectEqual(@as(u8, 6), parsed.leds[0].port);
    try std.testing.expectEqual(@as(u4, 0), parsed.leds[0].pin);
    try std.testing.expectEqual(@as(u8, 3), parsed.leds[1].port);
    try std.testing.expectEqual(@as(u4, 3), parsed.leds[1].pin);
    try std.testing.expectEqual(@as(u16, 0xF800), parsed.leds[2].rgb565);
    try std.testing.expectEqual(@as(usize, 2), parsed.switch_count);
    try std.testing.expectEqualStrings("SW1", parsed.switches[0].label);
    try std.testing.expectEqual(@as(u8, 0), parsed.switches[0].port);
    try std.testing.expectEqual(@as(u4, 9), parsed.switches[0].pin);
    try std.testing.expectEqualStrings("SW2", parsed.switches[1].label);
    try std.testing.expectEqual(@as(u4, 8), parsed.switches[1].pin);
    const panel = parsed.panel.?;
    try std.testing.expectEqual(panels.Kind.tft, panel.kind);
    try std.testing.expectEqual(@as(u16, 1024), panel.width);
    try std.testing.expectEqual(@as(u16, 600), panel.height);
    try std.testing.expectEqual(@as(u16, 169), panel.ppi);
}

test "a board profile carries a different part count and no panel" {
    const parsed = try parse(
        "version=1\nled=P600,0x001F,LED1\nled=P303,0x07E0,LED2\nswitch=P009,SW1\npanel=none\n",
    );
    try std.testing.expectEqual(@as(usize, 2), parsed.led_count);
    try std.testing.expectEqual(@as(usize, 1), parsed.switch_count);
    try std.testing.expect(parsed.panel == null);
    const legacy = try parse("version=1\nsensor=max17048@i2c:riic@0x37\n");
    try std.testing.expectEqual(@as(usize, 0), legacy.led_count);
    try std.testing.expectEqual(@as(usize, 0), legacy.switch_count);
    try std.testing.expect(legacy.panel == null);
}

test "front-panel entries reject bad and untracked pads" {
    try std.testing.expectError(error.BadLed, parse("version=1\nled=P6,0x001F,X\n"));
    try std.testing.expectError(error.BadLed, parse("version=1\nled=P600\n"));
    try std.testing.expectError(error.BadLed, parse("version=1\nled=P600,0x001F,LED1,\n"));
    try std.testing.expectError(
        error.BadLed,
        parse("version=1\nled=P600,0x001F,LED1\nled=P600,0x07E0,LED2\n"),
    );
    try std.testing.expectError(error.UntrackedLed, parse("version=1\nled=PF00,0x001F,X\n"));
    try std.testing.expectError(error.BadSwitch, parse("version=1\nswitch=P009\n"));
    try std.testing.expectError(error.BadSwitch, parse("version=1\nswitch=P009,SW1,\n"));
    try std.testing.expectError(error.UntrackedSwitch, parse("version=1\nswitch=PF00,X\n"));
    try std.testing.expectError(error.BadPanel, parse("version=1\npanel=missing\n"));
    try std.testing.expectError(error.BadPanel, parse("version=1\npanel=none\npanel=ek_ra8d2\n"));
}

test "parsePin parses decimal pins 00..15 and refuses hex letters, signs, and out-of-range pins" {
    try std.testing.expectEqual(Where{ .port = 0, .pin = 0 }, try parsePin("P000"));
    try std.testing.expectEqual(Where{ .port = 6, .pin = 10 }, try parsePin("P610"));
    try std.testing.expectEqual(Where{ .port = 10, .pin = 15 }, try parsePin("PA15"));
    try std.testing.expectEqual(Where{ .port = 15, .pin = 12 }, try parsePin("PF12"));
    try std.testing.expectError(error.BadPin, parsePin("P60A"));
    try std.testing.expectError(error.BadPin, parsePin("P60F"));
    try std.testing.expectError(error.BadPin, parsePin("P616"));
    try std.testing.expectError(error.BadPin, parsePin("P699"));
    try std.testing.expectError(error.BadPin, parsePin("P6+1"));
    try std.testing.expectError(error.BadPin, parsePin("P6-1"));
    try std.testing.expectError(error.BadPin, parsePin("PG00"));
}

test "shipped EK-RA8D2 board profile satisfies memory, pad, and panel invariants" {
    const parsed = try parse(ek_ra8d2);
    try parsed.memory.validate();
    for (parsed.leds[0..parsed.led_count], 0..) |led, i| {
        try std.testing.expect(isTrackedLed(.{ .port = led.port, .pin = led.pin }));
        try std.testing.expect(led.label.len > 0);
        for (parsed.leds[i + 1 .. parsed.led_count]) |other| {
            try std.testing.expect(!(led.port == other.port and led.pin == other.pin));
        }
        try std.testing.expect(parsed.switchAt(led.port, led.pin) == null);
    }
    for (parsed.switches[0..parsed.switch_count], 0..) |sw, i| {
        try std.testing.expect(isTrackedSwitch(.{ .port = sw.port, .pin = sw.pin }));
        try std.testing.expect(sw.label.len > 0);
        for (parsed.switches[i + 1 .. parsed.switch_count]) |other| {
            try std.testing.expect(!(sw.port == other.port and sw.pin == other.pin));
        }
    }
    const panel = parsed.panel orelse return error.BadPanel;
    try std.testing.expect(panel.width > 0 and panel.height > 0 and panel.ppi > 0);
}

test "shipped EK-RA8P1, FPB-RA8E1, and FPB-RA4T1 board profiles parse and apply LEDs/switches" {
    const p1 = try resolveForPart(null, .ra8p1, true);
    try std.testing.expectEqual(@as(u32, 64 * 1024 * 1024), p1.memory.ospi.size);
    try std.testing.expectEqual(@as(u32, 64 * 1024 * 1024), p1.memory.sdram.size);
    try std.testing.expectEqual(@as(usize, 3), p1.led_count);

    const e1 = try resolveForPart(null, .ra8e1, false);
    try std.testing.expectEqual(@as(usize, 2), e1.led_count);
    try std.testing.expectEqual(@as(u8, 4), e1.leds[0].port);
    try std.testing.expectEqual(@as(u4, 4), e1.leds[0].pin);
    try std.testing.expectEqual(@as(u8, 4), e1.leds[1].port);
    try std.testing.expectEqual(@as(u4, 8), e1.leds[1].pin);
    try std.testing.expectEqual(@as(usize, 1), e1.switch_count);
    try std.testing.expectEqualStrings("S1", e1.switches[0].label);

    var pins = chip_gpio.Gpio.init();
    var input: touch_input.Input = .{};
    e1.applyFrontPanel(&pins, &input);
    try std.testing.expectEqual(@as(usize, 2), pins.trackedLedCount());
    try std.testing.expect(pins.pinLevel(0, 9));
    pins.applyWrite(chip_gpio.regAddress(4, chip_gpio.pcntr1), 4, (@as(u32, 1) << (16 + 4)) | (1 << 4));
    try std.testing.expectEqual(@as(u1, 1), pins.ledLevel(0));
    try std.testing.expectEqual(@as(u32, 1), pins.ledEdges(0));

    const t1 = try resolveForPart(null, .ra4t1, false);
    try std.testing.expectEqual(@as(usize, 2), t1.led_count);
    try std.testing.expectEqual(@as(u8, 2), t1.leds[0].port);
    try std.testing.expectEqual(@as(u4, 12), t1.leds[0].pin);
    try std.testing.expectEqual(@as(usize, 1), t1.switch_count);
    try std.testing.expectEqual(@as(u8, 2), t1.switches[0].port);
    try std.testing.expectEqual(@as(u4, 5), t1.switches[0].pin);
}
