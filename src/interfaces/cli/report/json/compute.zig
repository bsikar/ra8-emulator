//! The `compute` object of `--report json` (RA8EMU-377): what the Ethos-U55
//! NPU was asked to do, what it moved, and every kick it refused, the same
//! facts report/compute.zig prints. Every key is always present, zero on a
//! part without the NPU or a run that never touched it.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_run = @import("run.zig");
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// The `compute` object, keyed inside the document after `analog`.
pub fn section(j: anytype, board: *Board) !void {
    const unit = &board.npu;
    try j.open("compute", '{');
    try j.field("touched", !unit.quiet());
    try j.field("reads", unit.reads);
    try j.field("writes", unit.writes);
    try j.field("jobs", unit.jobs);
    try j.field("moved", unit.moved);
    try j.field("last_op", if (unit.last_op) |op| op.label() else null);
    try j.field("last_bytes", unit.last_bytes);
    try j.field("last_check", unit.last_check);
    try j.field("refused_unknown_ops", unit.unknown_ops);
    try j.field("refused_malformed", unit.malformed);
    try j.field("refused_unmapped_region", unit.unmapped_region);
    try j.field("faulted_unreachable", unit.unreachable_memory);
    try j.field("in_place", unit.in_place);
    try j.field("short_jobs", unit.short_jobs);
    try j.field("short_bytes", unit.short_bytes);
    try j.field("refused_id_status_stores", unit.faked);
    const vela = unit.vela;
    try j.open("vela", '{');
    try j.field("kicks", vela.kicks());
    try j.field("jobs", vela.jobs);
    try j.field("moved", vela.moved);
    try j.field("cycles", vela.cycles);
    try j.field("ops", vela.ops);
    try j.field("macs", vela.macs);
    try j.field("refused_unmodelled", vela.unmodelled);
    try j.field("refused_malformed", vela.malformed);
    try j.field("faulted", vela.refused);
    try j.close('}');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn render(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1 });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "a quiet board has every compute key and an untouched NPU" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const compute = doc.value.object.get("compute").?;
    const keys = [_][]const u8{
        "touched",
        "reads",
        "writes",
        "jobs",
        "moved",
        "last_op",
        "last_bytes",
        "last_check",
        "refused_unknown_ops",
        "refused_malformed",
        "refused_unmapped_region",
        "faulted_unreachable",
        "in_place",
        "short_jobs",
        "short_bytes",
        "refused_id_status_stores",
        "vela",
    };
    for (keys) |key| {
        try std.testing.expect(compute.object.get(key) != null);
    }
    try std.testing.expect(!compute.object.get("touched").?.bool);
    try std.testing.expect(compute.object.get("last_op").? == .null);
    const vela = compute.object.get("vela").?;
    for ([_][]const u8{
        "kicks",
        "jobs",
        "moved",
        "cycles",
        "ops",
        "macs",
        "refused_unmodelled",
        "refused_malformed",
        "faulted",
    }) |key| {
        try std.testing.expect(vela.object.get(key) != null);
    }
}

test "NPU job counts carry through" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.npu.jobs = 2;
    fix.board.npu.moved = 64;
    fix.board.npu.vela.jobs = 1;
    fix.board.npu.vela.cycles = 1459145;
    fix.board.npu.vela.ops = 82;
    fix.board.npu.vela.macs = 338912256;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const compute = doc.value.object.get("compute").?;
    try std.testing.expectEqual(@as(i64, 2), compute.object.get("jobs").?.integer);
    try std.testing.expectEqual(@as(i64, 64), compute.object.get("moved").?.integer);
    const vela = compute.object.get("vela").?.object;
    try std.testing.expectEqual(@as(i64, 1459145), vela.get("cycles").?.integer);
    try std.testing.expectEqual(@as(i64, 82), vela.get("ops").?.integer);
    try std.testing.expectEqual(@as(i64, 338912256), vela.get("macs").?.integer);
}
