//! A list of plain units saved as one snapshot section (RA8EMU-662).
//!
//! Each pointee is written through fields.zig, excluding the optional
//! `event_hook` wiring used by live sessions. Loading reads every unit into a
//! copy first and stores them only once the whole payload has read cleanly, so
//! a bad file leaves every unit as it was and a good load preserves the hook.
const std = @import("std");

const fields = @import("fields.zig");
const file = @import("file.zig");

pub const Error = file.Error || fields.Error || error{Missing};

pub fn save(writer: anytype, kind: file.Kind, units: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, units);
    try file.writeSectionHeader(writer, kind, counter.fullCount());
    try body(writer, units);
}

fn body(writer: anytype, units: anytype) !void {
    inline for (units) |unit| {
        try fields.writeExcept(writer, unit.*, wiring(@TypeOf(unit.*)));
    }
}

pub fn load(bytes: []const u8, kind: file.Kind, units: anytype) Error!void {
    const section = try file.Reader.find(bytes, kind) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copies: Copies(@TypeOf(units)) = undefined;
    inline for (units, 0..) |unit, i| {
        copies[i] = unit.*;
        try fields.readOver(&cursor, &copies[i], wiring(@TypeOf(unit.*)));
    }
    if (!cursor.done()) return Error.BadValue;
    inline for (units, 0..) |unit, i| {
        unit.* = copies[i];
    }
}

fn wiring(comptime T: type) []const []const u8 {
    if (@hasField(T, "event_hook") and @hasField(T, "poeg")) return &.{ "event_hook", "poeg" };
    if (@hasField(T, "event_hook")) return &.{"event_hook"};
    if (@hasField(T, "poeg")) return &.{"poeg"};
    return &.{};
}

/// A tuple of the pointees of a tuple of pointers.
fn Copies(comptime Units: type) type {
    const info = @typeInfo(Units).@"struct";
    var types: [info.field_types.len]type = undefined;
    for (info.field_types, 0..) |F, i| {
        types[i] = @typeInfo(F).pointer.child;
    }
    return @Tuple(&types);
}

const Counter = struct { value: u32 = 0, running: bool = false };
const Window = struct { reg: [4]u8 = @splat(0), last: ?u16 = null };

fn saved(list: *std.Io.Writer.Allocating, a: *const Counter, b: *const Window) !void {
    try file.writeHeader(&list.writer);
    try save(&list.writer, .timers, .{ a, b });
}

test "units save and load back in order" {
    const a: Counter = .{ .value = 77, .running = true };
    const b: Window = .{ .reg = .{ 1, 2, 3, 4 }, .last = 9 };
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&list, &a, &b);
    var a2: Counter = .{};
    var b2: Window = .{};
    try load(list.written(), .timers, .{ &a2, &b2 });
    try std.testing.expectEqualDeep(a, a2);
    try std.testing.expectEqualDeep(b, b2);
}

test "a missing section or a cut payload leaves every unit untouched" {
    const a: Counter = .{ .value = 77, .running = true };
    const b: Window = .{ .reg = .{ 1, 2, 3, 4 }, .last = 9 };
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&list, &a, &b);
    var a2: Counter = .{ .value = 5 };
    var b2: Window = .{};
    try std.testing.expectError(error.Missing, load(list.written(), .time, .{ &a2, &b2 }));
    // Shrink the section by one byte: the first unit reads, the second fails.
    const len_at = file.magic.len + 4 + 4;
    const len = std.mem.readInt(u64, list.written()[len_at..][0..8], .little);
    std.mem.writeInt(u64, list.written()[len_at..][0..8], len - 1, .little);
    const cut = list.written()[0 .. list.written().len - 1];
    try std.testing.expectError(error.Truncated, load(cut, .timers, .{ &a2, &b2 }));
    try std.testing.expectEqual(@as(u32, 5), a2.value);
    try std.testing.expectEqual(@as(?u16, null), b2.last);
}
