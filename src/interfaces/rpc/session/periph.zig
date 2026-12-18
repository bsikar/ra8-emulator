//! The periph handler (RA8EMU-818): the peripheral blocks a core's bus
//! maps, or one block's registers, as text or as JSON. A server without a
//! peripherals hook, or a block no model is paired with, refuses it; a
//! listing longer than one reply is `too_long`.
const std = @import("std");

const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const served_setup = @import("../served_setup.zig");
const session_server = @import("server.zig");

const refused = handlers.app_codes.refused;

pub fn periph(context: *handlers.Context, args: proto.PeriphAsk) rpc.Outcome(proto.PeriphText) {
    if (!context.session.?.hasCore(handlers.core(args.core))) {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    const peripherals = context.peripherals orelse return .{ .err = @fromBackingInt(@intCast(refused)) };
    const room = @min(context.scratch.len, proto.PeriphText.max_len.text);
    const core = @backingInt(args.core);
    const text = peripherals.listFn(
        peripherals.context,
        core,
        args.block,
        args.json != 0,
        context.scratch[0..room],
    ) catch |err| {
        if (err == error.NoSpaceLeft) return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.too_long)) };
        if (err != error.UnknownBlock) std.debug.print("serve: periph: {s}\n", .{@errorName(err)});
        return .{ .err = @fromBackingInt(@intCast(refused)) };
    };
    return .{ .ok = .{ .text = text } };
}

const setup = served_setup;
const app_codes = session_server.app_codes;

const image = "tests/fixtures/fpu/fp_basic.elf";

fn ask(context: *session_server.Context, block: []const u8, json: bool) ![]const u8 {
    return switch (periph(context, .{ .core = .cpu0, .json = @intFromBool(json), .block = block })) {
        .ok => |listed| listed.text,
        .err => |code| if (@backingInt(code) == app_codes.too_long) error.TooLong else error.Refused,
    };
}

test "cpu0's bus lists its blocks, RTC among them, one per line" {
    var opened: setup.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    defer opened.deinit();
    const text = try ask(&opened.context, "", false);
    try std.testing.expect(std.mem.indexOf(u8, text, "RTC 0x") != null);
    try std.testing.expectEqual(opened.owner.board().bus.count, std.mem.count(u8, text, "\n"));
}

test "RTC's registers come back with their offsets" {
    var opened: setup.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    defer opened.deinit();
    const text = try ask(&opened.context, "RTC", false);
    try std.testing.expect(std.mem.startsWith(u8, text, "r64cnt 0x00 ?\nseccnt 0x02 ?\n"));
    try std.testing.expect(std.mem.endsWith(u8, text, "rcr4 0x28 ?\n"));
    try std.testing.expectError(error.Refused, ask(&opened.context, "nosuch", false));
}

test "the JSON forms parse, with an undeclared width as null" {
    var opened: setup.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    defer opened.deinit();
    const gpa = std.testing.allocator;
    const listed = try std.json.parseFromSlice(std.json.Value, gpa, try ask(&opened.context, "", true), .{});
    defer listed.deinit();
    try std.testing.expectEqual(opened.owner.board().bus.count, listed.value.array.items.len);
    const rtc = try std.json.parseFromSlice(std.json.Value, gpa, try ask(&opened.context, "RTC", true), .{});
    defer rtc.deinit();
    const second = rtc.value.object.get("registers").?.array.items[1].object;
    try std.testing.expectEqualStrings("seccnt", second.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 2), second.get("offset").?.integer);
    try std.testing.expect(second.get("width").? == .null);
}

test "no hook refuses; a listing past the scratch is too long" {
    var opened: setup.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    defer opened.deinit();
    const hook = opened.context.peripherals;
    opened.context.peripherals = null;
    try std.testing.expectError(error.Refused, ask(&opened.context, "", false));
    opened.context.peripherals = hook;
    const scratch = opened.context.scratch;
    opened.context.scratch = scratch[0..16];
    defer opened.context.scratch = scratch;
    try std.testing.expectError(error.TooLong, ask(&opened.context, "", false));
}
