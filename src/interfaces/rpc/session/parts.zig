//! The plug, unplug and fault handlers (RA8EMU-749): the Session's plug
//! hook (RA8EMU-212) and fault hook (RA8EMU-520) over the wire.
//!
//! Each request carries the part spec as text in the CLI's own syntax and
//! the server parses it with the same parsers `--attach` and `--fault`
//! use, so the two syntaxes cannot drift. A spec that does not parse is
//! `bad_args`; one the board cannot honour is `refused`. list_parts
//! (RA8EMU-791) answers in the same syntax plug takes.
const session = @import("ra8_session");

const std = @import("std");

const board_lib = @import("ra8_board");
const chip_gpio = @import("ra8_chip").periph.gpio;
const endpoint = @import("ra8_components").endpoint;
const fault_spec = @import("ra8_components").fault.spec;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const request = @import("ra8_components").request;
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");

const Context = handlers.Context;
const Ack = rpc.Outcome(proto.Ack);
const ack: Ack = .{ .ok = .{ .accepted = 1 } };

fn core(of: proto.Core) session.api.Core {
    return @fromBackingInt(@intCast(@backingInt(of)));
}

fn refused(err: anyerror) Ack {
    std.debug.print("serve: {s}\n", .{@errorName(err)});
    if (err == error.CoreNotAttached) return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
}

/// `MODEL@ENDPOINT`: a fresh part of that model on that endpoint.
pub fn plug(context: *Context, args: proto.PartSpec) Ack {
    const wanted = request.parse(args.text) catch return .{ .err = .bad_args };
    context.session.?.plug(core(args.core), wanted.at, wanted.name) catch |err| return refused(err);
    return ack;
}

/// `ENDPOINT`: take whatever sits there off it.
pub fn unplug(context: *Context, args: proto.PartSpec) Ack {
    const at = endpoint.parse(args.text) catch return .{ .err = .bad_args };
    context.session.?.unplug(core(args.core), at) catch |err| return refused(err);
    return ack;
}

/// `MODEL@ENDPOINT=MODE` or `@ENDPOINT=MODE`: the part there misbehaves
/// that way from now on, mid-run included.
pub fn setFault(context: *Context, args: proto.PartSpec) Ack {
    const wanted = fault_spec.parse(args.text) catch return .{ .err = .bad_args };
    context.session.?.setFault(core(args.core), wanted.target.at, wanted.mode) catch |err| return refused(err);
    return ack;
}

/// `ENDPOINT`: the part there behaves like the part again.
pub fn clearFault(context: *Context, args: proto.PartSpec) Ack {
    const at = endpoint.parse(args.text) catch return .{ .err = .bad_args };
    context.session.?.clearFault(core(args.core), at) catch |err| return refused(err);
    return ack;
}

/// The fitted parts, one `MODEL@ENDPOINT` line each.
pub fn listParts(context: *Context, _: proto.CoreOnly) rpc.Outcome(proto.PartList) {
    const listing = context.listing orelse return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
    const room = @min(context.scratch.len, proto.PartList.max_len.text);
    const text = listing.listFn(listing.context, context.scratch[0..room]) catch |err| {
        if (err == error.NoSpaceLeft) return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.too_long)) };
        std.debug.print("serve: {s}\n", .{@errorName(err)});
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
    };
    return .{ .ok = .{ .text = text } };
}

/// The served board's front-panel parts (RA8EMU-1151): each LED's label in
/// the chip's led_changed order with its lamp colour, each switch's label in
/// the board's switch order, and the panel profile (or none). The GUI reads
/// the board only through this answer, so the pane draws what the board has
/// and carries no board knowledge of its own.
pub fn boardParts(context: *Context, _: proto.CoreOnly) rpc.Outcome(proto.BoardParts) {
    const profile = if (context.board_profile) |given| given.* else board_lib.profile.parse(
        board_lib.profile.ek_ra8d2,
    ) catch |err| {
        std.debug.print("serve: {s}\n", .{@errorName(err)});
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
    };
    var rest = context.scratch;
    const panel = take(&rest, proto.BoardParts.max_len.panel);
    const led_names = take(&rest, proto.BoardParts.max_len.led_names);
    const led_colors = take(&rest, proto.BoardParts.max_len.led_colors);
    const switch_names = take(&rest, proto.BoardParts.max_len.switch_names);

    var colors: usize = 0;
    var names: usize = 0;
    for (chip_gpio.leds) |led| {
        const entry = profile.ledAt(led.port, led.pin) orelse continue;
        if (colors + 2 > led_colors.len or !put(led_names, &names, entry.label)) return tooLong();
        led_colors[colors] = @truncate(entry.rgb565);
        led_colors[colors + 1] = @truncate(entry.rgb565 >> 8);
        colors += 2;
    }
    var switches: usize = 0;
    for (board_lib.switches.user) |one| {
        const entry = profile.switchAt(one.port, one.pin) orelse continue;
        if (!put(switch_names, &switches, entry.label)) return tooLong();
    }
    const stem: []const u8 = if (profile.panel) |glass| glass.name else "";
    const given = @min(stem.len, panel.len);
    @memcpy(panel[0..given], stem[0..given]);
    return .{ .ok = .{
        .panel = panel[0..given],
        .panel_width = if (profile.panel) |glass| glass.width else 0,
        .panel_height = if (profile.panel) |glass| glass.height else 0,
        .led_names = led_names[0..names],
        .led_colors = led_colors[0..colors],
        .switch_names = switch_names[0..switches],
    } };
}

