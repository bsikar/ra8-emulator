//! Native no-replacing movement first, or an owned link/mkdir transaction.
//! Destination origin receipts persist after completion. An unmarked empty
//! directory is ambiguous, never evidence of our interrupted mkdir.
const builtin = @import("builtin");
const std = @import("std");

const file = @import("file.zig");
const fixture = @import("../test_fixture.zig");
const h = @import("../root.zig");
const hooks = @import("probe.zig");
const intent = @import("intent.zig");
const preflight_mod = @import("preflight.zig");
const preserve = @import("move.zig").preserve;
const proof = @import("receipt.zig");
const reservation_mod = @import("reservation.zig");
const test_moving = @import("../layout.zig").files.moving;

pub const limits = struct {
    pub const depth = 8;
    pub const receipt = 512;
};
pub const Probe = hooks.Probe;

pub fn directory(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_dir: std.Io.Dir,
    from: []const u8,
    to_dir: std.Io.Dir,
    to: []const u8,
    receipt: []const u8,
) !void {
    return directoryProbed(allocator, io, from_dir, from, to_dir, to, receipt, null);
}
pub fn directoryProbed(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_dir: std.Io.Dir,
    from: []const u8,
    to_dir: std.Io.Dir,
    to: []const u8,
    receipt: []const u8,
    probe: ?Probe,
) !void {
    if (builtin.os.tag == .linux) if (probe) |hook| if (hook.force_fallback) return moveProbed(
        allocator,
        io,
        from_dir,
        from,
        to_dir,
        to,
        receipt,
        probe,
    );
    if (try moving(io, from_dir, from)) return moveProbed(allocator, io, from_dir, from, to_dir, to, receipt, probe);
    {
        var source = try from_dir.openDir(io, from, .{ .iterate = true, .follow_symlinks = false });
        defer source.close(io);
        try preflight(io, source, 0);
    }
    try hooks.reach(probe, .native_before, from_dir, from, to_dir, to);
    preserve(io, from_dir, from, to_dir, to) catch |err| switch (err) {
        error.OperationUnsupported => return moveProbed(allocator, io, from_dir, from, to_dir, to, receipt, probe),
        else => return err,
    };
    try hooks.reach(probe, .native_moved, from_dir, from, to_dir, to);
}

pub fn moving(io: std.Io, dir: std.Io.Dir, entry: []const u8) !bool {
    var found = try dir.openDir(io, entry, .{ .follow_symlinks = false });
    defer found.close(io);
    if (present(io, found, intent.note)) return true;
    if (present(io, found, h.layout.files.moving)) return true;
    return present(io, found, proof.origin) and !present(io, found, proof.ready);
}
pub fn receiptOf(io: std.Io, dir: std.Io.Dir, entry: []const u8, buffer: *[limits.receipt]u8) ![]const u8 {
    var found = try dir.openDir(io, entry, .{ .follow_symlinks = false });
    defer found.close(io);
    const parsed = try proof.read(std.heap.page_allocator, io, found, h.layout.files.moving);
    defer parsed.deinit();
    if (parsed.value.target != null or parsed.value.purpose.len > buffer.len) return error.BadReceipt;
    @memcpy(buffer[0..parsed.value.purpose.len], parsed.value.purpose);
    return buffer[0..parsed.value.purpose.len];
}

pub fn move(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_dir: std.Io.Dir,
    from: []const u8,
    to_dir: std.Io.Dir,
    to: []const u8,
    receipt: []const u8,
) !void {
    return moveProbed(allocator, io, from_dir, from, to_dir, to, receipt, null);
}
pub fn moveProbed(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_dir: std.Io.Dir,
    from: []const u8,
    to_dir: std.Io.Dir,
    to: []const u8,
    receipt: []const u8,
    probe: ?Probe,
) !void {
    if (builtin.os.tag != .linux) return error.OperationUnsupported;
    try level(allocator, io, from_dir, from, to_dir, to, receipt, null, probe, 0);
}

