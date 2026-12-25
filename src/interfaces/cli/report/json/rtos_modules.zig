//! The `modules` array of `--report json` (RA8EMU-1139): the `fw_rtos`
//! modules the Module Manager had loaded as the run ended, read the way the
//! text report reads them (src/session/rtos_modules/report.zig).
//!
//! The key is left out when no module is loaded, so a document from a run
//! without modules is unchanged. Each entry carries its name (null when
//! unreadable), state, and code and data start and size.
const std = @import("std");

const json_run = @import("run.zig");
const ra8_board = @import("ra8_board");
const rtos_modules = @import("ra8_session").rtos_modules.modules;
const rtos_modules_report = @import("ra8_session").rtos_modules.report;
const test_board = @import("test_board.zig");

/// The `modules` array, or nothing when `found` lists none.
pub fn section(j: anytype, found: ?*const rtos_modules_report.Listed) !void {
    const listed = found orelse return;
    if (listed.count == 0) return;
    try j.open("modules", '[');
    for (listed.rows(), 0..) |entry, index| {
        try one(j, entry, listed.name(index));
    }
    try j.close(']');
}

fn one(j: anytype, entry: rtos_modules.Module, name: ?[]const u8) !void {
    try j.open(null, '{');
    try j.field("name", name);
    try j.field("state", entry.state.text());
    try j.field("code_start", entry.code_start);
    try j.field("code_size", entry.code_size);
    try j.field("data_start", entry.data_start);
    try j.field("data_size", entry.data_size);
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

const base: u32 = 0x2000_0000;
const head_at: u32 = base;
const first: u32 = base + 0x100;
const name_at: u32 = first + 1180;
const size = name_at - base + 16;

const Window = struct {
    bytes: []const u8,

    pub fn read(self: Window, address: u32, into: []u8) bool {
        if (address < base) return false;
        const at = address - base;
        if (at + into.len > self.bytes.len) return false;
        @memcpy(into, self.bytes[at .. at + into.len]);
        return true;
    }
};

fn put(bytes: *[size]u8, at: u32, value: u32) void {
    std.mem.writeInt(u32, bytes[at - base ..][0..4], value, .little);
}

fn oneModule() [size]u8 {
    var bytes = @as([size]u8, @splat(0));
    put(&bytes, head_at, first);
    put(&bytes, first + rtos_modules.offset.id, rtos_modules.instance_id);
    put(&bytes, first + rtos_modules.offset.name, name_at);
    put(&bytes, first + rtos_modules.offset.state, 2);
    put(&bytes, first + rtos_modules.offset.code_start, 0x6001_0000);
    put(&bytes, first + rtos_modules.offset.code_size, 2048);
    put(&bytes, first + rtos_modules.offset.data_start, 0x2004_0000);
    put(&bytes, first + rtos_modules.offset.data_size, 1024);
    put(&bytes, first + rtos_modules.offset.loaded_next, first);
    @memcpy(bytes[name_at - base ..][0..5], "hello");
    return bytes;
}

fn render(
    board: *ra8_board.board.Board,
    modules: ?*const rtos_modules_report.Listed,
    buf: *std.Io.Writer.Allocating,
) !std.json.Parsed(
    Value,
) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1, .modules = modules });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "no modules leaves the key out" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const empty = rtos_modules_report.Listed{};
    const doc = try render(&fix.board, &empty, &buf);
    defer doc.deinit();
    try std.testing.expect(doc.value.object.get("modules") == null);
}

test "one loaded module is one entry with its name, state and extents" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const bytes = oneModule();
    const listed = rtos_modules_report.list(head_at, Window{ .bytes = &bytes });
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &listed, &buf);
    defer doc.deinit();
    const entries = doc.value.object.get("modules").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const entry = entries[0].object;
    try std.testing.expectEqualStrings("hello", entry.get("name").?.string);
    try std.testing.expectEqualStrings("started", entry.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 0x6001_0000), entry.get("code_start").?.integer);
    try std.testing.expectEqual(@as(i64, 2048), entry.get("code_size").?.integer);
    try std.testing.expectEqual(@as(i64, 0x2004_0000), entry.get("data_start").?.integer);
    try std.testing.expectEqual(@as(i64, 1024), entry.get("data_size").?.integer);
}
