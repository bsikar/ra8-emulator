//! Proven recovery under root gates and the never-moved OS lease. Unknown
//! reservations and unmarked directories are retained with diagnostics.
const builtin = @import("builtin");
const std = @import("std");

const fixture = @import("test_fixture.zig");
const h = @import("root.zig");
const layout = @import("layout.zig");
const lock = @import("lock.zig");
const name = @import("name.zig");
const preserve = @import("move/move.zig").preserve;
const probe = @import("move/probe.zig");
const remove = @import("remove.zig");
const Session = @import("session.zig").Session;
const sweep = @import("sweep.zig");
const test_receipt = @import("move/receipt.zig");
const tree = @import("move/tree.zig");

const Base = h.base.Base;
const proof = h.move.receipt;
pub const Status = enum { completed, held, unmarked, unknown_reservation, conflict, other_host, failed };
pub const Report = struct { counts: [7]u64 = @splat(0) };
pub const Observer = struct { context: *anyopaque, report: *const fn (*anyopaque, []const u8, Status) void };

pub fn run(base: *const Base) anyerror!void {
    _ = try runReport(base, null);
}
pub fn runReport(base: *const Base, observer: ?Observer) anyerror!Report {
    if (base.role == .runtime) return error.WrongRole;
    var leases: std.ArrayList(h.name.Buffer) = .empty;
    defer leases.deinit(base.allocator);
    {
        var gate = try base.gate(.exclusive);
        defer gate.release();
        var entries = base.dir.iterate();
        while (try entries.next(base.io)) |entry| {
            if (h.name.classify(entry.name).kind != .lease) continue;
            var buffer: h.name.Buffer = @splat(0);
            @memcpy(buffer[0..entry.name.len], entry.name);
            try leases.append(base.allocator, buffer);
        }
    }
    var result: Report = .{};
    for (leases.items) |*buffer| {
        const id = h.name.classify(std.mem.sliceTo(buffer, 0)).id;
        const state = session(base, id) catch |err| switch (err) {
            error.UnknownReservation => Status.unknown_reservation,
            error.IdentityConflict, error.UnexpectedEntry, error.UnexpectedLinkCount => Status.conflict,
            error.OtherHost => Status.other_host,
            error.Unmarked, error.BadReceipt, error.BadMetadata, error.OutsideRoot => Status.unmarked,
            else => Status.failed,
        };
        result.counts[@backingInt(state)] += 1;
        if (observer) |hook| hook.report(hook.context, id, state);
    }
    return result;
}

pub fn session(base: *const Base, id: []const u8) anyerror!Status {
    var gate = try base.gate(.exclusive);
    var gate_open = true;
    defer if (gate_open) gate.release();
    const held = (try h.lock.take(base.io, base.dir, id)) orelse return .held;
    var held_open = true;
    defer if (held_open) held.close(base.io);
    var draft_buffer: h.name.Buffer = undefined;
    var bin_buffer: h.name.Buffer = undefined;
    const draft = h.name.creating(&draft_buffer, id);
    const bin = h.name.trash(&bin_buffer, id);
    var native_buffer: h.name.Buffer = undefined;
    if (present(base, try h.move.intent.leaf(&native_buffer, id))) {
        held.close(base.io);
        held_open = false;
        gate.release();
        gate_open = false;
        try h.move.recovery.root(base, id);
        return .completed;
    }
    if (try recoverAnchor(base, id)) |kept_path| {
        defer base.allocator.free(kept_path);
        releaseSessionLocks(base.io, &gate, &gate_open, held, &held_open);
        return kept(base, id, kept_path, true);
    }
    if (try recoverMovingEntries(base, id, &.{ draft, id }, bin, gate.file, held)) |kept_path| {
        defer base.allocator.free(kept_path);
        releaseSessionLocks(base.io, &gate, &gate_open, held, &held_open);
        return kept(base, id, kept_path, false);
    }
    if (try settleExistingDir(base, &.{ id, draft, bin })) |status| return status;
    held_open = false;
    try h.lock.retire(base.io, base.dir, id, held);
    return .completed;
}

fn releaseSessionLocks(
    std_io: std.Io,
    gate: *h.base.Gate,
    gate_open: *bool,
    held: std.Io.File,
    held_open: *bool,
) void {
    held.close(std_io);
    held_open.* = false;
    gate.release();
    gate_open.* = false;
}