fn level(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_parent: std.Io.Dir,
    from: []const u8,
    to_parent: std.Io.Dir,
    to: []const u8,
    purpose: []const u8,
    nonce: ?h.name.Id,
    probe: ?Probe,
    depth: usize,
) anyerror!void {
    if (depth >= limits.depth) return error.TooDeep;
    const leaving = try file.state(from_parent, from);
    const arriving = try file.here(to_parent);
    if (leaving.kind != .directory) return error.NotDir;
    if (leaving.device_major != arriving.device_major or
        leaving.device_minor != arriving.device_minor) return error.CrossDevice;
    var source = try from_parent.openDir(io, from, .{ .iterate = true, .follow_symlinks = false });
    defer source.close(io);
    const resumed = present(io, source, h.layout.files.moving);
    if (!resumed) {
        try proof.start(allocator, io, from_parent, from, to_parent, to, purpose, nonce);
        try hooks.reach(probe, .source_marked, from_parent, from, to_parent, to);
    }
    const parsed = try proof.read(allocator, io, source, h.layout.files.moving);
    defer parsed.deinit();
    const record = parsed.value;
    try proof.scope(record, from_parent, from, to_parent, to);
    if (nonce) |expected| if (!std.mem.eql(u8, &expected, &record.nonce)) return error.IdentityConflict;
    const made = try reservation_mod.reserve(io, to_parent, to);
    if (!made and !resumed) {
        try removeMarker(io, source, h.layout.files.moving, record.marker);
        return error.PathAlreadyExists;
    }
    var target = try prepareTarget(allocator, io, from_parent, from, to_parent, to, record, made, probe);
    defer target.close(io);
    const arrived = try reservation_mod.reservation(allocator, io, target);
    defer arrived.deinit();
    try proof.pair(record, arrived.value, try file.here(target));
    try h.metadata.ensure(io, target, h.layout.files.moving, "");
    try file.syncDir(target);
    try hooks.reach(probe, .target_marked, from_parent, from, to_parent, to);
    try carry(allocator, io, source, target, record, probe, depth);
    try complete(allocator, io, target, arrived.value, depth);
    try h.metadata.ensure(io, target, proof.ready, "");
    try file.syncDir(target);
    try hooks.reach(probe, .target_ready, from_parent, from, to_parent, to);
    try target.deleteFile(io, h.layout.files.moving);
    try file.syncDir(target);
    try hooks.reach(probe, .target_unmarked, from_parent, from, to_parent, to);
    var anchor_buffer: [h.name.limits.component]u8 = undefined;
    const anchor = try proof.anchorName(&anchor_buffer, from);
    if (depth == 0) try anchorFor(allocator, io, from_parent, anchor, record, arrived.value, target);
    try cleanSource(io, source, record);
    try hooks.reach(probe, .source_unmarked, from_parent, from, to_parent, to);
    if (!record.source.same(try file.state(from_parent, from))) return error.IdentityConflict;
    try from_parent.deleteDir(io, from);
    try file.syncDir(from_parent);
    try hooks.reach(probe, .source_deleted, from_parent, from, to_parent, to);
    if (depth == 0) {
        const saved = try proof.read(allocator, io, from_parent, anchor);
        defer saved.deinit();
        try removeMarker(io, from_parent, anchor, saved.value.marker);
    }
}

fn prepareTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_parent: std.Io.Dir,
    from: []const u8,
    to_parent: std.Io.Dir,
    to: []const u8,
    record: proof.Record,
    made: bool,
    probe: ?Probe,
) !std.Io.Dir {
    if (made) try file.syncDir(to_parent);
    var target = try to_parent.openDir(io, to, .{ .iterate = true, .follow_symlinks = false });
    errdefer target.close(io);
    const target_id = try file.here(target);
    if (!target_id.same(try file.state(to_parent, to))) return error.IdentityConflict;
    if (made) {
        try hooks.reach(probe, .target_created, from_parent, from, to_parent, to);
        if (!target_id.same(try file.state(to_parent, to))) return error.IdentityConflict;
        var bound = record;
        bound.target = target_id;
        try proof.write(allocator, io, target, proof.origin, bound);
        try hooks.reach(probe, .target_owned, from_parent, from, to_parent, to);
    }
    return target;
}

