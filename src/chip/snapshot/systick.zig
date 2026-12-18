//! The run's two SysTick time bases in a snapshot (RA8EMU-694): the secure
//! base and the Non-secure one at the SCS alias, secure first, as one
//! `systick` section. They live beside the board, not in it, so the board
//! section (RA8EMU-688) does not carry them.
//!
//! Not saved, because the run sets them when it is built: `per_chunk` and
//! `words`. A load keeps the target's own.
const std = @import("std");

const Clocks = @import("../periph/clocks.zig").Clocks;
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

const wiring = .{ "per_chunk", "words" };

pub fn save(bases: [2]*const Clocks, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(bases, &counter.writer);
    try file.writeSectionHeader(writer, .systick, counter.fullCount());
    try body(bases, writer);
}

fn body(bases: [2]*const Clocks, writer: anytype) !void {
    for (bases) |base| {
        try fields.writeExcept(writer, base.*, wiring);
    }
}

/// All or nothing: neither base changes until both read cleanly.
pub fn load(bases: [2]*Clocks, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .systick) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copies = .{ bases[0].*, bases[1].* };
    try fields.readOver(&cursor, &copies[0], wiring);
    try fields.readOver(&cursor, &copies[1], wiring);
    if (!cursor.done()) return Error.BadValue;
    bases[0].* = copies[0];
    bases[1].* = copies[1];
}

const clocks = chip_root.periph.clocks;

const test_file = ra8_snapshot.file;

const test_section = @This();

fn running() [2]clocks.Clocks {
    var secure: clocks.Clocks = .{};
    secure.elapsed = 1 << 34;
    secure.cycles = 12_345;
    secure.ticks = 77;
    secure.pends = 70;
    secure.collapsed = 3;
    secure.rearms = 2;
    secure.restart = true;
    var non_secure: clocks.Clocks = .{ .words = clocks.Words.non_secure };
    non_secure.elapsed = 9_000;
    non_secure.ticks = 4;
    return .{ secure, non_secure };
}

fn saved(bases: *const [2]clocks.Clocks, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_section.save(.{ &bases[0], &bases[1] }, &list.writer);
}

test "both time bases round-trip byte for byte" {
    const bases = running();
    var first = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer first.deinit();
    try saved(&bases, &first);

    var fresh: [2]clocks.Clocks = .{ .{}, .{ .words = clocks.Words.non_secure } };
    try test_section.load(.{ &fresh[0], &fresh[1] }, first.written());
    var second = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer second.deinit();
    try saved(&fresh, &second);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
    try std.testing.expectEqual(@as(u64, 1 << 34), fresh[0].elapsed);
    try std.testing.expect(fresh[0].restart);
    try std.testing.expectEqual(@as(u64, 4), fresh[1].ticks);
}

test "the target keeps its own words and chunk" {
    const bases = running();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&bases, &bytes);

    var target: [2]clocks.Clocks = .{ .{ .per_chunk = 8 }, .{ .words = clocks.Words.non_secure, .per_chunk = 8 } };
    try test_section.load(.{ &target[0], &target[1] }, bytes.written());
    try std.testing.expectEqual(@as(u32, 8), target[0].per_chunk);
    try std.testing.expectEqual(clocks.Words.non_secure.csr, target[1].words.csr);
    try std.testing.expectEqual(@as(u64, 77), target[0].ticks);
}

test "a short section leaves both bases untouched" {
    const bases = running();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try test_file.writeHeader(&bytes.writer);
    var whole = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer whole.deinit();
    try test_section.save(.{ &bases[0], &bases[1] }, &whole.writer);
    const header_len = whole.written().len - sectionBody(&bases);
    try test_file.writeSectionHeader(&bytes.writer, .systick, 9);
    try bytes.writer.writeAll(whole.written()[header_len .. header_len + 9]);

    var target: [2]clocks.Clocks = .{ .{}, .{} };
    try std.testing.expectError(error.Truncated, test_section.load(.{ &target[0], &target[1] }, bytes.written()));
    try std.testing.expectEqual(@as(u64, 0), target[0].elapsed);
    try std.testing.expectEqual(@as(u64, 0), target[1].ticks);
}

fn sectionBody(bases: *const [2]clocks.Clocks) usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    for (bases) |base| {
        ra8_snapshot.fields.writeExcept(&counter.writer, base, .{ "per_chunk", "words" }) catch |err| {
            @panic(@errorName(err));
        };
    }
    return @intCast(counter.fullCount());
}
