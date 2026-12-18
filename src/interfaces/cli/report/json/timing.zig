//! The `timing` object of `--report json` (RA8EMU-383): the time base,
//! the idle seam and what the interrupt controller did with its pends.
//! Nothing feeds it on the Zig core, so the object is null.
const std = @import("std");

const clocks = @import("ra8_chip").periph.clocks;
const idle = @import("ra8_chip").core.idle;
const json_run = @import("run.zig");
const nvic = @import("ra8_chip").periph.nvic;
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// What the run's timing hooks accumulated, copied off the report Tally.
pub const Timing = struct {
    timebase: clocks.Clocks,
    seam: idle.Seam,
    interrupts: nvic.Nvic,
};

/// The `timing` object, or null when the run collected none of it.
pub fn section(j: anytype, found: ?*const Timing) !void {
    const of = found orelse return j.field("timing", null);
    const base = of.timebase;
    try j.open("timing", '{');
    try j.field("elapsed", base.elapsed);
    try j.field("dwt_cycles", base.cycles);
    try j.field("systick_periods", base.ticks);
    try j.field("systick_pended", base.pends);
    try j.field("collapsed_periods", base.collapsed);
    try j.field("systick_rearms", base.rearms);
    try j.open("idle", '{');
    try j.field("skipped_cycles", of.seam.skipped);
    try j.field("closures", of.seam.closures);
    try j.field("boundaries", of.seam.boundaries);
    try j.close('}');
    try controller(j, &of.interrupts);
    try j.close('}');
}

fn controller(j: anytype, interrupts: *const nvic.Nvic) !void {
    const why = interrupts.why;
    try j.open("interrupts", '{');
    try j.field("taken", interrupts.taken);
    try j.field("returned", interrupts.returned);
    try j.field("held", interrupts.held);
    try j.field("chained", interrupts.chained);
    try j.field("held_masked", why.masked);
    try j.field("held_outranked", why.outranked);
    try j.field("held_too_deep", why.deep);
    try j.field("held_no_vector", why.no_vector);
    try j.field("first_waiting", if (why.waiting != 0) why.waiting else null);
    try j.field("first_waiting_on", if (why.waiting != 0) why.winner else null);
    const standing = interrupts.standing;
    try j.open("pendsv_standing", '{');
    try j.field("boundaries", standing.boundaries);
    try j.field("entries", standing.entries);
    try j.field("unserved", standing.unserved());
    try j.field("worst_run", standing.worst);
    try j.close('}');
    const passed = interrupts.passed;
    try j.open("passed", '{');
    try j.field("losses", passed.losses);
    try j.field("first_loser", if (passed.quiet()) null else passed.loser);
    try j.field("first_winner", if (passed.quiet()) null else passed.winner);
    try j.field("starved", if (passed.quiet()) null else passed.starved);
    try j.field("longest", passed.longest);
    try j.close('}');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const json_timing = json_run.json_timing;
const Value = std.json.Value;

fn render(
    board: *ra8_board.board.Board,
    timing: ?*const json_timing.Timing,
    buf: *std.Io.Writer.Allocating,
) !std.json.Parsed(
    Value,
) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1, .timing = timing });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

fn quiet() json_timing.Timing {
    return .{
        .timebase = .{},
        .seam = .{},
        .interrupts = .{},
    };
}

test "a run with no timing hooks writes null" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, null, &buf);
    defer doc.deinit();
    try std.testing.expect(doc.value.object.get("timing").? == .null);
}

test "a quiet run writes every key with null first addresses" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const of = quiet();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &of, &buf);
    defer doc.deinit();
    const timing = doc.value.object.get("timing").?.object;
    for ([_][]const u8{ "elapsed", "dwt_cycles", "systick_periods", "idle", "interrupts" }) |key| {
        try std.testing.expect(timing.get(key) != null);
    }
    const interrupts = timing.get("interrupts").?.object;
    try std.testing.expect(interrupts.get("first_waiting").? == .null);
    try std.testing.expect(interrupts.get("passed").?.object.get("first_loser").? == .null);
}

test "counters carry the run's numbers" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var of = quiet();
    of.timebase.elapsed = 2000;
    of.timebase.cycles = 1500;
    of.timebase.ticks = 7;
    of.interrupts.taken = 6;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &of, &buf);
    defer doc.deinit();
    const timing = doc.value.object.get("timing").?.object;
    try std.testing.expectEqual(@as(i64, 2000), timing.get("elapsed").?.integer);
    try std.testing.expectEqual(@as(i64, 1500), timing.get("dwt_cycles").?.integer);
    try std.testing.expectEqual(@as(i64, 7), timing.get("systick_periods").?.integer);
    try std.testing.expectEqual(@as(i64, 6), timing.get("interrupts").?.object.get("taken").?.integer);
}