fn anchorFor(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent: std.Io.Dir,
    leaf: []const u8,
    source: proof.Record,
    target: proof.Record,
    dir: std.Io.Dir,
) !void {
    if (!present(io, parent, leaf)) try proof.write(allocator, io, parent, leaf, target);
    const saved = try proof.read(allocator, io, parent, leaf);
    defer saved.deinit();
    try proof.pair(source, saved.value, try file.here(dir));
}

fn carry(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: std.Io.Dir,
    target: std.Io.Dir,
    record: proof.Record,
    probe: ?Probe,
    depth: usize,
) anyerror!void {
    for (record.entries) |entry| {
        const current = try optionalEntryState(source, entry.name);
        if (current) |id| {
            try carryPresent(allocator, io, source, target, entry, id, record.nonce, probe, depth);
        } else {
            try carryArrived(allocator, io, target, entry, record.nonce, depth);
        }
    }
}

fn optionalEntryState(dir: std.Io.Dir, entry_name: []const u8) !?file.State {
    return file.state(dir, entry_name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn carryPresent(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: std.Io.Dir,
    target: std.Io.Dir,
    entry: proof.Entry,
    id: file.State,
    nonce: h.name.Id,
    probe: ?Probe,
    depth: usize,
) anyerror!void {
    if (!entry.id.same(id)) return error.IdentityConflict;
    if (id.kind == .file) {
        try file.settleProbed(source, entry.name, target, entry.name, probe);
        return;
    }
    if (!try moving(io, source, entry.name) and
        try endedChild(allocator, io, source, target, entry, nonce, depth + 1)) return;
    try level(allocator, io, source, entry.name, target, entry.name, "child", nonce, probe, depth + 1);
}

fn carryArrived(
    allocator: std.mem.Allocator,
    io: std.Io,
    target: std.Io.Dir,
    entry: proof.Entry,
    nonce: h.name.Id,
    depth: usize,
) anyerror!void {
    if (entry.id.kind == .file) {
        const id = try file.state(target, entry.name);
        if (!entry.id.same(id) or id.links != 1) return error.IdentityConflict;
        return;
    }
    var child = try target.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
    defer child.close(io);
    const bound = try proof.read(allocator, io, child, proof.origin);
    defer bound.deinit();
    if (!bound.value.source.same(entry.id) or !std.mem.eql(u8, &bound.value.nonce, &nonce)) {
        return error.IdentityConflict;
    }
    try complete(allocator, io, child, bound.value, depth + 1);
    try h.metadata.expect(io, child, proof.ready, "");
}

fn endedChild(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: std.Io.Dir,
    target: std.Io.Dir,
    entry: proof.Entry,
    nonce: h.name.Id,
    depth: usize,
) !bool {
    var child = target.openDir(
        io,
        entry.name,
        .{
            .iterate = true,
            .follow_symlinks = false,
        },
    ) catch |err| return if (err == error.FileNotFound)
        false
    else
        err;
    defer child.close(io);
    const arrived = proof.read(allocator, io, child, proof.origin) catch |err| return if (err == error.FileNotFound)
        false
    else
        err;
    defer arrived.deinit();
    if (!entry.id.same(arrived.value.source) or
        !std.mem.eql(u8, &nonce, &arrived.value.nonce)) return error.IdentityConflict;
    try complete(allocator, io, child, arrived.value, depth);
    try h.metadata.expect(io, child, proof.ready, "");
    var remaining = try source.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
    defer remaining.close(io);
    var contents = remaining.iterate();
    if (try contents.next(io) != null) return false;
    if (!entry.id.same(try file.state(source, entry.name))) return error.IdentityConflict;
    try source.deleteDir(io, entry.name);
    try file.syncDir(source);
    return true;
}

pub fn finishRecorded(
    allocator: std.mem.Allocator,
    io: std.Io,
    from_parent: std.Io.Dir,
    target_parent: std.Io.Dir,
    record: proof.Record,
) !void {
    if (!record.from_parent.same(try file.here(from_parent)) or
        !record.to_parent.same(try file.here(target_parent))) return error.IdentityConflict;
    var target = try target_parent.openDir(io, record.to, .{ .iterate = true, .follow_symlinks = false });
    defer target.close(io);
    const arrived = try proof.read(allocator, io, target, proof.origin);
    defer arrived.deinit();
    try proof.pair(record, arrived.value, try file.here(target));
    try h.metadata.expect(io, target, proof.ready, "");
    try complete(allocator, io, target, arrived.value, 0);
    var source = from_parent.openDir(io, record.from, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer source.close(io);
    if (!record.source.same(try file.here(source))) return error.IdentityConflict;
    if (present(io, source, h.layout.files.moving)) {
        const leaving = try proof.read(allocator, io, source, h.layout.files.moving);
        defer leaving.deinit();
        try proof.pair(leaving.value, record, try file.here(target));
        try cleanSource(io, source, leaving.value);
    }
    var entries = source.iterate();
    if (try entries.next(io) != null) return error.UnexpectedEntry;
    try from_parent.deleteDir(io, record.from);
    try file.syncDir(from_parent);
}

fn complete(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    record: proof.Record,
    depth: usize,
) anyerror!void {
    if (depth >= limits.depth) return error.TooDeep;
    const expected = record.target orelse return error.BadReceipt;
    if (!expected.same(try file.here(dir))) return error.IdentityConflict;
    var names = dir.iterate();
    while (try names.next(io)) |entry| {
        if (proof.internal(entry.name)) continue;
        if (!hasKnownEntry(record.entries, entry.name)) return error.UnexpectedEntry;
    }
    for (record.entries) |entry| {
        try verifyCompleteEntry(allocator, io, dir, record, entry, depth);
    }
}

fn hasKnownEntry(entries: []const proof.Entry, entry_name: []const u8) bool {
    for (entries) |item| {
        if (std.mem.eql(u8, item.name, entry_name)) return true;
    }
    return false;
}

fn verifyCompleteEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    record: proof.Record,
    entry: proof.Entry,
    depth: usize,
) anyerror!void {
    const id = try file.state(dir, entry.name);
    if (entry.id.kind == .file) {
        if (!entry.id.same(id) or id.links != 1) return error.IdentityConflict;
        return;
    }
    var child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
    defer child.close(io);
    const parsed = try proof.read(allocator, io, child, proof.origin);
    defer parsed.deinit();
    if (!entry.id.same(parsed.value.source) or !std.mem.eql(u8, &record.nonce, &parsed.value.nonce)) {
        return error.IdentityConflict;
    }
    if (!record.target.?.same(parsed.value.to_parent)) return error.IdentityConflict;
    try complete(allocator, io, child, parsed.value, depth + 1);
    try h.metadata.expect(io, child, proof.ready, "");
}

fn cleanSource(io: std.Io, dir: std.Io.Dir, record: proof.Record) !void {
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!proof.internal(entry.name)) return error.UnexpectedEntry;
    }
    for (record.internal) |entry| removeMarker(
        io,
        dir,
        entry.name,
        entry.id,
    ) catch |err| if (err != error.FileNotFound) return err;
    try removeMarker(io, dir, h.layout.files.moving, record.marker);
}
fn removeMarker(io: std.Io, dir: std.Io.Dir, leaf: []const u8, expected: file.State) !void {
    const actual = try file.state(dir, leaf);
    if (!expected.same(actual) or actual.links != 1) return error.IdentityConflict;
    try dir.deleteFile(io, leaf);
    try file.syncDir(dir);
}

