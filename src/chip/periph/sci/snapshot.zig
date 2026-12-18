//! The board's SCI unit in a snapshot (RA8EMU-663): every channel and the
//! line buffer, as one `serial` section.
//!
//! A channel's attached device and the line's sink point into the board,
//! so they are wiring: not written, and a load keeps the ones the board
//! already has. Host stdin and touch inputs are run options, not state.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const sci = @import("sci.zig");

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

const channel_wiring = .{"device"};
const line_wiring = .{ "sink", "mute" };

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, &board.serial);
    try file.writeSectionHeader(writer, .serial, counter.fullCount());
    try body(writer, &board.serial);
}

fn body(writer: anytype, unit: *const sci.Sci) !void {
    for (unit.channels) |channel| {
        try fields.writeExcept(writer, channel, channel_wiring);
    }
    try fields.writeExcept(writer, unit.line, line_wiring);
}

/// All or nothing: the unit changes only once the whole section read
/// cleanly and every ring and line index lands inside its buffer.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .serial) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.serial;
    for (&copy.channels) |*channel| {
        try fields.readOver(&cursor, channel, channel_wiring);
    }
    try fields.readOver(&cursor, &copy.line, line_wiring);
    if (!cursor.done() or !fits(&copy)) return Error.BadValue;
    board.serial = copy;
}

fn fits(unit: *const sci.Sci) bool {
    for (unit.channels) |channel| {
        const ring = channel.rx;
        if (ring.head >= ring.bytes.len or ring.tail >= ring.bytes.len) return false;
    }
    const line = unit.line;
    return line.last_len <= line.last.len and line.pending_len <= line.pending.len;
}

const test_sci = chip_root.periph.sci;

const test_file = ra8_snapshot.file;

const test_serial = @This();

const Stand = struct { serial: test_sci.Sci = .{} };

var answer: [1]u8 = .{0x5A};

fn echo(_: *anyopaque, _: u8) []const u8 {
    return answer[0..];
}

fn write(_: ?*anyopaque, _: []const u8) anyerror!void {}

fn busy() Stand {
    var board: Stand = .{};
    board.serial.channels[3].control = 0x30;
    board.serial.channels[3].transmitted = 41;
    board.serial.channels[3].receive("hi");
    board.serial.channels[3].errors.raiseOverrun();
    board.serial.channels[9].lin.breaks = 2;
    board.serial.channels[9].ccr3 = 0x1000;
    board.serial.line.pending[0] = 'o';
    board.serial.line.pending_len = 1;
    board.serial.line.lines = 7;
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_serial.save(board, &list.writer);
}

test "every saved field round-trips and the fresh unit keeps its wiring" {
    const board = busy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var fresh: Stand = .{};
    var context: u8 = 0;
    fresh.serial.attachDevice(0, .{ .context = &context, .feedFn = echo, .spi_only = true });
    fresh.serial.line.setSink(.{ .writeFn = write });
    try test_serial.load(&fresh, list.written());
    try std.testing.expect(fresh.serial.channels[0].device.?.context == @as(*anyopaque, &context));
    try std.testing.expect(fresh.serial.line.sink != null);
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try saved(&fresh, &again);
    try std.testing.expectEqualSlices(u8, list.written(), again.written());
    try std.testing.expectEqual(@as(?u8, 'h'), fresh.serial.channels[3].rx.pop());
}

test "a ring or line index past its buffer is BadValue and nothing changes" {
    var board = busy();
    board.serial.channels[5].rx.head = test_sci.limits.rx_queue;
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var fresh: Stand = .{};
    try std.testing.expectError(error.BadValue, test_serial.load(&fresh, list.written()));
    try std.testing.expectEqual(@as(u32, 0), fresh.serial.channels[3].transmitted);
    board = busy();
    board.serial.line.last_len = board.serial.line.last.len + 1;
    list.clearRetainingCapacity();
    try saved(&board, &list);
    try std.testing.expectError(error.BadValue, test_serial.load(&fresh, list.written()));
    try std.testing.expectEqual(@as(u32, 0), fresh.serial.line.lines);
}

test "a missing section or a cut payload leaves the unit untouched" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try test_file.writeHeader(&list.writer);
    var fresh: Stand = .{};
    fresh.serial.channels[1].received = 9;
    try std.testing.expectError(error.Missing, test_serial.load(&fresh, list.written()));
    const board = busy();
    list.clearRetainingCapacity();
    try saved(&board, &list);
    const cut = list.written()[0 .. list.written().len - 1];
    const result = test_serial.load(&fresh, cut);
    try std.testing.expect(std.meta.isError(result));
    try std.testing.expectEqual(@as(u32, 9), fresh.serial.channels[1].received);
}
