//! The `watch` entry of the `dumps` object (RA8EMU-391): the `--watch`
//! store log, the same facts src/session/watchpoint.zig print() writes: the
//! opening and closing stores, how many fell between, how they spaced out
//! over periods, and who wrote what. Every tally row is listed (no top-N).
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const json_mod = @import("json.zig");
const ra8_session = @import("ra8_session");
const symbol = @import("where.zig").symbol;
const symbols = @import("ra8_session").symbols;
const tally_mod = @import("ra8_session").tally;
const watchpoint = @import("ra8_session").watchpoint;

/// Null unless `--watch` named a place the image resolves.
pub fn log(j: anytype, image: ?elf.Image, spec: ?[]const u8, found: ?*const watchpoint.Watched) !void {
    const one = found orelse return j.field("watch", null);
    try j.open("watch", '{');
    try j.field("place", spec);
    try j.field("address", one.address);
    try j.field("stores", one.seen);
    try stores(j, "opening", image, one.opening());
    try j.field("dropped", one.dropped());
    var room: [watchpoint.limits.tail]watchpoint.Store = undefined;
    try stores(j, "closing", image, one.closing(&room));
    const gaps = one.spacing;
    try j.open("spacing", '{');
    try j.field("groups", if (gaps.quiet()) 0 else gaps.groups());
    try j.field("together", gaps.together);
    try j.field("apart", gaps.apart);
    try j.field("shortest", gaps.shortest);
    try j.field("longest", gaps.longest);
    try j.field("mean", gaps.mean());
    try j.close('}');
    try writers(j, image, &one.tally);
    try j.close('}');
}

fn stores(j: anytype, key: []const u8, image: ?elf.Image, list: []const watchpoint.Store) !void {
    try j.open(key, '[');
    for (list) |store| {
        try j.open(null, '{');
        try j.field("byte", store.offset);
        try j.field("width", store.width);
        try j.field("value", store.value);
        try j.field("tick", store.when);
        try j.field("pc", store.pc);
        try symbol(j, image, store.pc);
        const caller = if (image) |loaded| symbols.inside(loaded, store.lr & ~@as(u32, 1)) else null;
        try j.field("caller", if (caller) |at| at.name else null);
        try j.field("caller_offset", if (caller) |at| at.offset else null);
        try j.close('}');
    }
    try j.close(']');
}

fn writers(j: anytype, image: ?elf.Image, counted: *const tally_mod.Tally) !void {
    try j.open("writers", '{');
    try j.open("sites", '[');
    var room: [tally_mod.limits.kept]tally_mod.Site = undefined;
    for (counted.ranked(&room)) |site| {
        try j.open(null, '{');
        try j.field("value", site.value);
        try j.field("pc", site.pc);
        try j.field("stores", site.writes);
        try symbol(j, image, site.pc);
        try j.close('}');
    }
    try j.close(']');
    try j.field("displaced", counted.displaced);
    try j.close('}');
}

const Value = std.json.Value;

fn render(found: ?*const watchpoint.Watched, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    var j = json_mod.Json(@TypeOf(&buf.writer)).init(&buf.writer);
    try j.open(null, '{');
    try log(&j, null, "0x20000000", found);
    try j.close('}');
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "nothing watched writes null" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(null, &buf);
    defer doc.deinit();
    try std.testing.expect(doc.value.object.get("watch").? == .null);
}

test "a quiet watch writes zero stores and empty lists" {
    const quiet = watchpoint.Watched{ .address = 0x2000_0000 };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&quiet, &buf);
    defer doc.deinit();
    const watch = doc.value.object.get("watch").?.object;
    try std.testing.expectEqualStrings("0x20000000", watch.get("place").?.string);
    try std.testing.expectEqual(@as(i64, 0), watch.get("stores").?.integer);
    try std.testing.expectEqual(@as(usize, 0), watch.get("opening").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), watch.get("closing").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 0), watch.get("spacing").?.object.get("groups").?.integer);
    try std.testing.expectEqual(@as(usize, 0), watch.get("writers").?.object.get("sites").?.array.items.len);
}

test "stores land in the opening, the spacing and the writers" {
    var tick: u64 = 5;
    var watched = watchpoint.Watched{ .address = 0x2000_0000, .now = &tick };
    watched.record(0x100, 0x201, 0x2000_0002, 2, 7);
    tick = 9;
    watched.record(0x100, 0x201, 0x2000_0000, 4, 7);
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&watched, &buf);
    defer doc.deinit();
    const watch = doc.value.object.get("watch").?.object;
    try std.testing.expectEqual(@as(i64, 2), watch.get("stores").?.integer);
    const first = watch.get("opening").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 2), first.get("byte").?.integer);
    try std.testing.expectEqual(@as(i64, 2), first.get("width").?.integer);
    try std.testing.expectEqual(@as(i64, 5), first.get("tick").?.integer);
    try std.testing.expect(first.get("caller").? == .null);
    const gaps = watch.get("spacing").?.object;
    try std.testing.expectEqual(@as(i64, 2), gaps.get("groups").?.integer);
    try std.testing.expectEqual(@as(i64, 4), gaps.get("mean").?.integer);
    const sites = watch.get("writers").?.object.get("sites").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), sites.len);
    try std.testing.expectEqual(@as(i64, 2), sites[0].object.get("stores").?.integer);
}