pub const preflight = preflight_mod.preflight;

fn present(io: std.Io, dir: std.Io.Dir, leaf: []const u8) bool {
    _ = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch return false;
    return true;
}

test "host relocation tree move keeps every file one file and leaves no marker" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try seed(f.tmp.dir, "source");
    var source = try f.tmp.dir.openDir(test_io, "source", .{});
    const before = try file.state(source, "payload");
    source.close(test_io);
    try tree.move(fixture.allocator, test_io, f.tmp.dir, "source", f.tmp.dir, "target", "publish\n");
    try expectWhole(f.tmp.dir, "target");
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(test_io, "source", .{}));
    var target = try f.tmp.dir.openDir(test_io, "target", .{});
    defer target.close(test_io);
    const after = try file.state(target, "payload");
    try std.testing.expect(before.same(after));
    try std.testing.expectEqual(@as(u32, 1), after.links);
}

test "host relocation new tree move refuses every existing target and unmarks its source" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try seed(f.tmp.dir, "source");
    try seed(f.tmp.dir, "full");
    try f.tmp.dir.createDir(test_io, "empty", .default_dir);
    try f.tmp.dir.writeFile(test_io, .{ .sub_path = "plain", .data = "file sentinel" });
    const empty = try file.state(f.tmp.dir, "empty");
    for ([_][]const u8{ "full", "empty", "plain" }) |target| {
        try std.testing.expectError(
            error.PathAlreadyExists,
            tree.move(
                fixture.allocator,
                test_io,
                f.tmp.dir,
                "source",
                f.tmp.dir,
                target,
                "trash\n",
            ),
        );
        try std.testing.expect(!try tree.moving(test_io, f.tmp.dir, "source"));
    }
    try expectWhole(f.tmp.dir, "source");
    try expectWhole(f.tmp.dir, "full");
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("file sentinel", try f.tmp.dir.readFile(test_io, "plain", &buffer));
    try std.testing.expect(empty.same(try file.state(f.tmp.dir, "empty")));
    var kept = try f.tmp.dir.openDir(test_io, "empty", .{ .iterate = true });
    defer kept.close(test_io);
    var entries = kept.iterate();
    try std.testing.expect((try entries.next(test_io)) == null);
}