fn recoverAnchor(base: *const Base, id: []const u8) !?[]u8 {
    var anchor_buffer: [h.name.limits.component]u8 = undefined;
    const anchor = try proof.anchorName(&anchor_buffer, id);
    if (!present(base, anchor)) return null;
    const saved = try proof.read(base.allocator, base.io, base.dir, anchor);
    defer saved.deinit();
    try claim(base, id, saved.value);
    if (!std.mem.eql(u8, saved.value.to_path, base.path)) {
        return try base.allocator.dupe(u8, saved.value.to_path);
    }
    try h.move.tree.finishRecorded(base.allocator, base.io, base.dir, base.dir, saved.value);
    try removeAnchor(base, anchor, saved.value);
    return null;
}

fn recoverMovingEntries(
    base: *const Base,
    id: []const u8,
    entries: []const []const u8,
    bin: []const u8,
    gate_file: std.Io.File,
    held: std.Io.File,
) !?[]u8 {
    for (entries) |entry| {
        base.owns(entry) catch continue;
        if (!try h.move.tree.moving(base.io, base.dir, entry)) continue;
        if (try recoverMovingOne(base, id, entry, bin, gate_file, held)) |kept_path| return kept_path;
    }
    return null;
}

fn recoverMovingOne(
    base: *const Base,
    id: []const u8,
    entry: []const u8,
    bin: []const u8,
    gate_file: std.Io.File,
    held: std.Io.File,
) !?[]u8 {
    const parsed = try movingReceipt(base, entry);
    defer parsed.deinit();
    try claim(base, id, parsed.value);
    if (std.mem.startsWith(u8, parsed.value.purpose, h.layout.moves.keep)) {
        return try base.allocator.dupe(u8, parsed.value.to_path);
    }
    const target = try localMoveTarget(parsed.value.purpose, id, bin);
    if (!try proof.localOwner(base.allocator, base.io, base.dir, entry, base.dir, target)) return error.OtherHost;
    try h.move.dispatch.directory(
        .{ .source = base, .target = base, .authorities = &.{ gate_file, held } },
        entry,
        target,
        parsed.value.purpose,
        null,
    );
    return null;
}

fn localMoveTarget(purpose: []const u8, id: []const u8, bin: []const u8) error{BadReceipt}![]const u8 {
    if (std.mem.eql(u8, purpose, h.layout.moves.publish)) return id;
    if (std.mem.eql(u8, purpose, h.layout.moves.trash)) return bin;
    return error.BadReceipt;
}

