//! The SD host controller's half of the `sd` snapshot section (RA8EMU-664,
//! RA8EMU-1104): its registers, the transfer in flight and its counters.
//!
//! Not saved, because it is wiring: `card`, the line to the card in the
//! slot. A load keeps the target's.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const Sdhi = @import("sdhi.zig").Sdhi;
const xfer = @import("xfer.zig");

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

const wiring = .{"card"};

pub fn write(writer: anytype, unit: *const Sdhi) !void {
    try fields.writeExcept(writer, unit.*, wiring);
}

/// `live` with the saved fields read over it. Nothing changes until the
/// caller stores the result.
pub fn read(cursor: *fields.Cursor, live: *const Sdhi) fields.Error!Sdhi {
    var unit = live.*;
    try fields.readOver(cursor, &unit, wiring);
    return unit;
}

/// Whether the transfer's word index lands inside a block.
pub fn fits(unit: *const Sdhi) bool {
    if (unit.data.phase == .none) return unit.data.word_idx <= xfer.words_per_block;
    return unit.data.word_idx < xfer.words_per_block;
}

const half = @This();

const test_fields = ra8_snapshot.fields;

const test_Sdhi = chip_root.periph.sdhi.Sdhi;

const sdhi_line = chip_root.periph.sdhi.line;

const test_xfer = chip_root.periph.sdhi.xfer;

test "the controller reads back over a fresh unit and keeps its card line" {
    var unit = test_Sdhi.init();
    unit.regs[2] = 0xDEAD;
    unit.reads = 3;
    unit.app_pending = true;
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try half.write(&out.writer, &unit);

    var slot: u8 = 0;
    var fresh = test_Sdhi.init();
    fresh.card = .{ .context = &slot, .vtable = sdhi_line.absent.vtable };
    var cursor: test_fields.Cursor = .{ .bytes = out.written() };
    const t_read = try half.read(&cursor, &fresh);
    try std.testing.expect(cursor.done());
    try std.testing.expect(half.fits(&t_read));
    try std.testing.expectEqual(@as(u32, 0), fresh.reads);
    try std.testing.expectEqual(@as(u32, 0xDEAD), t_read.regs[2]);
    try std.testing.expectEqual(@as(u32, 3), t_read.reads);
    try std.testing.expect(t_read.app_pending);
    try std.testing.expect(t_read.card.context == @as(*anyopaque, &slot));
}

test "a cut payload is Truncated" {
    var unit = test_Sdhi.init();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try half.write(&out.writer, &unit);
    var cursor: test_fields.Cursor = .{ .bytes = out.written()[0 .. out.written().len - 1] };
    try std.testing.expectError(error.Truncated, half.read(&cursor, &unit));
}

test "a word index past a block does not fit" {
    var unit = test_Sdhi.init();
    unit.data.word_idx = test_xfer.words_per_block;
    try std.testing.expect(half.fits(&unit));
    unit.data.word_idx = test_xfer.words_per_block + 1;
    try std.testing.expect(!half.fits(&unit));
}

test "fits rejects word_idx equal to words_per_block during an active phase" {
    var unit = test_Sdhi.init();
    unit.data.phase = .read;
    unit.data.word_idx = test_xfer.words_per_block - 1;
    try std.testing.expect(half.fits(&unit));
    unit.data.word_idx = test_xfer.words_per_block;
    try std.testing.expect(!half.fits(&unit));
    unit.data.phase = .write;
    try std.testing.expect(!half.fits(&unit));
}