const Stop = struct {
    phase: test_probe.Phase,
    fired: bool = false,
    fn reached(
        context: *anyopaque,
        phase: test_probe.Phase,
        _: std.Io.Dir,
        _: []const u8,
        _: std.Io.Dir,
        _: []const u8,
    ) !void {
        const self: *Stop = @ptrCast(@alignCast(context));
        if (self.phase == phase and !self.fired) {
            self.fired = true;
            return error.OwnedInterruption;
        }
    }
};
test "host relocation proven tree phases resume and unknown mkdir remains protected" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]test_probe.Phase{
        .source_marked,
        .target_created,
        .target_owned,
        .target_marked,
        .file_linked,
        .file_unlinked,
        .target_ready,
        .target_unmarked,
    }) |phase| {
        var f = try fixture.Fixture.init();
        defer f.deinit();
        try seed(f.tmp.dir, "source");
        var stop: Stop = .{ .phase = phase };
        try std.testing.expectError(
            error.OwnedInterruption,
            tree.moveProbed(
                fixture.allocator,
                test_io,
                f.tmp.dir,
                "source",
                f.tmp.dir,
                "target",
                "publish\n",
                .{
                    .context = &stop,
                    .reached = Stop.reached,
                },
            ),
        );
        if (phase == .target_created) {
            const before = try file.state(f.tmp.dir, "target");
            try std.testing.expectError(
                error.UnknownReservation,
                tree.directory(
                    fixture.allocator,
                    test_io,
                    f.tmp.dir,
                    "source",
                    f.tmp.dir,
                    "target",
                    "publish\n",
                ),
            );
            try std.testing.expect(before.same(try file.state(f.tmp.dir, "target")));
            try std.testing.expect(try tree.moving(test_io, f.tmp.dir, "source"));
        } else {
            try tree.directory(fixture.allocator, test_io, f.tmp.dir, "source", f.tmp.dir, "target", "publish\n");
            try expectWhole(f.tmp.dir, "target");
        }
    }
}
test "host relocation foreign empty target after intent is never adopted" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try seed(f.tmp.dir, "source");
    try test_receipt.start(fixture.allocator, test_io, f.tmp.dir, "source", f.tmp.dir, "target", "publish\n", null);
    try f.tmp.dir.createDir(test_io, "target", .default_dir);
    const before = try file.state(f.tmp.dir, "target");
    try std.testing.expectError(
        error.UnknownReservation,
        tree.directory(
            fixture.allocator,
            test_io,
            f.tmp.dir,
            "source",
            f.tmp.dir,
            "target",
            "publish\n",
        ),
    );
    try std.testing.expect(before.same(try file.state(f.tmp.dir, "target")));
    var target = try f.tmp.dir.openDir(test_io, "target", .{ .iterate = true });
    defer target.close(test_io);
    var entries = target.iterate();
    try std.testing.expect(try entries.next(test_io) == null);
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings("owner bytes", try f.tmp.dir.readFile(test_io, "source/payload", &bytes));
}

