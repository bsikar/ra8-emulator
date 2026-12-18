//! Per-connection metadata watches: bounded paths, no worker or handle per watch.
const std = @import("std");

const Context = @import("session/handlers.zig").Context;
const host = @import("ra8_host").workspace;
const ra8_host = @import("ra8_host");
const session_server = @import("session/server.zig");
const wire = @import("workspace_wire.zig");

pub const capacity = 8;
const Slot = struct {
    id: u32 = 0,
    path: [host.path.capacity]u8 = undefined,
    len: usize = 0,
    version: host.observation.Snapshot = .{},
};
pub const Table = struct {
    slots: [capacity]Slot = @splat(.{}),
    next_id: u32 = 1,
    next_poll_ns: i96 = 0,
    cursor: usize = 0,

    pub fn clear(self: *Table) void {
        for (&self.slots) |*slot| {
            slot.id = 0;
        }
    }

    pub fn add(self: *Table, path: []const u8, version: host.observation.Snapshot) !u32 {
        if (path.len > host.path.capacity) return error.NameTooLong;
        if (self.next_id == std.math.maxInt(u32)) return error.TooManyWatches;
        for (&self.slots) |*slot| {
            if (slot.id != 0) continue;
            @memcpy(slot.path[0..path.len], path);
            slot.len = path.len;
            slot.version = version;
            slot.id = self.next_id;
            self.next_id += 1;
            return slot.id;
        }
        return error.TooManyWatches;
    }

    pub fn remove(self: *Table, id: u32) !void {
        if (id != 0) for (&self.slots) |*slot| {
            if (slot.id == id) {
                slot.id = 0;
                return;
            }
        };
        return error.InvalidWatch;
    }
};

/// Reconcile at most eight paths between frames; intermediate changes can coalesce.
pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    const root = context.workspace orelse return;
    const table = &context.workspace_watches;
    const now = std.Io.Clock.awake.now(root.io).nanoseconds;
    if (now < table.next_poll_ns) return;
    table.next_poll_ns = now + 100_000_000;
    for (0..capacity) |_| {
        const slot = &table.slots[table.cursor];
        table.cursor = (table.cursor + 1) % capacity;
        if (slot.id == 0) continue;
        const path = slot.path[0..slot.len];
        var encoded: [wire.version_bytes]u8 = undefined;
        const version = root.observe(path) catch {
            try server.emit(
                wire.Change,
                wire.changed_topic,
                .{
                    .id = slot.id,
                    .state = .unavailable,
                    .path = path,
                    .version = try wire.encodeVersion(.{}, &encoded),
                },
                tx,
            );
            slot.id = 0;
            return;
        };
        if (version.same(slot.version)) return;
        try server.emit(
            wire.Change,
            wire.changed_topic,
            .{
                .id = slot.id,
                .state = if (version.version.kind == .missing) .removed else .changed,
                .path = path,
                .version = try wire.encodeVersion(version.version, &encoded),
            },
            tx,
        );
        slot.version = version;
        return;
    }
}

const watches = @This();
const io = std.testing.io;

test "workspace watch IDs are bounded, connection-owned and never reused after clear" {
    var first: watches.Table = .{};
    var other: watches.Table = .{};
    const id = try first.add("file", .{});
    try std.testing.expectError(error.InvalidWatch, other.remove(id));
    first.clear();
    const next = try first.add("file", .{});
    try std.testing.expect(next > id);
    try std.testing.expectError(error.InvalidWatch, first.remove(id));
    for (1..watches.capacity) |_| {
        _ = try first.add("another", .{});
    }
    try std.testing.expectError(error.TooManyWatches, first.add("overflow", .{}));
    try first.remove(next);
    _ = try first.add("replacement", .{});
}

const Sink = struct {
    count: usize = 0,
    state: wire.State = .changed,
    id: u32 = 0,
    pub fn emit(self: *Sink, comptime T: type, topic: u16, change: T, tx: []u8) !void {
        _ = tx;
        try std.testing.expectEqual(wire.changed_topic, topic);
        try std.testing.expectEqualStrings("watched", change.path);
        const version = try wire.decodeVersion(change.version);
        if (change.state == .removed) try std.testing.expectEqual((wire.Version{}).kind, version.kind);
        self.count += 1;
        self.id = change.id;
        self.state = change.state;
    }
};

test "workspace watch reconciliation detects external creation and removal and unwatch stops delivery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8_host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var context: session_server.Context = .{ .session = undefined, .scratch = &.{}, .workspace = &root };
    const id = try context.workspace_watches.add("watched", try root.observe("watched"));
    var sink: Sink = .{};
    try watches.pump(&context, &sink, &.{});
    try std.testing.expectEqual(@as(usize, 0), sink.count);
    try tmp.dir.writeFile(io, .{ .sub_path = "watched", .data = "outside edit" });
    context.workspace_watches.next_poll_ns = 0;
    try watches.pump(&context, &sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.count);
    try std.testing.expectEqual(id, sink.id);
    try tmp.dir.deleteFile(io, "watched");
    context.workspace_watches.next_poll_ns = 0;
    try watches.pump(&context, &sink, &.{});
    try std.testing.expectEqual(@as(usize, 2), sink.count);
    try std.testing.expectEqual(wire.State.removed, sink.state);
    try context.workspace_watches.remove(id);
    try tmp.dir.writeFile(io, .{ .sub_path = "watched", .data = "no delivery" });
    try watches.pump(&context, &sink, &.{});
    try std.testing.expectEqual(@as(usize, 2), sink.count);
}