fn tooLong() rpc.Outcome(proto.BoardParts) {
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.too_long)) };
}

/// Carves `room` bytes of reply storage off the scratch buffer.
fn take(rest: *[]u8, room: usize) []u8 {
    const slice = rest.*[0..@min(room, rest.*.len)];
    rest.* = rest.*[slice.len..];
    return slice;
}

/// Appends `text` as one line, '\n'-separated with no trailing newline;
/// false when it no longer fits.
fn put(lines: []u8, at: *usize, text: []const u8) bool {
    const room: usize = if (at.* > 0) text.len + 1 else text.len;
    if (at.* + room > lines.len) return false;
    if (at.* > 0) {
        lines[at.*] = '\n';
        at.* += 1;
    }
    @memcpy(lines[at.*..][0..text.len], text);
    at.* += text.len;
    return true;
}

fn answer(scratch: []u8) !proto.BoardParts {
    var sess: api.Session = .{ .live = undefined };
    var context: server.Context = .{ .session = &sess, .scratch = scratch };
    const outcome = parts.boardParts(&context, .{ .core = .cpu0 });
    return switch (outcome) {
        .ok => |given| given,
        .err => error.Refused,
    };
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var total: usize = 1;
    for (text) |byte| {
        if (byte == '\n') total += 1;
    }
    return total;
}

fn line(text: []const u8, index: usize) []const u8 {
    var start: usize = 0;
    var seen: usize = 0;
    for (text, 0..) |byte, end| {
        if (byte != '\n') continue;
        if (seen == index) return text[start..end];
        seen += 1;
        start = end + 1;
    }
    return if (seen == index) text[start..] else "";
}

test "board_parts answers with the served board's front-panel parts" {
    var scratch: [proto.max_payload]u8 = undefined;
    const given = try answer(&scratch);
    try std.testing.expectEqual(@as(usize, chip_gpio.led_count), countLines(given.led_names));
    try std.testing.expectEqual(chip_gpio.led_count * 2, given.led_colors.len);
    // The LEDs come in the chip's led_changed order, each with the chip's
    // lamp colour and the profile's label, so led_changed and the pane agree.
    const profile = try board_lib.profile.parse(board_lib.profile.ek_ra8d2);
    for (chip_gpio.leds, 0..) |led, index| {
        const entry = profile.ledAt(led.port, led.pin) orelse return error.UntrackedLed;
        try std.testing.expectEqual(led.rgb565, std.mem.readInt(u16, given.led_colors[index * 2 ..][0..2], .little));
        try std.testing.expectEqualStrings(entry.label, line(given.led_names, index));
    }
    try std.testing.expectEqual(board_lib.switches.user.len, countLines(given.switch_names));
    for (board_lib.switches.user, 0..) |one, index| {
        const entry = profile.switchAt(one.port, one.pin) orelse return error.UntrackedSwitch;
        try std.testing.expectEqualStrings(entry.label, line(given.switch_names, index));
    }
    // The panel profile the pre-frame slot fits: the ER-TFT070-6 glass.
    try std.testing.expectEqualStrings("ER-TFT070-6", given.panel);
    try std.testing.expectEqual(@as(u32, 1024), given.panel_width);
    try std.testing.expectEqual(@as(u32, 600), given.panel_height);
}

test "a board parts answer round-trips through the codec" {
    var bytes: [256]u8 = undefined;
    const payload = try proto.encode(proto.BoardParts, .{
        .panel = "ek_ra8d2",
        .panel_width = 1024,
        .panel_height = 600,
        .led_names = "LED1 BLUE\nLED2 GREEN\nLED3 RED",
        .led_colors = &(@as([6]u8, @splat(0))),
        .switch_names = "SW1\nSW2",
    }, &bytes);
    const back = try proto.decode(proto.BoardParts, payload);
    try std.testing.expectEqualStrings("ek_ra8d2", back.panel);
    try std.testing.expectEqual(@as(u32, 1024), back.panel_width);
    try std.testing.expectEqual(@as(u32, 600), back.panel_height);
    try std.testing.expectEqualStrings("LED1 BLUE\nLED2 GREEN\nLED3 RED", back.led_names);
    try std.testing.expectEqual(@as(usize, 6), back.led_colors.len);
    try std.testing.expectEqualStrings("SW1\nSW2", back.switch_names);
}

