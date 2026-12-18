//! Sweep only marked, unlocked, same-host ephemeral sessions. Every
//! deletion repeats authorization under the root gate, independent of the
//! earlier listing. There is no PID/heartbeat-based liveness shortcut.
const std = @import("std");

const Base = @import("base.zig").Base;
const catalog = @import("catalog.zig");
const directory = @import("move/tree.zig").directory;
const fixture = @import("test_fixture.zig");
const layout = @import("layout.zig");
const name = @import("name.zig");
const owner = @import("owner.zig");
const remove = @import("remove.zig");

pub const Report = struct {
    removed: u64 = 0,
    protected: u64 = 0,
    other_hosts: u64 = 0,
    unmarked: u64 = 0,
    young: u64 = 0,
    failed: u64 = 0,
};

pub const Event = struct { entry: []const u8, result: anyerror!void };
pub const Observer = struct {
    context: *anyopaque,
    report: *const fn (*anyopaque, Event) void,
};

/// Also implements safe prune. Kept roots and kept markers are protected.
/// Observer entry strings live for the callback only.
pub fn run(base: *const Base, options: remove.Options, observer: ?Observer) !Report {
    if (options.allow_kept) return error.Kept;
    if (base.role != .runtime) try base.recover();
    var result: Report = .{};
    var pending: std.ArrayList(name.Buffer) = .empty;
    defer pending.deinit(base.allocator);
    var entries = try catalog.Iterator.init(base);
    while (try entries.next()) |entry| {
        switch (entry.status) {
            .stale, .creating => {
                var buffer: name.Buffer = @splat(0);
                @memcpy(buffer[0..entry.name.len], entry.name);
                try pending.append(base.allocator, buffer);
            },
            .other_host => result.other_hosts += 1,
            .unmarked, .foreign => result.unmarked += 1,
            else => result.protected += 1,
        }
    }
    for (pending.items) |*buffer| {
        const entry = std.mem.sliceTo(buffer, 0);
        const deleted = remove.entryRemove(base, entry, options);
        if (deleted) |_| {
            result.removed += 1;
        } else |err| switch (err) {
            error.Young => result.young += 1,
            error.Kept, error.Locked => result.protected += 1,
            error.OtherHost => result.other_hosts += 1,
            error.Unmarked, error.OutsideRoot => result.unmarked += 1,
            error.NotFound => {},
            else => result.failed += 1,
        }
        if (observer) |callback| callback.report(callback.context, .{ .entry = entry, .result = deleted });
    }
    return result;
}

const sweep = @This();

test "host lifecycle next start sweeps stale same-host entries and reports names" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var stale = try f.create('7');
    const id = stale.id;
    try stale.dir.writeFile(fixture.io, .{ .sub_path = "root.bin", .data = "dead data" });
    fixture.Fixture.abandon(&stale);
    var seen: u64 = 0;
    const callback = struct {
        fn report(context: *anyopaque, event: sweep.Event) void {
            const counter: *u64 = @ptrCast(@alignCast(context));
            if (event.result) |_| counter.* += 1 else |_| {}
        }
    };
    const result = try sweep.run(&f.cache, .{}, .{ .context = &seen, .report = callback.report });
    try std.testing.expectEqual(@as(u64, 1), result.removed);
    try std.testing.expectEqual(@as(u64, 1), seen);
    try std.testing.expectError(error.NotFound, f.cache.owns(&id));
}

test "host lifecycle sweep protects live kept and other-host sessions" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var live = try f.create('8');
    defer _ = live.close(null, .stay) catch @panic("live session cleanup failed");
    var kept = try f.create('9');
    try kept.keep();
    fixture.Fixture.abandon(&kept);
    var remote = try f.create('a');
    try remote.dir.deleteFile(fixture.io, layout.files.owner);
    try owner.write(fixture.io, remote.dir, .{ .host = "owned-fixture-other-host", .pid = 0 });
    fixture.Fixture.abandon(&remote);
    const result = try sweep.run(&f.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), result.removed);
    try std.testing.expectEqual(@as(u64, 2), result.protected);
    try std.testing.expectEqual(@as(u64, 1), result.other_hosts);
    try f.cache.owns(&live.id);
    try f.cache.owns(&kept.id);
    try f.cache.owns(&remote.id);
}

test "host lifecycle resumes trash and ignores young drafts until age threshold" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var stale = try f.create('b');
    const id = stale.id;
    fixture.Fixture.abandon(&stale);
    var buffer: name.Buffer = undefined;
    const draft = name.creating(&buffer, &id);
    try directory(fixture.allocator, fixture.io, f.cache.dir, &id, f.cache.dir, draft, "");
    try std.testing.expectEqual(@as(u64, 1), (try sweep.run(&f.cache, .{}, null)).young);
    const old = try sweep.run(&f.cache, .{ .creating_age_s = 0 }, null);
    try std.testing.expectEqual(@as(u64, 1), old.removed);
    var trashed = try f.create('c');
    const trash_id = trashed.id;
    fixture.Fixture.abandon(&trashed);
    const trash = name.trash(&buffer, &trash_id);
    try directory(fixture.allocator, fixture.io, f.cache.dir, &trash_id, f.cache.dir, trash, "");
    try std.testing.expectEqual(@as(u64, 1), (try sweep.run(&f.cache, .{}, null)).removed);
    try std.testing.expectError(error.NotFound, f.cache.owns(trash));
}
