//! The board's ESP32-C6 companion in a snapshot (RA8EMU-687).
//!
//! Live host sockets are runtime resources: successful load closes and clears
//! them, while a failed load leaves the target bridge untouched.
const std = @import("std");

const esp_hosted = @import("hosted.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const gpio = @import("ra8_chip").periph.gpio;

pub const Error = file.Error || fields.Error || error{Missing};

const wiring = .{ "pins", "config", "wire.bridge" };

fn canonical(part: anytype) @TypeOf(part.*) {
    var copy = part.*;
    const off = @min(@as(usize, copy.wire.offset), copy.wire.rx.len);
    @memset(copy.wire.rx[off..], 0);
    if (copy.wire.offset == 0) @memset(&copy.wire.tx, 0);
    const clen = @min(@as(usize, copy.wire.caps_len), copy.wire.caps.len);
    @memset(copy.wire.caps[clen..], 0);
    const slen = @min(@as(usize, copy.wire.station_state.ssid_len), copy.wire.station_state.ssid_buf.len);
    @memset(copy.wire.station_state.ssid_buf[slen..], 0);
    if (copy.wire.queue.head < copy.wire.queue.slots.len) {
        for (&copy.wire.queue.slots, 0..) |*slot, index| {
            const slots_len = copy.wire.queue.slots.len;
            const distance = (index + slots_len - copy.wire.queue.head) % slots_len;
            if (distance >= copy.wire.queue.len) @memset(slot, 0);
        }
    }
    return copy;
}

pub fn save(board: anytype, writer: anytype) !void {
    const clean = canonical(&board.c6);
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.writeExcept(&counter.writer, clean, wiring);
    try file.writeSectionHeader(writer, .c6, counter.fullCount());
    try fields.writeExcept(writer, clean, wiring);
}

/// All or nothing: failed parsing leaves emulated state and live sockets alone.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .c6) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy: @TypeOf(board.c6) = .{ .pins = board.c6.pins, .config = board.c6.config };
    try fields.readOver(&cursor, &copy, wiring);
    if (!cursor.done() or !fits(copy.wire)) return Error.BadValue;
    board.c6.wire.bridge.closeFlows();
    copy.wire.bridge = board.c6.wire.bridge;
    board.c6 = copy;
}

fn fits(wire: anytype) bool {
    const queue = wire.queue;
    return wire.offset <= wire.rx.len and wire.caps_len <= wire.caps.len and
        wire.station_state.ssid_len <= wire.station_state.ssid_buf.len and
        queue.head < queue.slots.len and queue.len <= queue.slots.len;
}

/// Guest payload only. The caller supplies detached storage with no flows.
pub fn writePayload(writer: *std.Io.Writer, part: anytype) !void {
    if (!fits(part.wire) or part.wire.offset >= part.wire.rx.len) return error.BadValue;
    const copy = canonical(part);
    try fields.writeExcept(writer, copy, wiring);
}

pub fn readPayload(part: anytype, cursor: *fields.Cursor) fields.Error!void {
    var copy = part.*;
    try fields.readOver(cursor, &copy, wiring);
    if (!cursor.done() or !fits(copy.wire) or copy.wire.offset >= copy.wire.rx.len) return error.BadValue;
    part.* = copy;
}

/// Rebuild the private sideband callback without changing saved pin levels.
/// This runs at commit. The connect operation touches a local scratch GPIO.
pub fn rebindPins(part: anytype, pins: anytype, observe: bool) void {
    var scratch: @TypeOf(pins.*) = .{};
    part.connect(&scratch);
    part.pins = pins;
    if (observe) if (scratch.observers.first()) |obs| {
        pins.addObserver(obs.context, obs.changedFn) catch |err| {
            std.log.warn("c6 gpio rebind failed: {s}", .{@errorName(err)});
        };
    };
}

/// Recognize the model's sideband observer while leaving host taps alone.
pub fn observerMatches(part: anytype, pins: anytype) bool {
    var probe: @TypeOf(part.*) = .{};
    var scratch: @TypeOf(pins.*) = .{};
    probe.connect(&scratch);
    const expected = scratch.observers.first() orelse return false;
    return pins.observers.contains(@as(*anyopaque, part), expected.changedFn);
}

/// Remove only this C6 model's sideband observer, preserving other GPIO observers.
pub fn removeObserver(part: anytype, pins: anytype) void {
    var probe: @TypeOf(part.*) = .{};
    var scratch: @TypeOf(pins.*) = .{};
    probe.connect(&scratch);
    const expected = scratch.observers.first() orelse return;
    _ = pins.removeObserver(@as(*anyopaque, part), expected.changedFn);
}