fn settleExistingDir(base: *const Base, entries: []const []const u8) !?Status {
    for (entries) |entry| {
        if (!present(base, entry)) continue;
        base.owns(entry) catch return .unmarked;
        var dir = try base.dir.openDir(base.io, entry, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(base.io);
        if (try ownerStatus(base, dir)) |status| return status;
        try h.rename.settle(base.io, dir);
        return .completed;
    }
    return null;
}

fn claim(base: *const Base, id: []const u8, record: proof.Record) !void {
    if (!std.mem.eql(u8, &record.nonce, &try h.lease.nonce(base.io, base.dir, id))) return error.IdentityConflict;
    const found = h.name.classify(record.from);
    if (!std.mem.eql(u8, found.id, id) or
        !record.from_parent.same(try h.move.file.here(base.dir))) return error.IdentityConflict;
    var host: [h.machine.limits.host]u8 = undefined;
    const local = h.machine.hostName(&host);
    if (std.mem.eql(u8, local, h.machine.unknown) or
        !std.mem.eql(u8, record.host, local) or
        !std.mem.eql(u8, record.owner_host, local)) return error.OtherHost;
}

fn kept(base: *const Base, id: []const u8, path: []const u8, anchored: bool) anyerror!Status {
    if (base.role != .cache) return error.BadReceipt;
    var target = try Base.existingConfigured(
        base.allocator,
        base.io,
        path,
        .kept,
        .{ .native_provider = base.native_provider },
    );
    defer target.close();
    var gates = try h.gates.Pair.acquire(base, &target);
    defer gates.release();
    const held = (try h.lock.take(base.io, base.dir, id)) orelse return .held;
    var held_open = true;
    defer if (held_open) held.close(base.io);
    const arrived = h.lock.create(base.io, target.dir, id) catch |err| switch (err) {
        error.PathAlreadyExists => (try h.lock.take(base.io, target.dir, id)) orelse return .held,
        else => return err,
    };
    defer arrived.close(base.io);
    if (anchored) {
        var buffer: [h.name.limits.component]u8 = undefined;
        const anchor = try proof.anchorName(&buffer, id);
        const parsed = try proof.read(base.allocator, base.io, base.dir, anchor);
        defer parsed.deinit();
        try claim(base, id, parsed.value);
        try h.move.tree.finishRecorded(base.allocator, base.io, base.dir, target.dir, parsed.value);
        try removeAnchor(base, anchor, parsed.value);
    } else {
        if (!try proof.localOwner(base.allocator, base.io, base.dir, id, target.dir, id)) return error.OtherHost;
        var bytes: [h.move.tree.limits.receipt]u8 = undefined;
        const receipt = try h.move.tree.receiptOf(base.io, base.dir, id, &bytes);
        const authorities: []const std.Io.File = if (gates.second) |second| &[_]std.Io.File{
            gates.first.file,
            second.file,
            held,
            arrived,
        } else &[_]std.Io.File{ gates.first.file, held, arrived };
        try h.move.dispatch.directory(
            .{ .source = base, .target = &target, .authorities = authorities },
            id,
            id,
            receipt,
            null,
        );
    }
    held_open = false;
    try h.lock.retire(base.io, base.dir, id, held);
    return .completed;
}

fn removeAnchor(base: *const Base, leaf: []const u8, record: proof.Record) !void {
    const now = try h.move.file.state(base.dir, leaf);
    if (!now.same(record.marker) or now.links != 1) return error.IdentityConflict;
    try base.dir.deleteFile(base.io, leaf);
    try h.move.file.syncDir(base.dir);
}
fn present(base: *const Base, leaf: []const u8) bool {
    _ = base.dir.statFile(base.io, leaf, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn ownerStatus(base: *const Base, dir: std.Io.Dir) !?Status {
    var bytes: [h.owner.max_bytes]u8 = undefined;
    const record = h.owner.read(base.io, dir, &bytes) catch return Status.unmarked;
    var host: [h.machine.limits.host]u8 = undefined;
    const local = h.machine.hostName(&host);
    if (std.mem.eql(u8, local, h.machine.unknown) or !std.mem.eql(u8, local, record.host)) return Status.other_host;
    return null;
}

fn movingReceipt(base: *const Base, entry: []const u8) !std.json.Parsed(proof.Record) {
    var source = try base.dir.openDir(base.io, entry, .{ .follow_symlinks = false });
    defer source.close(base.io);
    return proof.read(base.allocator, base.io, source, h.layout.files.moving);
}

const io = fixture.io;

fn write(dir: std.Io.Dir, entry: []const u8, leaf: []const u8, data: []const u8) !void {
    var made = try dir.openDir(io, entry, .{});
    defer made.close(io);
    try made.writeFile(io, .{ .sub_path = leaf, .data = data });
}

fn absent(dir: std.Io.Dir, entry: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, dir.access(io, entry, .{}));
}

/// A draft as a creator killed inside its publication leaves it: leased,
/// owned, marked as moving, with its final name already made and marked.
fn killedPublication(f: *fixture.Fixture, id: *const name.Id) !void {
    const callback = struct {
        fn reached(
            _: *anyopaque,
            phase: probe.Phase,
            _: std.Io.Dir,
            _: []const u8,
            _: std.Io.Dir,
            _: []const u8,
        ) !void {
            if (phase == .target_marked) return error.OwnedInterruption;
        }
    };
    var context: u8 = 0;
    var sess = Session.create(
        &f.cache,
        .{
            .id = id.*,
            .move_probe = .{
                .context = &context,
                .reached = callback.reached,
            },
        },
    ) catch |err| {
        if (err == error.OwnedInterruption) return;
        return err;
    };
    // Exercise the same fallback transaction explicitly on native ext4.
    sess.dir.close(io);
    defer sess.lock.close(io);
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    var buffer: name.Buffer = undefined;
    const draft = name.creating(&buffer, id);
    try preserve(io, f.cache.dir, id, f.cache.dir, draft);
    try std.testing.expectError(
        error.OwnedInterruption,
        tree.moveProbed(
            fixture.allocator,
            io,
            f.cache.dir,
            draft,
            f.cache.dir,
            id,
            layout.moves.publish,
            .{
                .context = &context,
                .reached = callback.reached,
            },
        ),
    );
}

test "host lifecycle killed publication is protected, carried on by recovery and then swept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    const id: name.Id = @splat('a');
    try killedPublication(&f, &id);
    try std.testing.expectError(error.Moving, Session.reopen(&f.cache, id));
    try std.testing.expectError(error.Moving, remove.entryRemove(&f.cache, &id, .{}));
    try f.cache.recover();
    var buffer: name.Buffer = undefined;
    try absent(f.cache.dir, name.creating(&buffer, &id));
    try std.testing.expect(!try tree.moving(io, f.cache.dir, &id));
    try std.testing.expectEqual(lock.State.free, lock.probe(io, f.cache.dir, &id));
    const report = try sweep.run(&f.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 1), report.removed);
    try absent(f.cache.dir, &id);
    try absent(f.cache.dir, name.lease(&buffer, &id));
}

