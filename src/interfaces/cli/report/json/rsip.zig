//! The `rsip` object of `--report json`: observable telemetry for the
//! unmodelled RSIP-E50D aperture (0x403B_0000..0x403B_0FFF and NS alias).
//! Every key is always present so crypto/TRNG validation tooling can reject
//! any run that touched the unmodelled aperture.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_run = @import("run.zig");
const periph_rsip = @import("ra8_chip").periph.rsip;
const test_board = @import("test_board.zig");

/// Emit the `rsip` object, keyed inside the document after `compute`.
pub fn section(j: anytype, board: *const Board) !void {
    const unit = &board.rsip;
    try j.open("rsip", '{');
    try j.field("touched", !unit.quiet());
    try j.field("strict", unit.strict);
    try j.field("reads", unit.reads);
    try j.field("writes", unit.writes);
    try j.field("ns_reads", unit.ns_reads);
    try j.field("ns_writes", unit.ns_writes);
    try j.field("faulted_reads", unit.faulted_reads);
    try j.field("faulted_writes", unit.faulted_writes);
    try j.field("ops_executed", unit.ops_executed);
    try j.field("unmodelled_ops", unit.unmodelled_ops);
    try j.field("distinct_offsets", unit.distinctOffsets());
    try j.field("overflow_offsets", unit.overflow_offsets);
    try j.open("offsets", '[');
    for (unit.trackedOffsets()) |entry| {
        try j.open(null, '{');
        try j.field("offset", entry.offset);
        try j.field("address", periph_rsip.win_base + entry.offset);
        try j.field("reads", entry.reads);
        try j.field("writes", entry.writes);
        try j.field("ns_reads", entry.ns_reads);
        try j.field("ns_writes", entry.ns_writes);
        try j.field("last_width", entry.last_width);
        try j.field("last_write_value", entry.last_write_value);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn render(board: *Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1 });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "a quiet board emits untouched rsip telemetry with empty offsets" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const obj = doc.value.object.get("rsip").?.object;
    try std.testing.expect(!obj.get("touched").?.bool);
    try std.testing.expect(!obj.get("strict").?.bool);
    try std.testing.expectEqual(@as(i64, 0), obj.get("reads").?.integer);
    try std.testing.expectEqual(@as(i64, 0), obj.get("writes").?.integer);
    try std.testing.expectEqual(@as(usize, 0), obj.get("offsets").?.array.items.len);
}

test "rsip telemetry and offsets flow into the json report" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.rsip.strict = true;
    _ = fix.board.rsip.read(periph_rsip.win_base + 0x20, 4);
    fix.board.rsip.write(periph_rsip.win_base + 0x1000_0020, 4, 0x1234_5678);
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const obj = doc.value.object.get("rsip").?.object;
    try std.testing.expect(obj.get("touched").?.bool);
    try std.testing.expect(obj.get("strict").?.bool);
    try std.testing.expectEqual(@as(i64, 1), obj.get("reads").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("writes").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("ns_writes").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("faulted_reads").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("faulted_writes").?.integer);
    const items = obj.get("offsets").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(i64, 0x403B_0020), items[0].object.get("address").?.integer);
    try std.testing.expectEqual(@as(i64, 0x1234_5678), items[0].object.get("last_write_value").?.integer);
}
