//! The board's media and comms units whose wiring sits at the top level or
//! one field down, in a snapshot (RA8EMU-679): the CEU, the IPC mailbox, the
//! modem, the RTT trace reader and both PDCTR power domains, as one `wired`
//! section.
//!
//! Not saved, because it is wiring: the CEU's guest store, frame source and
//! time base, the IPC attribution's PRCR pointer, the RTT guest store and
//! the PDCTR protection pointers. A load keeps the target's. The units whose
//! wiring sits inside channel arrays or hooks (SSIE, SPI, USB, the Ethernet
//! switch, the NPU) are a separate section.
const std = @import("std");

const board_mod = @import("../board.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

pub const Error = file.Error || fields.Error || error{Missing};

/// One board field (or one field of it) and the wiring it carries.
const Part = struct {
    name: []const u8,
    sub: ?[]const u8 = null,
    skip: []const []const u8 = &.{},
};

/// Format order. Appending is a format change.
const parts = [_]Part{
    .{ .name = "capture", .skip = &.{ "memory", "source", "clock" } },
    .{ .name = "mailbox", .skip = &.{"attrib"} },
    .{ .name = "mailbox", .sub = "attrib", .skip = &.{"protection"} },
    .{ .name = "modem", .skip = &.{ "reply_buf", "custom_entries" } },
    .{ .name = "trace", .skip = &.{"memory"} },
    .{ .name = "domains", .sub = "graphics", .skip = &.{"protection"} },
    .{ .name = "domains", .sub = "eswm", .skip = &.{"protection"} },
};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .wired, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    inline for (parts) |part| {
        try fields.writeExcept(writer, target(board, part).*, part.skip);
        if (comptime std.mem.eql(u8, part.name, "modem")) {
            const m = target(board, part);
            if (m.custom_count > m.custom_entries.len) return error.BadValue;
            for (m.custom_entries[0..m.custom_count]) |entry| {
                try fields.write(writer, entry);
            }
        }
    }
}

/// All or nothing: every part is read over a copy of itself, and the board
/// changes only once the whole section read cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .wired) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copies: Copies(@TypeOf(board)) = undefined;
    inline for (parts, 0..) |part, i| {
        copies[i] = target(board, part).*;
        try fields.readOver(&cursor, &copies[i], part.skip);
        if (comptime std.mem.eql(u8, part.name, "modem")) {
            copies[i].reply_buf = @splat(0);
            copies[i].custom_entries = @splat(.{});
            if (copies[i].custom_count > copies[i].custom_entries.len) return Error.BadValue;
            for (copies[i].custom_entries[0..copies[i].custom_count]) |*entry| {
                entry.* = try fields.read(@TypeOf(entry.*), &cursor);
            }
        }
    }
    if (!cursor.done() or !fits(copies)) return Error.BadValue;
    inline for (parts, 0..) |part, i| {
        target(board, part).* = copies[i];
    }
}

fn fits(copies: anytype) bool {
    if (copies[3].len > copies[3].line.len or copies[3].custom_count > copies[3].custom_entries.len) return false;
    for (copies[1].channels) |channel| {
        if (channel.rd >= channel.word.len or channel.count > channel.word.len) return false;
    }
    return true;
}

fn Target(comptime Board: type, comptime part: Part) type {
    const Outer = @FieldType(@typeInfo(Board).pointer.child, part.name);
    return if (part.sub) |sub| @FieldType(Outer, sub) else Outer;
}

fn target(board: anytype, comptime part: Part) Pointer(@TypeOf(board), part) {
    const outer = &@field(board, part.name);
    return if (part.sub) |sub| &@field(outer, sub) else outer;
}

fn Pointer(comptime Board: type, comptime part: Part) type {
    const info = @typeInfo(Board).pointer;
    return if (info.attrs.@"const") *const Target(Board, part) else *Target(Board, part);
}

/// The types of `parts`' targets in `Board`, as a tuple.
fn Copies(comptime Board: type) type {
    var types: [parts.len]type = undefined;
    for (parts, 0..) |part, i| {
        types[i] = Target(Board, part);
    }
    return @Tuple(&types);
}

fn TestUnit(comptime name: []const u8) type {
    return @FieldType(board_mod.Board, name);
}

var test_guard_a = TestUnit("protection").init();
var test_guard_b = TestUnit("protection").init();

/// The Board's wired media and comms fields, under the Board's names.
const TestStand = struct {
    capture: TestUnit("capture"),
    mailbox: TestUnit("mailbox"),
    modem: TestUnit("modem"),
    trace: TestUnit("trace"),
    domains: TestUnit("domains"),

    fn wiredTo(guard: anytype) TestStand {
        var stand: TestStand = .{
            .capture = TestUnit("capture").init(),
            .mailbox = TestUnit("mailbox").init(),
            .modem = .{},
            .trace = .{},
            .domains = TestUnit("domains").init(guard),
        };
        stand.mailbox.attrib.protection = guard;
        return stand;
    }
};

fn testBusy() TestStand {
    var board = TestStand.wiredTo(&test_guard_a);
    board.capture.frames = 3;
    board.capture.last_width = 320;
    board.capture.last_decline = @fromBackingInt(@intCast(0));
    board.mailbox.wakes = 2;
    board.mailbox.attrib.sar = 0x55;
    board.modem.answered = 4;
    board.modem.len = 2;
    board.trace.ticks = 9;
    board.trace.found = 0x2000_0100;
    board.domains.graphics.power_ons = 1;
    board.domains.eswm.power_offs = 5;
    return board;
}

fn testSaved(board: *const TestStand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "every wired media and comms unit round-trips" {
    const board = testBusy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var dest = TestStand.wiredTo(&test_guard_a);
    try load(&dest, list.written());
    try std.testing.expectEqualDeep(board, dest);
}

test "a load keeps the target's wiring" {
    const board = testBusy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var dest = TestStand.wiredTo(&test_guard_b);
    try load(&dest, list.written());
    try std.testing.expectEqual(@as(u32, 3), dest.capture.frames);
    try std.testing.expect(dest.domains.graphics.protection == &test_guard_b);
    try std.testing.expect(dest.domains.eswm.protection == &test_guard_b);
    try std.testing.expect(dest.mailbox.attrib.protection.? == &test_guard_b);
    try std.testing.expect(dest.trace.memory == null);
}

test "a missing or short section changes nothing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    var dest = TestStand.wiredTo(&test_guard_b);
    try std.testing.expectError(error.Missing, load(&dest, list.written()));
    list.clearRetainingCapacity();
    const board = testBusy();
    try testSaved(&board, &list);
    const cut = list.written()[0 .. list.written().len - 3];
    try std.testing.expect(std.meta.isError(load(&dest, cut)));
    try std.testing.expectEqualDeep(TestStand.wiredTo(&test_guard_b), dest);
}
