//! RSIP-E50D peripheral state and telemetry in a board snapshot (RA8EMU-1595).
//!
//! Skips only the `nonsecure_flag` bus wiring pointer and zeroes unused tail
//! entries in `offsets[offset_count..]` so snapshot output is deterministic.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const periph_rsip = @import("ra8_chip").periph.rsip;

pub const Error = file.Error || fields.Error || error{Missing};

const wiring = .{"nonsecure_flag"};

pub fn save(board: anytype, writer: anytype) !void {
    const copy = normalized(board.rsip);
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.writeExcept(&counter.writer, copy, wiring);
    try file.writeSectionHeader(writer, .rsip, counter.fullCount());
    try fields.writeExcept(writer, copy, wiring);
}

/// All-or-nothing decode: preserves live `nonsecure_flag` wiring.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .rsip) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.rsip;
    try fields.readOver(&cursor, &copy, wiring);
    if (!cursor.done() or copy.offset_count > copy.offsets.len) return Error.BadValue;
    board.rsip = copy;
}

fn normalized(unit: anytype) @TypeOf(unit) {
    var copy = unit;
    const used = @min(copy.offset_count, copy.offsets.len);
    for (copy.offsets[used..]) |*entry| {
        entry.* = .{ .offset = 0 };
    }
    return copy;
}

const TestStand = struct { rsip: periph_rsip.Rsip = .{} };

test "RSIP snapshot round-trips telemetry and strict flag while keeping nonsecure_flag wiring" {
    var ns_a: bool = true;
    var ns_b: bool = false;
    var src: TestStand = .{};
    src.rsip.nonsecure_flag = &ns_a;
    src.rsip.strict = true;
    _ = src.rsip.read(periph_rsip.win_base + 0x10, 4);
    src.rsip.write(periph_rsip.win_base + 0x20, 2, 0xBEEF);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try file.writeHeader(&out.writer);
    try save(&src, &out.writer);

    var dst: TestStand = .{};
    dst.rsip.nonsecure_flag = &ns_b;
    try load(&dst, out.written());

    try std.testing.expect(dst.rsip.strict);
    try std.testing.expectEqual(@as(u64, 1), dst.rsip.reads);
    try std.testing.expectEqual(@as(u64, 1), dst.rsip.writes);
    try std.testing.expectEqual(@as(u32, 0xBEEF), dst.rsip.last_write_value);
    try std.testing.expectEqual(@as(usize, 2), dst.rsip.offset_count);
    try std.testing.expectEqual(&ns_b, dst.rsip.nonsecure_flag.?);

    var again: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer again.deinit();
    try file.writeHeader(&again.writer);
    try save(&dst, &again.writer);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "RSIP snapshot load refuses out-of-range offset_count atomically" {
    var src: TestStand = .{};
    src.rsip.offset_count = periph_rsip.max_tracked_offsets + 1;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try file.writeHeader(&out.writer);
    try save(&src, &out.writer);

    var dst: TestStand = .{};
    dst.rsip.reads = 9;
    try std.testing.expectError(Error.BadValue, load(&dst, out.written()));
    try std.testing.expectEqual(@as(u64, 9), dst.rsip.reads);
}
