//! The `sd` entry of the `dumps` object (RA8EMU-391): the `--dump-sd` card
//! block, the same rows report/dumps.zig prints. Rows of nothing but zeros
//! are counted rather than listed, as the text does; each kept row is its
//! byte offset and its bytes as one lowercase hex string.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_mod = @import("json.zig");
const ra8_board = @import("ra8_board");
const sd_dump = @import("ra8_components").sd_card.dump;
const sd_image = @import("ra8_components").sd_card.image;
const test_board = @import("test_board.zig");

/// The card shape, for tests that build a card to read back.
pub const geometry = sd_image.geometry;

/// Null unless `--dump-sd` asked; `on_card` false when the card is shorter.
pub fn block(j: anytype, board: *Board, asked: ?u32) !void {
    const index = asked orelse return j.field("sd", null);
    var bytes: sd_image.Block = undefined;
    const on_card = board.sd.img.read(index, &bytes);
    try j.open("sd", '{');
    try j.field("block", index);
    try j.field("on_card", on_card);
    try j.open("rows", '[');
    var dropped: usize = 0;
    var offset: usize = 0;
    while (on_card and offset < bytes.len) : (offset += sd_dump.row_bytes) {
        const row = bytes[offset..@min(offset + sd_dump.row_bytes, bytes.len)];
        if (sd_dump.blank(row)) {
            dropped += 1;
            continue;
        }
        var hex: [2 * sd_dump.row_bytes]u8 = undefined;
        try j.open(null, '{');
        try j.field("offset", offset);
        try j.field("hex", try std.fmt.bufPrint(&hex, "{x}", .{row}));
        try j.close('}');
    }
    try j.close(']');
    try j.field("zero_rows", dropped);
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn render(board: *ra8_board.board.Board, asked: ?u32, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    var j = json_mod.Json(@TypeOf(&buf.writer)).init(&buf.writer);
    try j.open(null, '{');
    try block(&j, board, asked);
    try j.close('}');
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "no --dump-sd writes null" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, null, &buf);
    defer doc.deinit();
    try std.testing.expect(doc.value.object.get("sd").? == .null);
}

test "a block past the card is off the card with no rows" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, 0xFFFF_FFF0, &buf);
    defer doc.deinit();
    const sd = doc.value.object.get("sd").?.object;
    try std.testing.expectEqual(@as(i64, 0xFFFF_FFF0), sd.get("block").?.integer);
    try std.testing.expect(!sd.get("on_card").?.bool);
    try std.testing.expectEqual(@as(usize, 0), sd.get("rows").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 0), sd.get("zero_rows").?.integer);
}

test "a written block keeps its non-zero rows and counts the rest" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const bytes = try std.testing.allocator.alloc(u8, geometry.block_bytes * geometry.csize_unit);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 0);
    bytes[geometry.block_bytes + 17] = 0xAB;
    try fix.board.sd.img.loadBytes(bytes);
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, 1, &buf);
    defer doc.deinit();
    const sd = doc.value.object.get("sd").?.object;
    try std.testing.expect(sd.get("on_card").?.bool);
    const rows = sd.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(@as(i64, 16), rows[0].object.get("offset").?.integer);
    try std.testing.expectEqualStrings("00ab0000000000000000000000000000", rows[0].object.get("hex").?.string);
    try std.testing.expectEqual(@as(i64, geometry.block_bytes / 16 - 1), sd.get("zero_rows").?.integer);
}
