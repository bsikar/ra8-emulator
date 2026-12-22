//! Reacquire both roots before settling a root-anchored native operation.
const builtin = @import("builtin");
const std = @import("std");

const bridge = @import("bridge.zig");
const Context = @import("context.zig").Context;
const deadline = @import("deadline.zig");
const file = @import("file.zig");
const fixture = @import("../test_fixture.zig");
const h = @import("../root.zig");
const intent = @import("intent.zig");
const layout = @import("../layout.zig");
const lock = @import("../lock.zig");
const name = @import("../name.zig");
const recover = @import("../recover.zig");
const remove = @import("../remove.zig");
const test_base = @import("../base.zig");
const test_context = @import("context.zig");
const test_gates = @import("../gates.zig");
const test_session = @import("../session.zig");
const wire = @import("wire.zig");

const Base = h.base.Base;

pub fn root(base: *const Base, id: []const u8) anyerror!void {
    var buffer: h.name.Buffer = undefined;
    const anchor = try intent.leaf(&buffer, id);
    const saved = saved: {
        var gate = try base.gate(.exclusive);
        defer gate.release();
        const lease = (try h.lock.take(base.io, base.dir, id)) orelse return error.Locked;
        defer lease.close(base.io);
        break :saved try intent.read(base.allocator, base.io, base.dir, anchor, true);
    };
    defer saved.deinit();
    const record = saved.value;
    var other = try openOtherTarget(base, record);
    defer if (other) |*target| target.close();
    const target: *const Base = if (other) |*value| value else base;
    var gates = try h.gates.Pair.acquire(base, target);
    defer gates.release();
    const lease = (try h.lock.take(base.io, base.dir, id)) orelse return error.Locked;
    var source_open = true;
    defer if (source_open) lease.close(base.io);
    const arrived = if (other != null) try takeTargetLease(base.io, target, id) else null;
    var target_open = true;
    defer if (target_open) {
        if (arrived) |held| held.close(base.io);
    };
    var auth_buf: [4]std.Io.File = undefined;
    const context: Context = .{
        .source = base,
        .target = target,
        .authorities = buildAuthorities(&gates, lease, arrived, &auth_buf),
    };
    const current = try intent.read(base.allocator, base.io, base.dir, anchor, true);
    defer current.deinit();
    if (!current.value.anchor.same(record.anchor)) return error.IdentityConflict;
    if (!current.value.committed and !try intent.arrived(context, current.value)) {
        try cancelUncommitted(base.io, context, current.value, target, id, arrived, &target_open);
        return;
    }
    try bridge.settle(context, base.native_provider, current.value);
    if (other != null) {
        source_open = false;
        try h.lock.retire(base.io, base.dir, id, lease);
    }
}

fn openOtherTarget(base: *const Base, record: intent.Record) !?Base {
    if (std.mem.eql(u8, base.path, record.to_path)) return null;
    if (base.role != .cache or !std.mem.startsWith(u8, record.purpose, h.layout.moves.keep)) return error.BadReceipt;
    return try Base.existingConfigured(
        base.allocator,
        base.io,
        record.to_path,
        .kept,
        .{ .native_provider = base.native_provider, .recover = false },
    );
}

fn takeTargetLease(io: std.Io, target: *const Base, id: []const u8) !std.Io.File {
    return h.lock.create(io, target.dir, id) catch |err| switch (err) {
        error.PathAlreadyExists => (try h.lock.take(io, target.dir, id)) orelse return error.Locked,
        else => return err,
    };
}

fn buildAuthorities(
    gates: *const h.gates.Pair,
    lease: std.Io.File,
    arrived: ?std.Io.File,
    buf: *[4]std.Io.File,
) []const std.Io.File {
    var count: usize = 0;
    buf[count] = gates.first.file;
    count += 1;
    if (gates.second) |gate| {
        buf[count] = gate.file;
        count += 1;
    }
    buf[count] = lease;
    count += 1;
    if (arrived) |held| {
        buf[count] = held;
        count += 1;
    }
    return buf[0..count];
}

fn cancelUncommitted(
    io: std.Io,
    context: Context,
    record: intent.Record,
    target: *const Base,
    id: []const u8,
    arrived: ?std.Io.File,
    target_open: *bool,
) !void {
    // Keep the source lease in its original root. A cancelled keep did
    // not arrive at the other root and must not retire source authority.
    // The cancellation is a settle-bounded publication of its own.
    const settle_ms = (wire.Bounds{}).settle;
    try intent.cancel(context, record, deadline.Deadline.after(io, settle_ms));
    if (arrived) |held| {
        if (try empty(target, id)) {
            target_open.* = false;
            try h.lock.retire(io, target.dir, id, held);
        }
    }
}