/// A board that is not the shipped EK-RA8D2 default: its own memory, its
/// own tracked pads and the small shipped panel.
const custom =
    \\# Test board, profile format version 1.
    \\version=1
    \\ospi=size:16777216,width:8,clock_hz:166666667,latency_cycles:8,burst:incrementing16
    \\sdram=size:8388608,width:32,clock_hz:133000000,latency_cycles:3,burst:incrementing16
    \\memory_window_cycles=1000000
    \\led=P600,0x001F,TEST LED
    \\switch=P009,SW9
    \\panel=sample_480x272
    \\companion=c6@uart:sci2
;

test "board_parts serves the chosen board profile" {
    var scratch: [proto.max_payload]u8 = undefined;
    var sess: api.Session = .{ .live = undefined };
    var context: server.Context = .{ .session = &sess, .scratch = &scratch };
    const profile = try board_lib.profile.parse(custom);
    context.board_profile = &profile;

    const outcome = parts.boardParts(&context, .{ .core = .cpu0 });
    const given = switch (outcome) {
        .ok => |given| given,
        .err => return error.Refused,
    };
    const panel = profile.panel orelse return error.NoPanel;
    try std.testing.expectEqualStrings(panel.name, given.panel);
    try std.testing.expectEqual(panel.width, given.panel_width);
    try std.testing.expectEqual(panel.height, given.panel_height);
    try std.testing.expectEqualStrings("TEST LED", given.led_names);
    try std.testing.expectEqualStrings("SW9", given.switch_names);
    try std.testing.expectEqual(@as(usize, 2), given.led_colors.len);
}

test "a session without a chosen profile keeps the built-in default" {
    var scratch: [proto.max_payload]u8 = undefined;
    var sess: api.Session = .{ .live = undefined };
    var context: server.Context = .{ .session = &sess, .scratch = &scratch };

    const outcome = parts.boardParts(&context, .{ .core = .cpu0 });
    const given = switch (outcome) {
        .ok => |given| given,
        .err => return error.Refused,
    };
    const profile = try board_lib.profile.parse(board_lib.profile.ek_ra8d2);
    const panel = profile.panel orelse return error.NoPanel;
    try std.testing.expectEqualStrings(panel.name, given.panel);
    try std.testing.expectEqualStrings("LED1 BLUE\nLED2 GREEN\nLED3 RED", given.led_names);
}

const Stub = struct {
    text: []const u8,

    fn list(context: *anyopaque, out: []u8) anyerror![]const u8 {
        const self: *Stub = @ptrCast(@alignCast(context));
        if (self.text.len > out.len) return error.NoSpaceLeft;
        @memcpy(out[0..self.text.len], self.text);
        return out[0..self.text.len];
    }
};

const server = session_server;
const parts = @This();
const api = session.api;

fn code(outcome: anytype) u16 {
    return switch (outcome) {
        .ok => 0,
        .err => |err_code| @backingInt(err_code),
    };
}

test "list_parts answers with the server's listing" {
    var sess: api.Session = .{ .live = undefined };
    var scratch: [proto.max_payload]u8 = undefined;
    var stub: Stub = .{ .text = "max17048@i2c:riic@0x36\nmodem@uart:sci3\n" };
    var context: server.Context = .{
        .session = &sess,
        .scratch = &scratch,
        .listing = .{ .context = &stub, .listFn = Stub.list },
    };
    const outcome = parts.listParts(&context, .{ .core = .cpu0 });
    try std.testing.expectEqualStrings(stub.text, outcome.ok.text);
}

test "list_parts is refused without a listing and too_long past one reply" {
    var sess: api.Session = .{ .live = undefined };
    var scratch: [proto.max_payload]u8 = undefined;
    var context: server.Context = .{ .session = &sess, .scratch = &scratch };
    try std.testing.expectEqual(server.app_codes.refused, code(parts.listParts(&context, .{ .core = .cpu0 })));
    var stub: Stub = .{ .text = &(@as([proto.PartList.max_len.text + 1]u8, @splat('x'))) };
    context.listing = .{ .context = &stub, .listFn = Stub.list };
    try std.testing.expectEqual(server.app_codes.too_long, code(parts.listParts(&context, .{ .core = .cpu0 })));
}

test "a part list round-trips through the codec" {
    var bytes: [256]u8 = undefined;
    const payload = try proto.encode(proto.PartList, .{ .text = "modem@uart:sci3\n" }, &bytes);
    const back = try proto.decode(proto.PartList, payload);
    try std.testing.expectEqualStrings("modem@uart:sci3\n", back.text);
}
