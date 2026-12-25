//! The `cpu_load` object of `--report json` (RA8EMU-266): the table
//! `--cpu-load` prints, per core, from the same tracer and the same split
//! (src/session/rtos/report.zig). Null when `--cpu-load` was not given; a
//! core with no RTOS (`_tx_*` ABI) to trace is null inside it.
//!
//! Each owner carries its kind (`before`, `idle`, `thread`, `exception`),
//! its id (the thread's control block or the exception number; null for
//! `before` and `idle`), its name where one can be read, its instructions
//! and its share in permille, so a core's shares add up to exactly 1000.
const std = @import("std");

const json = @import("json.zig");
const json_run = @import("run.zig");
const names = @import("ra8_session").rtos.names;
const ra8_board = @import("ra8_board");
const ra8_session = @import("ra8_session");
const rtos_load = @import("ra8_session").rtos.load;
const rtos_report = @import("ra8_session").rtos.report;
const test_board = @import("test_board.zig");

/// The traced cores the load is read from.
pub const Load = struct {
    cpu0: ?rtos_report.Side = null,
    cpu1: ?rtos_report.Side = null,
    has_second: bool = true,
};

/// The `cpu_load` object, or null when no load was asked for.
pub fn section(j: anytype, found: ?*const Load) !void {
    const of = found orelse return j.field("cpu_load", null);
    try j.open("cpu_load", '{');
    try contents(j, of);
    try j.close('}');
}

/// The same per-core object as the report field, without its outer key.
pub fn document(out: anytype, found: *const Load) !void {
    var j = json.over(out);
    try j.open(null, '{');
    try contents(&j, found);
    try j.close('}');
    try out.writeByte('\n');
}

fn contents(j: anytype, found: *const Load) !void {
    try core(j, "cpu0", found.cpu0);
    if (found.has_second) try core(j, "cpu1", found.cpu1);
}

fn core(j: anytype, key: []const u8, side: ?rtos_report.Side) !void {
    const one = side orelse return j.field(key, null);
    const made = rtos_report.table(one.tracer);
    try j.open(key, '{');
    try j.field("instructions", made.total);
    try j.open("owners", '[');
    for (made.rows(), 0..) |slot, index| {
        try owner(j, slot, made.shares[index], one.memory);
    }
    try j.close(']');
    try j.open("other", '{');
    try j.field("instructions", made.other);
    try j.field("permille", made.shares[made.len]);
    try j.close('}');
    try j.close('}');
}

fn owner(j: anytype, slot: rtos_load.Slot, permille: u64, memory: anytype) !void {
    var buffer: [names.longest]u8 = undefined;
    const id: ?u32 = switch (slot.owner.kind) {
        .before, .idle => null,
        .thread, .exception => slot.owner.id,
    };
    try j.open(null, '{');
    try j.field("kind", @tagName(slot.owner.kind));
    try j.field("id", id);
    try j.field("name", rtos_report.ownerName(slot.owner, memory, &buffer));
    try j.field("instructions", slot.ticks);
    try j.field("permille", permille);
    try j.close('}');
}

const Fixture = test_board.Fixture;
const json_load = json_run.json_load;
const rtos_hook = ra8_session.step_hook.rtos.hook;
const Value = std.json.Value;

const thread_a: u32 = 0x2200_10F0;

/// Thread 0x2200_10F0 from 10 to 100, SysTick inside it for 10, then idle
/// to 200 after a switch to nothing: the load the text table prints too.
fn run(clock: *u64) rtos_hook.Tracer {
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC, .now = clock };
    clock.* = 10;
    tracer.onStore(0x2200_1ABC, 4, thread_a);
    clock.* = 40;
    tracer.trace.exception(0, clock.*, .enter, 15);
    clock.* = 50;
    tracer.trace.exception(0, clock.*, .leave, 15);
    clock.* = 100;
    return tracer;
}

fn render(board: *ra8_board.board.Board, load: ?*const json_load.Load, buf: *std.Io.Writer.Allocating) !std.json.Parsed(
    Value,
) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1, .load = load });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "no --cpu-load writes null" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, null, &buf);
    defer doc.deinit();
    try std.testing.expect(doc.value.object.get("cpu_load").? == .null);
}

test "a core with nothing traced is null inside the object" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &.{}, &buf);
    defer doc.deinit();
    const load = doc.value.object.get("cpu_load").?.object;
    try std.testing.expect(load.get("cpu0").? == .null);
    try std.testing.expect(load.get("cpu1").? == .null);
}

