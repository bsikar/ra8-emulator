//! The board's e-paper panel in a snapshot (RA8EMU-669): SPI protocol
//! state, register file, VCOM, load window, display arguments, busy film,
//! counters, the planes' geometry, and both pixel planes, as one `panel`
//! section.
//!
//! Each plane is width, height, byte count, then its pixel bytes. Not
//! saved, because they are wiring: `refresh_hook`, `refresh_log_hook`, and
//! `event_hook` callbacks, plus the planes' `allocator`. A load keeps the target's.
const std = @import("std");

const eink = @import("panel.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const wire = @import("wire.zig");

pub const Error = file.Error || fields.Error || error{ Missing, OutOfMemory };

const wiring = .{ "planes", "refresh_hook", "refresh_log_hook", "event_hook", "hrdy_pins" };
const buffers = .{ "allocator", "image", "glass", "obs" };
const max_side: u16 = 4096;

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try writePayload(&counter.writer, board.panel);
    try file.writeSectionHeader(writer, .panel, counter.fullCount());
    try writePayload(writer, board.panel);
}

pub fn writePayload(writer: anytype, panel: anytype) !void {
    @setEvalBranchQuota(4000);
    try fields.writeExcept(writer, panel, wiring);
    try fields.writeExcept(writer, panel.planes, buffers);
    inline for (.{ panel.planes.image, panel.planes.glass }) |plane| {
        try fields.write(writer, plane.width);
        try fields.write(writer, plane.height);
        try fields.write(writer, @as(u32, @intCast(plane.pixels.len)));
        try writer.writeAll(plane.pixels);
    }
}

const Raw = struct { width: u16, height: u16, pixels: []const u8 };

fn readPlane(cursor: *fields.Cursor) fields.Error!Raw {
    const width = try fields.read(u16, cursor);
    const height = try fields.read(u16, cursor);
    const len = try fields.read(u32, cursor);
    if (len > cursor.bytes.len - cursor.at) return error.Truncated;
    const pixels = cursor.bytes[cursor.at..][0..len];
    cursor.at += len;
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// All or nothing: both new planes are built with the target's allocator
/// before the panel changes, and the old ones are freed only after.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .panel) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    try readPayload(&board.panel, &cursor);
}

/// Read only into caller-owned detached storage. Hooks remain the target's.
pub fn readPayload(panel: anytype, cursor: *fields.Cursor) Error!void {
    @setEvalBranchQuota(4000);
    var copy = panel.*;
    try fields.readOver(cursor, &copy, wiring);
    try fields.readOver(cursor, &copy.planes, buffers);
    const image = try readPlane(cursor);
    const glass = try readPlane(cursor);
    if (!cursor.done() or !fits(copy, image, glass)) return Error.BadValue;
    const allocator = panel.planes.allocator;
    copy.planes.image = try build(@TypeOf(copy.planes.image), allocator, image);
    errdefer if (copy.planes.image.pixels.len != 0) allocator.free(copy.planes.image.pixels);
    copy.planes.glass = try build(@TypeOf(copy.planes.glass), allocator, glass);
    panel.planes.deinit();
    panel.* = copy;
    // The planes the load built record for whoever owns the panel now.
    panel.planes.image.obs = panel.planes.obs;
    panel.planes.glass.obs = panel.planes.obs;
}

fn fits(panel: anytype, image: Raw, glass: Raw) bool {
    const shape = panel.planes.geometry;
    if (shape.width == 0 or shape.height == 0 or shape.width > max_side or shape.height > max_side) return false;
    if (panel.register_count > panel.registers.len or
        panel.burst.len > panel.burst.buf.len or
        panel.burst.pos > panel.burst.len) return false;
    if (!loadAreaFits(panel) or !validPixelsPerWord(panel.pixels_per_word)) return false;
    if ((image.pixels.len == 0) != (glass.pixels.len == 0)) return false;
    return planeFits(shape, image) and planeFits(shape, glass);
}