/// A pointer, draft, trash entry or any other name using this id keeps its
/// lease. Only a reservation with no associated entry can be retired.
fn empty(base: *const Base, id: []const u8) !bool {
    var buffer: h.name.Buffer = undefined;
    const lease = h.name.lease(&buffer, id);
    var entries = base.dir.iterate();
    while (try entries.next(base.io)) |entry| {
        if (std.mem.eql(u8, entry.name, lease)) continue;
        if (std.mem.indexOf(u8, entry.name, id) != null) return false;
    }
    return true;
}

const recovery = @This();

test "partial native anchor protects reopen removal and ID reuse" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('e');
    const id = sess.id;
    try sess.dir.writeFile(fixture.io, .{ .sub_path = "log/events", .data = "protected bytes" });
    var buffer: name.Buffer = undefined;
    const anchor = try intent.leaf(&buffer, &id);
    try f.cache.dir.writeFile(fixture.io, .{ .sub_path = anchor, .data = "{" });
    fixture.Fixture.abandon(&sess);
    try std.testing.expectError(error.Moving, test_session.Session.reopen(&f.cache, id));
    try std.testing.expectError(error.Moving, remove.entryRemove(&f.cache, &id, .{}));
    try std.testing.expectError(error.IdTaken, test_session.Session.create(&f.cache, .{ .id = id }));
    const report = try f.cache.recoverReport(null);
    try std.testing.expectEqual(@as(u64, 1), report.counts[@backingInt(recover.Status.unmarked)]);
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings("{", try f.cache.dir.readFile(fixture.io, anchor, &bytes));
    var dir = try f.cache.dir.openDir(fixture.io, &id, .{});
    defer dir.close(fixture.io);
    try std.testing.expectEqualStrings("protected bytes", try dir.readFile(fixture.io, "log/events", &bytes));
}

fn seed(f: *fixture.Fixture, session: *test_session.Session, committed: bool) !void {
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const context: test_context.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, session.lock },
    };
    var buffer: name.Buffer = undefined;
    const parsed = try intent.start(
        fixture.allocator,
        context,
        &session.id,
        name.trash(&buffer, &session.id),
        layout.moves.trash,
    );
    defer parsed.deinit();
    if (committed) try intent.commit(context, parsed.value);
}

test "plain Base open retires a pre-COMMIT crash without replaying the move" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('e');
    const id = sess.id;
    try sess.dir.writeFile(fixture.io, .{ .sub_path = "log/events", .data = "cancelled payload" });
    const original = try file.state(f.cache.dir, &id);
    try seed(&f, &sess, false);
    fixture.Fixture.abandon(&sess);
    var plain = try test_base.Base.open(fixture.allocator, fixture.io, f.cache.path, .cache);
    defer plain.close();
    try std.testing.expect(!intent.pending(fixture.io, plain.dir, &id));
    try std.testing.expect(original.same(try file.state(plain.dir, &id)));
    var buffer: name.Buffer = undefined;
    try std.testing.expectError(error.FileNotFound, plain.dir.access(fixture.io, name.trash(&buffer, &id), .{}));
    var reopened = try test_session.Session.reopen(&plain, id);
    try std.testing.expectError(error.FileNotFound, reopened.dir.access(fixture.io, intent.note, .{}));
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "cancelled payload",
        try reopened.dir.readFile(
            fixture.io,
            "log/events",
            &bytes,
        ),
    );
    fixture.Fixture.abandon(&reopened);
    try remove.entryRemove(&plain, &id, .{});
    var reused = try test_session.Session.create(&plain, .{ .id = id });
    fixture.Fixture.abandon(&reused);
}

test "plain Base open preserves COMMIT authority and reports a distinct unknown" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('e');
    const id = sess.id;
    try seed(&f, &sess, true);
    fixture.Fixture.abandon(&sess);
    var plain = try test_base.Base.open(fixture.allocator, fixture.io, f.cache.path, .cache);
    defer plain.close();
    try std.testing.expectError(error.NativeMoveUnknown, recovery.root(&plain, &id));
    var buffer: name.Buffer = undefined;
    const parsed = try intent.read(fixture.allocator, fixture.io, plain.dir, try intent.leaf(&buffer, &id), true);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.committed);
    try std.testing.expect(!parsed.value.cancelled);
    try std.testing.expectError(error.Moving, test_session.Session.reopen(&plain, id));
    try std.testing.expectError(error.Moving, remove.entryRemove(&plain, &id, .{}));
    try std.testing.expectError(error.IdTaken, test_session.Session.create(&plain, .{ .id = id }));
    var source = try plain.dir.openDir(fixture.io, &id, .{});
    defer source.close(fixture.io);
    try source.access(fixture.io, intent.note, .{});
    try std.testing.expectError(error.FileNotFound, plain.dir.access(fixture.io, name.trash(&buffer, &id), .{}));
}