const Stand = struct { c6: esp_hosted.C6 };

fn fresh() Stand {
    var board: Stand = .{ .c6 = .{} };
    @memset(&board.c6.wire.rx, 0);
    @memset(&board.c6.wire.tx, 0);
    for (&board.c6.wire.queue.slots) |*slot| {
        @memset(slot, 0);
    }
    return board;
}

fn fill(board: *Stand) void {
    board.c6.reply = .{0x5A};
    board.c6.wire.rx[0] = 0x01;
    board.c6.wire.tx[2] = 0x7E;
    board.c6.wire.offset = 9;
    board.c6.wire.caps_seen = true;
    board.c6.wire.caps_len = 3;
    board.c6.wire.caps[1] = 0x44;
    board.c6.wire.boot_queued = true;
    board.c6.wire.boots_sent = 2;
    board.c6.wire.queue.slots[1][0] = 0x33;
    board.c6.wire.queue.head = 1;
    board.c6.wire.queue.len = 1;
    board.c6.wire.replies_sent = 6;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "a C6 mid-exchange round-trips byte for byte" {
    var board = fresh();
    fill(&board);
    var first = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer first.deinit();
    try saved(&board, &first);

    var target = fresh();
    try load(&target, first.written());
    var second = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer second.deinit();
    try saved(&target, &second);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
    try std.testing.expectEqual(@as(u8, 0x33), target.c6.wire.queue.slots[1][0]);
    try std.testing.expectEqual(@as(u32, 6), target.c6.wire.replies_sent);
}

test "the target keeps its own pins and a bad queue is refused" {
    var board = fresh();
    fill(&board);
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&board, &bytes);

    var pins: gpio.Gpio = undefined;
    var target = fresh();
    target.c6.pins = &pins;
    try load(&target, bytes.written());
    try std.testing.expect(target.c6.pins == &pins);

    board.c6.wire.queue.len = board.c6.wire.queue.slots.len + 1;
    bytes.clearRetainingCapacity();
    try saved(&board, &bytes);
    var other = fresh();
    try std.testing.expectError(error.BadValue, load(&other, bytes.written()));
    try std.testing.expectEqual(@as(u32, 0), other.c6.wire.replies_sent);
}

test "a missing or short section leaves the C6 alone" {
    var header = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer header.deinit();
    try file.writeHeader(&header.writer);
    var target = fresh();
    try std.testing.expectError(error.Missing, load(&target, header.written()));

    var board = fresh();
    fill(&board);
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&board, &bytes);
    try std.testing.expect(std.meta.isError(load(&target, bytes.written()[0 .. bytes.written().len - 3])));
    try std.testing.expectEqual(@as(u32, 0), target.c6.wire.boots_sent);
}

fn fakeLookup(_: ?*anyopaque, _: ?std.Io, _: []const u8, _: *[esp_hosted.dns.max_answers][4]u8) !u8 {
    return 0;
}

test "snapshot failure and success preserve host resolver wiring" {
    var board = fresh();
    fill(&board);
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&board, &bytes);

    var target = fresh();
    target.c6.wire.bridge.resolver.lookupFn = fakeLookup;
    try std.testing.expect(std.meta.isError(load(&target, bytes.written()[0 .. bytes.written().len - 1])));
    try std.testing.expect(target.c6.wire.bridge.resolver.lookupFn == fakeLookup);
    try load(&target, bytes.written());
    try std.testing.expect(target.c6.wire.bridge.resolver.lookupFn == fakeLookup);
}

test "snapshot save zeroes unused rx, tx, caps, and queue bytes deterministically" {
    var a: Stand = .{ .c6 = .{} };
    var b: Stand = .{ .c6 = .{} };
    @memset(&a.c6.wire.rx, 0xAA);
    @memset(&a.c6.wire.tx, 0xBB);
    for (&a.c6.wire.queue.slots) |*slot| {
        @memset(slot, 0xCC);
    }
    @memset(&b.c6.wire.rx, 0x11);
    @memset(&b.c6.wire.tx, 0x22);
    for (&b.c6.wire.queue.slots) |*slot| {
        @memset(slot, 0x33);
    }

    var out_a = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out_a.deinit();
    var out_b = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out_b.deinit();
    try saved(&a, &out_a);
    try saved(&b, &out_b);
    try std.testing.expectEqualSlices(u8, out_a.written(), out_b.written());
}