test "the known run's owners, instructions and permille" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var clock: u64 = 0;
    const tracer = run(&clock);
    const load = json_load.Load{ .cpu0 = .{ .tracer = &tracer, .memory = .{ .guest = fix.memory() } } };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &load, &buf);
    defer doc.deinit();
    const cpu0 = doc.value.object.get("cpu_load").?.object.get("cpu0").?.object;
    try std.testing.expectEqual(@as(i64, 100), cpu0.get("instructions").?.integer);
    const owners = cpu0.get("owners").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), owners.len);
    try expectOwner(owners[0], "before", null, 10, 100);
    try expectOwner(owners[1], "thread", thread_a, 80, 800);
    try expectOwner(owners[2], "exception", 15, 10, 100);
    try std.testing.expectEqualStrings("SysTick", owners[2].object.get("name").?.string);
    try std.testing.expect(owners[1].object.get("name").? == .null);
    const other = cpu0.get("other").?.object;
    try std.testing.expectEqual(@as(i64, 0), other.get("instructions").?.integer);
    try std.testing.expectEqual(@as(i64, 0), other.get("permille").?.integer);
}

test "shares on a core add up to exactly 1000" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var clock: u64 = 0;
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC, .now = &clock };
    clock = 1;
    tracer.onStore(0x2200_1ABC, 4, thread_a);
    clock = 2;
    tracer.onStore(0x2200_1ABC, 4, thread_a + 0x100);
    clock = 3;
    const load = json_load.Load{ .cpu0 = .{ .tracer = &tracer, .memory = .{ .guest = fix.memory() } } };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &load, &buf);
    defer doc.deinit();
    const owners = doc.value.object.get("cpu_load").?.object.get("cpu0").?.object.get("owners").?.array.items;
    var sum: i64 = 0;
    for (owners) |one| {
        sum += one.object.get("permille").?.integer;
    }
    try std.testing.expectEqual(@as(i64, 1000), sum);
}

fn expectOwner(value: Value, kind: []const u8, id: ?i64, instructions: i64, permille: i64) !void {
    const one = value.object;
    try std.testing.expectEqualStrings(kind, one.get("kind").?.string);
    if (id) |want| {
        try std.testing.expectEqual(want, one.get("id").?.integer);
    } else try std.testing.expect(one.get("id").? == .null);
    try std.testing.expectEqual(instructions, one.get("instructions").?.integer);
    try std.testing.expectEqual(permille, one.get("permille").?.integer);
}

test "ctl cpu-load emits the same per-core object as the report field" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var clock: u64 = 0;
    const tracer = run(&clock);
    const load = json_load.Load{ .cpu0 = .{ .tracer = &tracer, .memory = .{ .guest = fix.memory() } } };
    var report_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer report_buf.deinit();
    const report_doc = try render(&fix.board, &load, &report_buf);
    defer report_doc.deinit();
    var ctl_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ctl_buf.deinit();
    try json_load.document(&ctl_buf.writer, &load);
    const ctl_doc = try std.json.parseFromSlice(Value, std.testing.allocator, ctl_buf.written(), .{});
    defer ctl_doc.deinit();

    const report_load = report_doc.value.object.get("cpu_load").?.object;
    try std.testing.expectEqual(@as(usize, 2), ctl_doc.value.object.count());
    try std.testing.expectEqual(@as(i64, 100), ctl_doc.value.object.get("cpu0").?.object.get("instructions").?.integer);
    try std.testing.expect(ctl_doc.value.object.get("cpu1").? == .null);
    try expectOwnerArraysEqual(
        report_load.get("cpu0").?.object.get("owners").?.array.items,
        ctl_doc.value.object.get("cpu0").?.object.get("owners").?.array.items,
    );
    try std.testing.expectEqual(
        report_load.get("cpu0").?.object.get("other").?.object.get("instructions").?.integer,
        ctl_doc.value.object.get("cpu0").?.object.get("other").?.object.get("instructions").?.integer,
    );
}

fn expectOwnerArraysEqual(expected: []const Value, actual: []const Value) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        const a = want.object;
        const b = got.object;
        try std.testing.expectEqualStrings(a.get("kind").?.string, b.get("kind").?.string);
        try expectNullableValue(a.get("id").?, b.get("id").?);
        try expectNullableValue(a.get("name").?, b.get("name").?);
        try std.testing.expectEqual(a.get("instructions").?.integer, b.get("instructions").?.integer);
        try std.testing.expectEqual(a.get("permille").?.integer, b.get("permille").?.integer);
    }
}

fn expectNullableValue(expected: Value, actual: Value) !void {
    if (expected == .null) return std.testing.expect(actual == .null);
    if (expected == .integer) return std.testing.expectEqual(expected.integer, actual.integer);
    return std.testing.expectEqualStrings(expected.string, actual.string);
}