test "host lifecycle recovery preserves foreign empty source and retires proven orphan lease" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    const live: name.Id = @splat('b');
    const gone: name.Id = @splat('c');
    const held = try lock.create(io, f.cache.dir, &live);
    (try lock.create(io, f.cache.dir, &gone)).close(io);
    // A move killed at its last step leaves its source empty and unmarked.
    var buffer: name.Buffer = undefined;
    try f.cache.dir.createDir(io, name.creating(&buffer, &gone), layout.directory_permissions);
    try f.cache.recover();
    try f.cache.dir.access(io, name.creating(&buffer, &gone), .{});
    try f.cache.dir.access(io, name.lease(&buffer, &live), .{});
    try std.testing.expectEqual(lock.State.held, lock.probe(io, f.cache.dir, &live));
    try f.cache.dir.access(io, name.lease(&buffer, &gone), .{});
    try f.cache.dir.deleteDir(io, name.creating(&buffer, &gone));
    try f.cache.recover();
    try absent(f.cache.dir, name.lease(&buffer, &gone));
    held.close(io);
    // A closed session_val keeps its lease, free, for whoever opens it next.
    var session_val = try f.create('d');
    const id = session_val.id;
    fixture.Fixture.abandon(&session_val);
    try f.cache.recover();
    try std.testing.expectEqual(lock.State.free, lock.probe(io, f.cache.dir, &id));
}
test "host lifecycle killed kept move is carried on from the cache root and reopens kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var session_val = try f.create('e');
    const id = session_val.id;
    try session_val.dir.writeFile(io, .{ .sub_path = "log/events", .data = "kept bytes" });
    try session_val.keep();
    fixture.Fixture.abandon(&session_val);
    var receipt: [tree.limits.receipt]u8 = undefined;
    try test_receipt.start(
        fixture.allocator,
        io,
        f.cache.dir,
        &id,
        f.kept.dir,
        &id,
        try std.fmt.bufPrint(
            &receipt,
            layout.moves.keep ++ "{s}\n",
            .{f.kept.path},
        ),
        null,
    );
    try f.cache.recover();
    var buffer: name.Buffer = undefined;
    try absent(f.cache.dir, &id);
    try absent(f.cache.dir, name.lease(&buffer, &id));
    var kept_sess = try Session.reopen(&f.kept, id);
    try std.testing.expect(kept_sess.kept);
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings("kept bytes", try kept_sess.dir.readFile(io, "log/events", &bytes));
    try std.testing.expectEqual(lock.State.held, lock.probe(io, f.kept.dir, &id));
    fixture.Fixture.abandon(&kept_sess);
}
test "host lifecycle recovery does not carry on a move for another host or a foreign marker" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    const id: name.Id = @splat('f');
    try killedPublication(&f, &id);
    var buffer: name.Buffer = undefined;
    const draft = name.creating(&buffer, &id);
    try write(f.cache.dir, draft, layout.files.owner, "not an owner record");
    try f.cache.recover();
    try std.testing.expect(try tree.moving(io, f.cache.dir, draft));
    try std.testing.expect(try tree.moving(io, f.cache.dir, &id));
    const report = try sweep.run(&f.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), report.removed);
    try f.cache.dir.access(io, draft, .{});
}