test "host relocation injected target mkdir ENOSPC retains source and resumes after space returns" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try seed(f.tmp.dir, "source");
    const failure = struct {
        fn create(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            leaf: []const u8,
            permissions: std.Io.Dir.Permissions,
        ) std.Io.Dir.CreateDirError!void {
            if (std.mem.eql(u8, leaf, "target")) return error.NoSpaceLeft;
            return fixture.io.vtable.dirCreateDir(userdata, dir, leaf, permissions);
        }
    };
    var vtable = test_io.vtable.*;
    vtable.dirCreateDir = failure.create;
    var injected = test_io;
    injected.vtable = &vtable;
    try std.testing.expectError(
        error.NoSpaceLeft,
        tree.move(
            fixture.allocator,
            injected,
            f.tmp.dir,
            "source",
            f.tmp.dir,
            "target",
            "publish\n",
        ),
    );
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(test_io, "target", .{}));
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings("owner bytes", try f.tmp.dir.readFile(test_io, "source/payload", &bytes));
    try tree.directory(fixture.allocator, test_io, f.tmp.dir, "source", f.tmp.dir, "target", "publish\n");
    try expectWhole(f.tmp.dir, "target");
}

const tree = @This();
const test_io = fixture.io;
const test_receipt = proof;
const test_probe = hooks;

/// A source with a file at the top and one a directory down.
fn seed(dir: std.Io.Dir, leaf: []const u8) !void {
    try dir.createDir(test_io, leaf, .default_dir);
    var made = try dir.openDir(test_io, leaf, .{});
    defer made.close(test_io);
    try made.writeFile(test_io, .{ .sub_path = "payload", .data = "owner bytes" });
    try made.createDir(test_io, "log", .default_dir);
    var log = try made.openDir(test_io, "log", .{});
    defer log.close(test_io);
    try log.writeFile(test_io, .{ .sub_path = "events", .data = "event bytes" });
}

fn write(dir: std.Io.Dir, entry: []const u8, leaf: []const u8, data: []const u8) !void {
    var made = try dir.openDir(test_io, entry, .{});
    defer made.close(test_io);
    try made.writeFile(test_io, .{ .sub_path = leaf, .data = data });
}

fn expectWhole(dir: std.Io.Dir, leaf: []const u8) !void {
    var made = try dir.openDir(test_io, leaf, .{});
    defer made.close(test_io);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("owner bytes", try made.readFile(test_io, "payload", &buffer));
    try std.testing.expectEqualStrings("event bytes", try made.readFile(test_io, "log/events", &buffer));
    try std.testing.expectError(error.FileNotFound, made.access(test_io, test_moving, .{}));
}
