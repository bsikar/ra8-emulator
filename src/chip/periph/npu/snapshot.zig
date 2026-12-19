//! The board's NPU in a snapshot (RA8EMU-685): registers, the STATUS this
//! model computes, job and fault counters, the last op, the Vela counters and
//! the pending interrupt, as one `npu` section.
//!
//! Not saved, because it is wiring: `memory` (the guest memory handle the
//! board attaches). A load keeps the target board's own.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

const wiring = .{"memory"};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.writeExcept(&counter.writer, board.npu, wiring);
    try file.writeSectionHeader(writer, .npu, counter.fullCount());
    try fields.writeExcept(writer, board.npu, wiring);
}

/// All or nothing: the NPU changes only once the whole section read cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .npu) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.npu;
    try fields.readOver(&cursor, &copy, wiring);
    if (!cursor.done()) return Error.BadValue;
    board.npu = copy;
}

// --- tests ---

const test_npu = chip_root.periph.npu;

const Store = chip_root.core.cpu.memory.store.Store;

const Guest = chip_root.core.cpu.memory.guest.Guest;

const test_file = ra8_snapshot.file;

const test_section = @This();

const Stand = struct { npu: test_npu.Npu };

fn busy() Stand {
    var board: Stand = .{ .npu = test_npu.Npu.init() };
    board.npu.reg[3] = 0xCAFE_0001;
    board.npu.state = 0x0000_0004;
    board.npu.jobs = 5;
    board.npu.moved = 4096;
    board.npu.last_op = .add_constant;
    board.npu.last_bytes = 64;
    board.npu.malformed = 2;
    board.npu.vela.jobs = 3;
    board.npu.vela.moved = 1 << 33;
    board.npu.npu_active_cycles = 1234;
    board.npu.npu_stall_cycles = 567;
    board.npu.reads = 11;
    board.npu.due_irq = true;
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_section.save(board, &list.writer);
}

test "a busy NPU round-trips byte for byte" {
    const board = busy();
    var first = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer first.deinit();
    try saved(&board, &first);

    var fresh: Stand = .{ .npu = test_npu.Npu.init() };
    try test_section.load(&fresh, first.written());
    var second = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer second.deinit();
    try saved(&fresh, &second);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
    try std.testing.expectEqual(@as(u64, 1 << 33), fresh.npu.vela.moved);
    try std.testing.expectEqual(@as(u64, 1234), fresh.npu.npu_active_cycles);
    try std.testing.expectEqual(@as(u64, 567), fresh.npu.npu_stall_cycles);
    try std.testing.expectEqual(chip_root.periph.npu.cmd.Op.add_constant, fresh.npu.last_op.?);
    try std.testing.expect(fresh.npu.due_irq);
}

test "the target keeps its own memory handle" {
    const board = busy();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&board, &bytes);

    var store = try Store.init(null);
    const memory: Guest = .{ .store = &store };
    var target: Stand = .{ .npu = test_npu.Npu.init() };
    target.npu.memory = memory;
    try test_section.load(&target, bytes.written());
    try std.testing.expect(target.npu.memory != null);
    try std.testing.expectEqual(@as(u32, 5), target.npu.jobs);
}

test "a missing or short section leaves the NPU alone" {
    var header = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer header.deinit();
    try test_file.writeHeader(&header.writer);
    var target: Stand = .{ .npu = test_npu.Npu.init() };
    try std.testing.expectError(error.Missing, test_section.load(&target, header.written()));

    const board = busy();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try saved(&board, &bytes);
    try std.testing.expect(std.meta.isError(test_section.load(&target, bytes.written()[0 .. bytes.written().len - 3])));
    try std.testing.expectEqual(@as(u32, 0), target.npu.jobs);
}
