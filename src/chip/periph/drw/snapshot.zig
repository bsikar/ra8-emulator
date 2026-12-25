//! The board's DRW 2D engine in a snapshot (RA8EMU-667): registers,
//! texture source, edge limiters, both caches and counters, as one `raster`
//! section.
//!
//! Not saved, because it is wiring: `domain` (the power domain controller
//! the board points it at) and `memory` (the guest memory handle the board
//! attaches). A load keeps the target board's own.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

const wiring = .{ "domain", "memory" };

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.writeExcept(&counter.writer, board.raster, wiring);
    try file.writeSectionHeader(writer, .raster, counter.fullCount());
    try fields.writeExcept(writer, board.raster, wiring);
}

/// All or nothing: the engine changes only once the whole section read
/// cleanly and the pixel cache's use count fits its cells.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .raster) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.raster;
    try fields.readOver(&cursor, &copy, wiring);
    const cache = copy.pixel_cache;
    if (!cursor.done() or cache.used > cache.cells.len) return Error.BadValue;
    if (copy.texture.palette.cursor >= copy.texture.palette.entries.len) return Error.BadValue;
    for (cache.cells[0..cache.used]) |cell| {
        if (cell.bytes == 0 or cell.bytes > 4) return Error.BadValue;
    }
    board.raster = copy;
}

const drw = chip_root.periph.drw;

const pdctr = chip_root.periph.pdctr;

const prcr = chip_root.periph.prcr;

const test_file = ra8_snapshot.file;

const test_raster = @This();

const Stand = struct { raster: drw.Drw };

fn guard() prcr.Prcr {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.unlockWord(pdctr.guard));
    return unit;
}

fn busy(domain: *const pdctr.Pdctr) Stand {
    var board: Stand = .{ .raster = drw.Drw.init(domain) };
    board.raster.control = 0x11;
    board.raster.pitch = 0x0400_0400;
    board.raster.renders = 7;
    board.raster.pixels = 1 << 20;
    board.raster.texture.texpitch = 512;
    board.raster.limits.edges[1].xadd = -3;
    board.raster.pixel_cache.enabled = true;
    board.raster.pixel_cache.used = 0;
    board.raster.last_decline = .unpowered;
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_raster.save(board, &list.writer);
}

test "a busy engine round-trips and the fresh one keeps its domain" {
    const lock = guard();
    var domain = pdctr.Pdctr.init(&lock, .graphics);
    var other = pdctr.Pdctr.init(&lock, .graphics);
    const board = busy(&domain);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var fresh: Stand = .{ .raster = drw.Drw.init(&other) };
    try test_raster.load(&fresh, list.written());
    try std.testing.expect(fresh.raster.domain == &other);
    try std.testing.expectEqual(@as(u32, 7), fresh.raster.renders);
    try std.testing.expectEqual(@as(i32, -3), fresh.raster.limits.edges[1].xadd);
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try saved(&fresh, &again);
    try std.testing.expectEqualSlices(u8, list.written(), again.written());
}

test "a pixel cache count past its cells is BadValue and nothing changes" {
    const lock = guard();
    var domain = pdctr.Pdctr.init(&lock, .graphics);
    var board = busy(&domain);
    board.raster.pixel_cache.used = board.raster.pixel_cache.cells.len + 1;
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var fresh: Stand = .{ .raster = drw.Drw.init(&domain) };
    try std.testing.expectError(error.BadValue, test_raster.load(&fresh, list.written()));
    try std.testing.expectEqual(@as(u32, 0), fresh.raster.renders);
}

test "a missing section or a cut payload leaves the engine untouched" {
    const lock = guard();
    var domain = pdctr.Pdctr.init(&lock, .graphics);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try test_file.writeHeader(&list.writer);
    var fresh: Stand = .{ .raster = drw.Drw.init(&domain) };
    fresh.raster.faults = 9;
    try std.testing.expectError(error.Missing, test_raster.load(&fresh, list.written()));
    const board = busy(&domain);
    list.clearRetainingCapacity();
    try saved(&board, &list);
    try std.testing.expect(std.meta.isError(test_raster.load(&fresh, list.written()[0 .. list.written().len - 1])));
    try std.testing.expectEqual(@as(u32, 9), fresh.raster.faults);
}

test "snapshot load refuses invalid pixel cache cell width or CLUT cursor" {
    const g = guard();
    const domain = pdctr.Pdctr.init(&g, .graphics);
    var src = busy(&domain);
    src.raster.pixel_cache.used = 1;
    src.raster.pixel_cache.cells[0] = .{ .at = 0x2200_0000, .bytes = 5, .value = 0 };
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try test_file.writeHeader(&out.writer);
    try test_raster.save(&src, &out.writer);

    var dst: Stand = .{ .raster = drw.Drw.init(&domain) };
    try std.testing.expectError(test_raster.Error.BadValue, test_raster.load(&dst, out.written()));

    src.raster.pixel_cache.cells[0].bytes = 4;
    src.raster.texture.palette.cursor = 256;
    out.clearRetainingCapacity();
    try test_file.writeHeader(&out.writer);
    try test_raster.save(&src, &out.writer);
    try std.testing.expectError(test_raster.Error.BadValue, test_raster.load(&dst, out.written()));
}