fn loadAreaFits(panel: anytype) bool {
    // During a partial new header, load_left still belongs to the old header.
    const first_pixel: u32 = switch (panel.command orelse return true) {
        .load_area => wire.arg.load_first_pixel,
        .load_img => wire.arg.load_img_first_pixel,
        else => return true,
    };
    if (panel.data_index < first_pixel) return true;
    const area = @as(u32, panel.load_width) * panel.load_height;
    if (panel.load_left > area or panel.loaded_pixels > area) return false;
    return panel.load_left == 0 or panel.load_width != 0;
}

fn validPixelsPerWord(ppw: u16) bool {
    return switch (ppw) {
        2, 4, 5, 8 => true,
        else => false,
    };
}

fn planeFits(shape: anytype, plane: Raw) bool {
    if (plane.pixels.len == 0) return plane.width == 0 and plane.height == 0;
    if (plane.width != shape.width or plane.height != shape.height) return false;
    return plane.pixels.len == @as(usize, plane.width) * plane.height;
}

fn build(comptime Buffer: type, allocator: std.mem.Allocator, raw: Raw) error{OutOfMemory}!Buffer {
    if (raw.pixels.len == 0) return .{};
    const pixels = try allocator.dupe(u8, raw.pixels);
    return .{ .width = raw.width, .height = raw.height, .pixels = pixels };
}

const Stand = struct { panel: eink.Panel };

fn fresh(width: u16, height: u16) Stand {
    var board: Stand = .{ .panel = eink.Panel.init() };
    board.panel.planes.allocator = std.testing.allocator;
    board.panel.planes.geometry = .{ .width = width, .height = height };
    return board;
}

fn busy() Stand {
    var board = fresh(4, 3);
    _ = board.panel.planes.ready();
    board.panel.planes.image.set(1, 2, 0xA0);
    board.panel.planes.glass.set(3, 0, 0x5F);
    board.panel.vcom_mv = 1500;
    board.panel.register_count = 2;
    board.panel.refreshes = 6;
    board.panel.data_index = 70_000;
    board.panel.display_args[4] = 2;
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

var repaints: u32 = 0;
fn repaint(context: *anyopaque) void {
    _ = context;
    repaints += 1;
}

test "a panel with pixels round-trips, keeps its hook, and leaks nothing" {
    var board = busy();
    defer board.panel.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var target = fresh(2, 2);
    defer target.panel.deinit();
    _ = target.panel.planes.ready();
    target.panel.refresh_hook = .{ .context = &target, .refreshFn = repaint };
    try load(&target, list.written());
    try std.testing.expect(target.panel.refresh_hook != null);
    try std.testing.expectEqual(@as(u8, 0xA0), target.panel.planes.image.pixel(1, 2));
    try std.testing.expectEqual(@as(u8, 0x5F), target.panel.planes.glass.pixel(3, 0));
    try std.testing.expectEqual(@as(u16, 1500), target.panel.vcom_mv);
    try std.testing.expectEqual(@as(u32, 70_000), target.panel.data_index);
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try saved(&target, &again);
    try std.testing.expectEqualSlices(u8, list.written(), again.written());
}

test "a plane that misses the geometry or a register count past the slots is BadValue" {
    var board = busy();
    defer board.panel.deinit();
    var target = fresh(2, 2);
    defer target.panel.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    board.panel.planes.geometry = .{ .width = 5, .height = 3 };
    try saved(&board, &list);
    try std.testing.expectError(error.BadValue, load(&target, list.written()));
    board.panel.planes.geometry = .{ .width = 4, .height = 3 };
    board.panel.register_count = board.panel.registers.len + 1;
    list.clearRetainingCapacity();
    try saved(&board, &list);
    try std.testing.expectError(error.BadValue, load(&target, list.written()));
    try std.testing.expectEqual(@as(u32, 0), target.panel.refreshes);
    try std.testing.expectEqual(@as(u16, 2), target.panel.planes.geometry.width);
}

test "a missing section or a cut payload leaves the panel untouched" {
    var target = fresh(2, 2);
    defer target.panel.deinit();
    target.panel.stray = 9;
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    try std.testing.expectError(error.Missing, load(&target, list.written()));
    var board = busy();
    defer board.panel.deinit();
    list.clearRetainingCapacity();
    try saved(&board, &list);
    try std.testing.expect(std.meta.isError(load(&target, list.written()[0 .. list.written().len - 1])));
    try std.testing.expectEqual(@as(u32, 9), target.panel.stray);
}
