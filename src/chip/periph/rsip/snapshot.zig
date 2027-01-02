//! The board's RSIP-E50D unit in a snapshot (RA8EMU-1592): behavioral crypto
//! state, DRBG position, key vault slots, device security latches, and access
//! telemetry as one `rsip` section (kind 40).
//!
//! Not saved, because it is wiring: `nonsecure_flag` (pointer into `Board.bus`).
//! A load preserves the target board's own pointer.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

const wiring = .{"nonsecure_flag"};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.writeExcept(&counter.writer, board.rsip, wiring);
    try file.writeSectionHeader(writer, .rsip, counter.fullCount());
    try fields.writeExcept(writer, board.rsip, wiring);
}

/// All or nothing: RSIP state changes only once the whole section decodes cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .rsip) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.rsip;
    try fields.readOver(&cursor, &copy, wiring);
    if (!cursor.done()) return Error.BadValue;
    if (copy.offset_count > copy.offsets.len) return Error.BadValue;
    board.rsip = copy;
}

const test_rsip = chip_root.periph.rsip;
const test_file = ra8_snapshot.file;
const test_section = @This();

const Stand = struct { rsip: test_rsip.Rsip };

fn busy() Stand {
    var board: Stand = .{ .rsip = test_rsip.Rsip.init() };
    board.rsip.write(test_rsip.win_base + test_rsip.regs.off.ctrl, 4, test_rsip.regs.ctrl_mask.enable);
    board.rsip.write(
        test_rsip.win_base + test_rsip.regs.off.ctrl,
        4,
        test_rsip.regs.ctrl_mask.enable | test_rsip.regs.ctrl_mask.bist,
    );
    _ = board.rsip.read(test_rsip.win_base + test_rsip.regs.off.rnd_data, 4);
    _ = board.rsip.read(test_rsip.win_base + test_rsip.regs.off.rnd_data, 4);
    board.rsip.write(test_rsip.win_base + test_rsip.regs.off.life_state, 4, 2);
    board.rsip.write(test_rsip.win_base + test_rsip.regs.off.oem_bl_ver, 4, 7);
    board.rsip.kv_slots[3][0] = 0xAB;
    board.rsip.kv_occupied = 1 << 3;
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_section.save(board, &list.writer);
}

test "a busy RSIP round-trips byte for byte and preserves DRBG stream position" {
    const board = busy();
    var first = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer first.deinit();
    try saved(&board, &first);

    var fresh: Stand = .{ .rsip = test_rsip.Rsip.init() };
    try test_section.load(&fresh, first.written());
    var second = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer second.deinit();
    try saved(&fresh, &second);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
    try std.testing.expectEqual(@as(u32, 2), fresh.rsip.life_state);
    try std.testing.expectEqual(@as(u32, 7), fresh.rsip.oem_bl_ver);
    try std.testing.expectEqual(@as(u8, 0xAB), fresh.rsip.kv_slots[3][0]);

    var live = busy();
    const expected_next = live.rsip.read(test_rsip.win_base + test_rsip.regs.off.rnd_data, 4);
    const restored_next = fresh.rsip.read(test_rsip.win_base + test_rsip.regs.off.rnd_data, 4);
    try std.testing.expectEqual(expected_next, restored_next);
}

test "RSIP snapshot load preserves target nonsecure_flag wiring and rejects truncation" {
    const board = busy();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&board, &bytes);

    var ns_flag: bool = true;
    var target: Stand = .{ .rsip = test_rsip.Rsip.init() };
    target.rsip.nonsecure_flag = &ns_flag;
    try test_section.load(&target, bytes.written());
    try std.testing.expectEqual(@as(?*const bool, &ns_flag), target.rsip.nonsecure_flag);

    var untouched: Stand = .{ .rsip = test_rsip.Rsip.init() };
    try std.testing.expect(std.meta.isError(test_section.load(&untouched, bytes.written()[0 .. bytes.written().len - 4])));
    try std.testing.expectEqual(@as(u32, 0), untouched.rsip.life_state);
}