test "pre-COMMIT keep recovery leaves the source lease and retires only the empty target claim" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('e');
    const id = sess.id;
    {
        var gates = try test_gates.Pair.acquire(&f.cache, &f.kept);
        defer gates.release();
        const lease = try lock.create(fixture.io, f.kept.dir, &id);
        defer lease.close(fixture.io);
        const context: test_context.Context = .{
            .source = &f.cache,
            .target = &f.kept,
            .authorities = &.{
                gates.first.file,
                gates.second.?.file,
                sess.lock,
                lease,
            },
        };
        const purpose = try std.fmt.allocPrint(fixture.allocator, layout.moves.keep ++ "{s}\n", .{f.kept.path});
        defer fixture.allocator.free(purpose);
        const parsed = try intent.start(fixture.allocator, context, &id, &id, purpose);
        parsed.deinit();
    }
    fixture.Fixture.abandon(&sess);
    var plain = try test_base.Base.open(fixture.allocator, fixture.io, f.cache.path, .cache);
    defer plain.close();
    try std.testing.expect(!intent.pending(fixture.io, plain.dir, &id));
    var buffer: name.Buffer = undefined;
    try plain.dir.access(fixture.io, name.lease(&buffer, &id), .{});
    try std.testing.expectError(error.FileNotFound, f.kept.dir.access(fixture.io, name.lease(&buffer, &id), .{}));
    try std.testing.expectError(error.FileNotFound, f.kept.dir.access(fixture.io, &id, .{}));
    var reopened = try test_session.Session.reopen(&plain, id);
    fixture.Fixture.abandon(&reopened);
    try remove.entryRemove(&plain, &id, .{});
    var reused = try test_session.Session.create(&plain, .{ .id = id });
    fixture.Fixture.abandon(&reused);
}

test "pre-COMMIT keep cancellation preserves a colliding pointer and its lease" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('e');
    const id = sess.id;
    {
        var gates = try test_gates.Pair.acquire(&f.cache, &f.kept);
        defer gates.release();
        const lease = try lock.create(fixture.io, f.kept.dir, &id);
        defer lease.close(fixture.io);
        var buffer: name.Buffer = undefined;
        try f.kept.dir.writeFile(
            fixture.io,
            .{
                .sub_path = name.pointer(&buffer, &id),
                .data = "existing pointer bytes",
            },
        );
        const context: test_context.Context = .{
            .source = &f.cache,
            .target = &f.kept,
            .authorities = &.{
                gates.first.file,
                gates.second.?.file,
                sess.lock,
                lease,
            },
        };
        const purpose = try std.fmt.allocPrint(fixture.allocator, layout.moves.keep ++ "{s}\n", .{f.kept.path});
        defer fixture.allocator.free(purpose);
        const parsed = try intent.start(fixture.allocator, context, &id, &id, purpose);
        parsed.deinit();
    }
    fixture.Fixture.abandon(&sess);
    try recovery.root(&f.cache, &id);
    try std.testing.expect(!intent.pending(fixture.io, f.cache.dir, &id));
    var buffer: name.Buffer = undefined;
    try f.kept.dir.access(fixture.io, name.lease(&buffer, &id), .{});
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "existing pointer bytes",
        try f.kept.dir.readFile(
            fixture.io,
            name.pointer(&buffer, &id),
            &bytes,
        ),
    );
    try f.cache.dir.access(fixture.io, &id, .{});
}

test "unflagged cancellation cannot clean a replacement source" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('e');
    const id = sess.id;
    try seed(&f, &sess, false);
    fixture.Fixture.abandon(&sess);
    try f.cache.dir.rename(&id, f.cache.dir, "saved-source", fixture.io);
    try f.cache.dir.createDir(fixture.io, &id, .default_dir);
    var replacement = try f.cache.dir.openDir(fixture.io, &id, .{});
    defer replacement.close(fixture.io);
    try replacement.writeFile(fixture.io, .{ .sub_path = "foreign", .data = "replacement bytes" });
    try std.testing.expectError(error.IdentityConflict, recovery.root(&f.cache, &id));
    try std.testing.expect(intent.pending(fixture.io, f.cache.dir, &id));
    var original = try f.cache.dir.openDir(fixture.io, "saved-source", .{});
    defer original.close(fixture.io);
    try original.access(fixture.io, intent.note, .{});
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings("replacement bytes", try replacement.readFile(fixture.io, "foreign", &bytes));
}
