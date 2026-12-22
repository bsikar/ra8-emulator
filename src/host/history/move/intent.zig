//! Root-anchored native intent moves with its source, never with a lease.
const builtin = @import("builtin");
const std = @import("std");

const bridge = @import("bridge.zig");
const Context = @import("context.zig").Context;
const deadline = @import("deadline.zig");
const file = @import("file.zig");
const fixture = @import("../test_fixture.zig");
const h = @import("../root.zig");
const layout = @import("../layout.zig");
const metadata = @import("../metadata.zig");
const name = @import("../name.zig");
const peer = @import("peer.zig");
const remove = @import("../remove.zig");
const test_base = @import("../base.zig");
const test_context = @import("context.zig");
const test_session = @import("../session.zig");
const wire = @import("wire.zig");

pub const note = "native-moving";
pub const suffix = ".native-move";
const commit_flag = "\nCOMMIT\n";
const cancel_flag = "\nCANCEL\n";
pub const Record = struct {
    version: u32 = 2,
    /// Set by read from the anchor's synced journal, never from the note.
    committed: bool = false,
    cancelled: bool = false,
    nonce: h.name.Id,
    from_path: []const u8,
    to_path: []const u8,
    from: []const u8,
    to: []const u8,
    purpose: []const u8,
    source: file.State,
    source_root: file.State,
    target_root: file.State,
    anchor: file.State,
    marker: file.State,
};

pub fn leaf(buffer: *h.name.Buffer, id: []const u8) ![]const u8 {
    if (!h.name.isId(id)) return error.BadName;
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ id, suffix });
}

pub fn pending(io: std.Io, root: std.Io.Dir, id: []const u8) bool {
    var buffer: h.name.Buffer = undefined;
    return present(io, root, leaf(&buffer, id) catch return true);
}

pub fn read(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    anchor: bool,
) !std.json.Parsed(Record) {
    const held = try h.metadata.open(io, dir, path, .read_only);
    defer held.close(io);
    var bytes: [32768 + commit_flag.len + cancel_flag.len]u8 = undefined;
    const size = (try held.stat(io)).size;
    if (size == 0 or size > bytes.len) return error.BadReceipt;
    if (try held.readPositionalAll(io, bytes[0..@intCast(size)], 0) != size) return error.BadReceipt;
    const text = bytes[0..@intCast(size)];
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    if (end == 0 or end > 32768) return error.BadReceipt;
    var parsed = std.json.parseFromSlice(
        Record,
        allocator,
        text[0..end],
        .{ .allocate = .alloc_always },
    ) catch |err| return if (err == error.OutOfMemory) err else error.BadReceipt;
    errdefer parsed.deinit();
    try parseTailFlags(&parsed.value, text[end..], anchor);
    try validateRecord(parsed.value);
    const expected = if (anchor) parsed.value.anchor else parsed.value.marker;
    if (!expected.same(try file.opened(held))) return error.IdentityConflict;
    return parsed;
}

fn parseTailFlags(record: *Record, tail: []const u8, anchor: bool) !void {
    if (record.version != 1 and record.version != 2) return error.BadReceipt;
    if (record.committed or record.cancelled) return error.BadReceipt;
    if (tail.len != 0 and !anchor) return error.BadReceipt;
    if (std.mem.eql(u8, tail, commit_flag ++ cancel_flag)) {
        record.cancelled = true;
    } else if (std.mem.eql(u8, tail, commit_flag) or (tail.len == 0 and record.version == 1)) {
        // Old intents cannot prove that COMMIT never began.
        record.committed = true;
    } else if (tail.len != 0) {
        return error.BadReceipt;
    }
}

fn validateRecord(record: Record) !void {
    if (!h.name.isId(&record.nonce)) return error.BadReceipt;
    if (!std.fs.path.isAbsolute(record.from_path) or !std.fs.path.isAbsolute(record.to_path)) return error.BadReceipt;
    _ = try h.name.component(record.from);
    _ = try h.name.component(record.to);
    try names(record);
}

/// Both durable names as read through directories the reader already holds.
pub const BoundProof = struct {
    record: std.json.Parsed(Record),
    digest: wire.Proof,

    pub fn deinit(self: BoundProof) void {
        self.record.deinit();
    }
};

/// The anchor in `root` and the note in the pinned `source` must share one
/// JSON line; only the anchor may carry the COMMIT journal flag, and a
/// cancelled intent proves nothing. Both sides of a native move compute
/// this, and the digests bind every frame to these exact bytes.
pub fn boundProof(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    source: std.Io.Dir,
    from: []const u8,
) !BoundProof {
    var leaf_buffer: h.name.Buffer = undefined;
    const anchor_name = try leaf(&leaf_buffer, h.name.classify(from).id);
    var anchor_bytes: [32768 + commit_flag.len + cancel_flag.len]u8 = undefined;
    var note_bytes: [32768]u8 = undefined;
    const anchor_text = try h.metadata.read(io, root, anchor_name, &anchor_bytes);
    const note_text = try h.metadata.read(io, source, note, &note_bytes);
    const end = std.mem.indexOfScalar(u8, anchor_text, '\n') orelse anchor_text.len;
    if (end == 0 or !std.mem.eql(u8, anchor_text[0..end], note_text)) return error.IdentityConflict;
    const tail = anchor_text[end..];
    if (std.mem.eql(u8, tail, commit_flag ++ cancel_flag)) return error.NativeMoveCancelled;
    if (tail.len != 0 and !std.mem.eql(u8, tail, commit_flag)) return error.BadReceipt;
    var parsed = std.json.parseFromSlice(
        Record,
        allocator,
        note_text,
        .{
            .allocate = .alloc_always,
        },
    ) catch |err| return if (err == error.OutOfMemory)
        err
    else
        error.BadReceipt;
    errdefer parsed.deinit();
    if ((parsed.value.version != 1 and
        parsed.value.version != 2) or
        parsed.value.committed or
        parsed.value.cancelled or
        !h.name.isId(&parsed.value.nonce) or
        !std.mem.eql(u8, parsed.value.from, from)) return error.BadReceipt;
    try names(parsed.value);
    return .{ .record = parsed, .digest = .{ .anchor = wire.digest(anchor_text), .note = wire.digest(note_text) } };
}

pub fn start(
    allocator: std.mem.Allocator,
    context: Context,
    from: []const u8,
    to: []const u8,
    purpose: []const u8,
) !std.json.Parsed(Record) {
    const base = context.source;
    const io = base.io;
    try checkNames(base.path, context.target.path, from, to, purpose);
    var buffer: h.name.Buffer = undefined;
    const id = h.name.classify(from).id;
    const anchor_name = try leaf(&buffer, id);
    if (present(io, base.dir, anchor_name)) return read(allocator, io, base.dir, anchor_name, true);
    var source = try base.dir.openDir(io, from, .{ .iterate = true, .follow_symlinks = false });
    defer source.close(io);
    const anchor = try base.dir.createFile(io, anchor_name, .{ .read = true, .exclusive = true });
    defer anchor.close(io);
    const marker = try source.createFile(io, note, .{ .read = true, .exclusive = true });
    defer marker.close(io);
    const record: Record = .{
        .nonce = try h.lease.nonce(io, base.dir, id),
        .from_path = base.path,
        .to_path = context.target.path,
        .from = from,
        .to = to,
        .purpose = purpose,
        .source = try file.state(base.dir, from),
        .source_root = try file.here(base.dir),
        .target_root = try file.here(context.target.dir),
        .anchor = try file.opened(anchor),
        .marker = try file.opened(marker),
    };
    try names(record);
    const bytes = try std.json.Stringify.valueAlloc(allocator, record, .{});
    defer allocator.free(bytes);
    if (bytes.len > 32768) return error.BadReceipt;
    try marker.writeStreamingAll(io, bytes);
    try marker.sync(io);
    try anchor.writeStreamingAll(io, bytes);
    try anchor.sync(io);
    try file.syncDir(source);
    try file.syncDir(base.dir);
    return read(allocator, io, base.dir, anchor_name, true);
}

pub fn scope(context: Context, record: Record, from: []const u8, to: []const u8) !void {
    try names(record);
    const base = context.source;
    if (!std.mem.eql(u8, base.path, record.from_path) or
        !std.mem.eql(u8, context.target.path, record.to_path) or
        !std.mem.eql(u8, from, record.from) or
        !std.mem.eql(u8, to, record.to)) return error.IdentityConflict;
    if (!record.source_root.same(try file.here(base.dir)) or
        !record.target_root.same(try file.here(context.target.dir))) return error.IdentityConflict;
    const nonce = try h.lease.nonce(base.io, base.dir, h.name.classify(from).id);
    if (!std.mem.eql(u8, &nonce, &record.nonce)) return error.IdentityConflict;
}

/// Sync before even beginning a COMMIT write. A torn journal is unreadable
/// and retained, so it can never be mistaken for a known cancellation.
pub fn commit(context: Context, record: Record) !void {
    try journal(context, record, commit_flag, null);
}

/// Record a verified refusal before unlinking either intent marker. If the
/// caller crashes during cleanup, providerless recovery still cannot move.
pub fn cancel(context: Context, record: Record, settle: deadline.Deadline) !void {
    const io = context.source.io;
    try settle.live(io);
    try scope(context, record, record.from, record.to);
    try context.validate(record.from);
    try settle.live(io);
    try context.recheck(record.from, record.source, record.source_root, record.target_root);
    try settle.live(io);
    try journal(context, record, cancel_flag, settle);
    try settle.live(io);
    try cleanup(context, record, false, settle);
}

fn journal(context: Context, record: Record, flag: []const u8, settle: ?deadline.Deadline) !void {
    const base = context.source;
    try bound(settle, base.io);
    var buffer: h.name.Buffer = undefined;
    const path = try leaf(&buffer, h.name.classify(record.from).id);
    const current = try read(base.allocator, base.io, base.dir, path, true);
    defer current.deinit();
    try scope(context, current.value, record.from, record.to);
    if (!record.source.same(current.value.source) or
        !record.anchor.same(current.value.anchor) or
        !record.marker.same(current.value.marker) or
        !std.mem.eql(u8, &record.nonce, &current.value.nonce)) return error.IdentityConflict;
    if (std.mem.eql(u8, flag, commit_flag) and current.value.cancelled) return error.NativeMoveCancelled;
    if (std.mem.eql(u8, flag, commit_flag) == current.value.committed) return;
    try bound(settle, base.io);
    const held = try h.metadata.open(base.io, base.dir, path, .read_write);
    defer held.close(base.io);
    if (!record.anchor.same(try file.opened(held))) return error.IdentityConflict;
    const size = (try held.stat(base.io)).size;
    var bytes: [32768 + commit_flag.len + cancel_flag.len]u8 = undefined;
    if (size > bytes.len) return error.BadReceipt;
    if (try held.readPositionalAll(base.io, bytes[0..@intCast(size)], 0) != size) return error.BadReceipt;
    const has_flag = std.mem.indexOfScalar(u8, bytes[0..@intCast(size)], '\n') != null;
    const appended = if (current.value.version == 1 and !has_flag) commit_flag ++ cancel_flag else flag;
    try held.writePositionalAll(base.io, appended, size);
    try held.sync(base.io);
}

pub fn cleanup(context: Context, record: Record, moved: bool, settle: ?deadline.Deadline) !void {
    const io = context.source.io;
    const root = if (moved) context.target else context.source;
    const entry = if (moved) record.to else record.from;
    if (!record.source.same(try file.state(root.dir, entry))) return error.IdentityConflict;
    var buffer: h.name.Buffer = undefined;
    const anchor_name = try leaf(&buffer, h.name.classify(record.from).id);
    const anchor = try file.state(context.source.dir, anchor_name);
    if (!record.anchor.same(anchor) or anchor.links != 1) return error.IdentityConflict;
    var dir = try root.dir.openDir(io, entry, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    if (present(io, dir, note)) {
        const marker = try file.state(dir, note);
        if (!record.marker.same(marker) or marker.links != 1) return error.IdentityConflict;
        try bound(settle, io);
        try dir.deleteFile(io, note);
        try file.syncDir(dir);
    }
    try bound(settle, io);
    try context.source.dir.deleteFile(io, anchor_name);
    try file.syncDir(context.source.dir);
}

pub fn arrived(context: Context, record: Record) !bool {
    const source = file.state(context.source.dir, record.from) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const target = file.state(context.target.dir, record.to) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (source) |state| {
        if (!record.source.same(state)) return error.IdentityConflict;
        return false;
    }
    if (target) |state| if (record.source.same(state)) return true;
    return error.IdentityConflict;
}

/// A publication step may begin only inside its settle bound, so a stalled
/// journal can never carry a verdict past the admission that owns it.
fn bound(settle: ?deadline.Deadline, io: std.Io) !void {
    if (settle) |held| try held.live(io);
}

fn present(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    _ = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn names(record: Record) !void {
    return checkNames(record.from_path, record.to_path, record.from, record.to, record.purpose);
}

fn checkNames(
    from_path: []const u8,
    to_path: []const u8,
    from_name: []const u8,
    to: []const u8,
    purpose: []const u8,
) !void {
    const from = h.name.classify(from_name);
    if (!h.name.isId(from.id)) return error.BadReceipt;
    const same_root = std.mem.eql(u8, from_path, to_path);
    if (std.mem.eql(u8, purpose, h.layout.moves.publish)) {
        if (!same_root or from.kind != .creating or !std.mem.eql(u8, to, from.id)) return error.BadReceipt;
    } else if (std.mem.eql(u8, purpose, h.layout.moves.trash)) {
        var buffer: h.name.Buffer = undefined;
        if (!same_root or
            (from.kind != .creating and
                from.kind != .session) or
            !std.mem.eql(u8, to, h.name.trash(&buffer, from.id))) return error.BadReceipt;
    } else if (std.mem.startsWith(u8, purpose, h.layout.moves.keep)) {
        const tail = purpose[h.layout.moves.keep.len..];
        if (from.kind != .session or
            !std.mem.eql(u8, to, from.id) or
            tail.len != to_path.len + 1 or
            !std.mem.startsWith(u8, tail, to_path) or
            tail[tail.len - 1] != '\n') return error.BadReceipt;
    } else return error.BadReceipt;
}

const intent = @This();

test "bound proof reads the pinned anchor and note and refuses missing or linked names" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('b');
    defer fixture.Fixture.abandon(&sess);
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const context: test_context.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, sess.lock },
    };
    var target_buffer: name.Buffer = undefined;
    const target = name.trash(&target_buffer, &sess.id);
    const started = try intent.start(fixture.allocator, context, &sess.id, target, layout.moves.trash);
    defer started.deinit();
    const good = try intent.boundProof(fixture.allocator, fixture.io, f.cache.dir, sess.dir, &sess.id);
    defer good.deinit();
    try std.testing.expectEqualStrings(&started.value.nonce, &good.record.value.nonce);
    var anchor_buffer: name.Buffer = undefined;
    const anchor = try intent.leaf(&anchor_buffer, &sess.id);
    try file.link(f.cache.dir, anchor, f.cache.dir, "anchor-alias");
    try std.testing.expectError(
        error.OutsideRoot,
        intent.boundProof(
            fixture.allocator,
            fixture.io,
            f.cache.dir,
            sess.dir,
            &sess.id,
        ),
    );
    try f.cache.dir.deleteFile(fixture.io, "anchor-alias");
    try file.link(sess.dir, intent.note, sess.dir, "note-alias");
    try std.testing.expectError(
        error.OutsideRoot,
        intent.boundProof(
            fixture.allocator,
            fixture.io,
            f.cache.dir,
            sess.dir,
            &sess.id,
        ),
    );
    try sess.dir.deleteFile(fixture.io, "note-alias");
    try std.testing.expectError(
        error.FileNotFound,
        intent.boundProof(
            fixture.allocator,
            fixture.io,
            f.kept.dir,
            sess.dir,
            &sess.id,
        ),
    );
    try std.testing.expectError(
        error.FileNotFound,
        intent.boundProof(
            fixture.allocator,
            fixture.io,
            f.cache.dir,
            f.kept.dir,
            &sess.id,
        ),
    );
    const held = try metadata.open(fixture.io, f.cache.dir, anchor, .read_write);
    defer held.close(fixture.io);
    try held.writePositionalAll(fixture.io, "\nCOMMIT\n\nCANCEL\n", (try held.stat(fixture.io)).size);
    try std.testing.expectError(
        error.NativeMoveCancelled,
        intent.boundProof(
            fixture.allocator,
            fixture.io,
            f.cache.dir,
            sess.dir,
            &sess.id,
        ),
    );
}

test "a proof taken before COMMIT is stale after it, and a forged note proves nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('b');
    defer fixture.Fixture.abandon(&sess);
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const context: test_context.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, sess.lock },
    };
    var target_buffer: name.Buffer = undefined;
    const target = name.trash(&target_buffer, &sess.id);
    const started = try intent.start(fixture.allocator, context, &sess.id, target, layout.moves.trash);
    defer started.deinit();
    const before = try intent.boundProof(fixture.allocator, fixture.io, f.cache.dir, sess.dir, &sess.id);
    defer before.deinit();
    try intent.commit(context, started.value);
    const after = try intent.boundProof(fixture.allocator, fixture.io, f.cache.dir, sess.dir, &sess.id);
    defer after.deinit();
    try std.testing.expectEqualStrings(&before.digest.note, &after.digest.note);
    try std.testing.expect(!std.meta.eql(before.digest, after.digest));
    // A note rewritten to other bytes no longer matches the anchor's line.
    const note_file = try metadata.open(fixture.io, sess.dir, intent.note, .read_write);
    defer note_file.close(fixture.io);
    try note_file.writePositionalAll(fixture.io, "[", 0);
    try std.testing.expectError(
        error.IdentityConflict,
        intent.boundProof(
            fixture.allocator,
            fixture.io,
            f.cache.dir,
            sess.dir,
            &sess.id,
        ),
    );
}

test "native intent binds nonce and roots and cleans only its two recorded markers" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('b');
    defer fixture.Fixture.abandon(&sess);
    try sess.dir.writeFile(fixture.io, .{ .sub_path = "log/events", .data = "intent payload" });
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const context: test_context.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, sess.lock },
    };
    try std.testing.expectError(
        error.BadReceipt,
        intent.start(
            fixture.allocator,
            context,
            &sess.id,
            "foreign",
            layout.moves.publish,
        ),
    );
    try std.testing.expect(!intent.pending(fixture.io, f.cache.dir, &sess.id));
    var target_buffer: name.Buffer = undefined;
    const target = name.trash(&target_buffer, &sess.id);
    const parsed = try intent.start(fixture.allocator, context, &sess.id, target, layout.moves.trash);
    defer parsed.deinit();
    try intent.scope(context, parsed.value, &sess.id, target);
    var changed = parsed.value;
    changed.nonce = @splat('c');
    try std.testing.expectError(error.IdentityConflict, intent.scope(context, changed, &sess.id, target));
    changed = parsed.value;
    changed.to = "foreign";
    try std.testing.expectError(error.BadReceipt, intent.scope(context, changed, &sess.id, "foreign"));
    try std.testing.expect(intent.pending(fixture.io, f.cache.dir, &sess.id));
    var buffer: name.Buffer = undefined;
    const anchor = try intent.leaf(&buffer, &sess.id);
    try file.link(f.cache.dir, anchor, f.cache.dir, "anchor-alias");
    try std.testing.expectError(error.IdentityConflict, intent.cleanup(context, parsed.value, false, null));
    try f.cache.dir.deleteFile(fixture.io, "anchor-alias");
    try file.link(sess.dir, intent.note, sess.dir, "note-alias");
    try std.testing.expectError(error.IdentityConflict, intent.cleanup(context, parsed.value, false, null));
    try sess.dir.deleteFile(fixture.io, "note-alias");
    try intent.cleanup(context, parsed.value, false, null);
    try std.testing.expect(!intent.pending(fixture.io, f.cache.dir, &sess.id));
    var bytes: [64]u8 = undefined;
    try std.testing.expectEqualStrings("intent payload", try sess.dir.readFile(fixture.io, "log/events", &bytes));
}

test "a synced cancellation survives interrupted cleanup and can never recommit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('b');
    const id = sess.id;
    {
        var gate = try f.cache.gate(.exclusive);
        defer gate.release();
        const context: test_context.Context = .{
            .source = &f.cache,
            .target = &f.cache,
            .authorities = &.{ gate.file, sess.lock },
        };
        var buffer: name.Buffer = undefined;
        const target = name.trash(&buffer, &id);
        const parsed = try intent.start(fixture.allocator, context, &id, target, layout.moves.trash);
        defer parsed.deinit();
        try intent.commit(context, parsed.value);
        // Keep cleanup from unlinking a multiply named note. The actual
        // cancellation decision has to be durable before this failure.
        try file.link(sess.dir, intent.note, sess.dir, "note-alias");
        try std.testing.expectError(
            error.IdentityConflict,
            bridge.outcome(
                context,
                parsed.value,
                .expired,
                .{ .exited = peer.exits.rejected },
                deadline.Deadline.after(fixture.io, 2_000),
            ),
        );
        var anchor_buffer: name.Buffer = undefined;
        const saved = try intent.read(
            fixture.allocator,
            fixture.io,
            f.cache.dir,
            try intent.leaf(&anchor_buffer, &id),
            true,
        );
        defer saved.deinit();
        try std.testing.expect(saved.value.cancelled and !saved.value.committed);
        try std.testing.expectError(error.NativeMoveCancelled, intent.commit(context, saved.value));
        try sess.dir.deleteFile(fixture.io, "note-alias");
    }
    fixture.Fixture.abandon(&sess);
    var plain = try test_base.Base.open(fixture.allocator, fixture.io, f.cache.path, .cache);
    defer plain.close();
    try std.testing.expect(!intent.pending(fixture.io, plain.dir, &id));
    var buffer: name.Buffer = undefined;
    try std.testing.expectError(error.FileNotFound, plain.dir.access(fixture.io, name.trash(&buffer, &id), .{}));
    var reopened = try test_session.Session.reopen(&plain, id);
    fixture.Fixture.abandon(&reopened);
}

test "every torn COMMIT journal is retained and never treated as a cancel" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const flag = "\nCOMMIT\n";
    for (1..flag.len) |cut| {
        var f = try fixture.Fixture.init();
        defer f.deinit();
        var sess = try f.create('b');
        const id = sess.id;
        {
            var gate = try f.cache.gate(.exclusive);
            defer gate.release();
            const context: test_context.Context = .{
                .source = &f.cache,
                .target = &f.cache,
                .authorities = &.{ gate.file, sess.lock },
            };
            var buffer: name.Buffer = undefined;
            const parsed = try intent.start(
                fixture.allocator,
                context,
                &id,
                name.trash(&buffer, &id),
                layout.moves.trash,
            );
            defer parsed.deinit();
            var anchor_buffer: name.Buffer = undefined;
            const anchor = try intent.leaf(&anchor_buffer, &id);
            const held = try metadata.open(fixture.io, f.cache.dir, anchor, .read_write);
            defer held.close(fixture.io);
            try held.writePositionalAll(fixture.io, flag[0..cut], (try held.stat(fixture.io)).size);
            try held.sync(fixture.io);
            try std.testing.expectError(
                error.BadReceipt,
                intent.read(
                    fixture.allocator,
                    fixture.io,
                    f.cache.dir,
                    anchor,
                    true,
                ),
            );
        }
        fixture.Fixture.abandon(&sess);
        var plain = try test_base.Base.open(fixture.allocator, fixture.io, f.cache.path, .cache);
        defer plain.close();
        try std.testing.expect(intent.pending(fixture.io, plain.dir, &id));
        try std.testing.expectError(error.Moving, remove.entryRemove(&plain, &id, .{}));
        var buffer: name.Buffer = undefined;
        try std.testing.expectError(error.FileNotFound, plain.dir.access(fixture.io, name.trash(&buffer, &id), .{}));
    }
}

test "version one intents remain unknown but verified rejection journals their cancellation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('b');
    defer fixture.Fixture.abandon(&sess);
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const context: test_context.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, sess.lock },
    };
    var buffer: name.Buffer = undefined;
    const parsed = try intent.start(
        fixture.allocator,
        context,
        &sess.id,
        name.trash(&buffer, &sess.id),
        layout.moves.trash,
    );
    defer parsed.deinit();
    var old = parsed.value;
    old.version = 1;
    const bytes = try std.json.Stringify.valueAlloc(fixture.allocator, old, .{});
    defer fixture.allocator.free(bytes);
    var anchor_buffer: name.Buffer = undefined;
    const anchor = try intent.leaf(&anchor_buffer, &sess.id);
    const held = try metadata.open(fixture.io, f.cache.dir, anchor, .read_write);
    defer held.close(fixture.io);
    try std.testing.expectEqual(bytes.len, (try held.stat(fixture.io)).size);
    try held.writePositionalAll(fixture.io, bytes, 0);
    try held.sync(fixture.io);
    const saved = try intent.read(fixture.allocator, fixture.io, f.cache.dir, anchor, true);
    defer saved.deinit();
    try std.testing.expect(saved.value.committed);
    try std.testing.expectError(error.NativeMoveUnknown, bridge.settle(context, null, saved.value));
    try file.link(sess.dir, intent.note, sess.dir, "note-alias");
    try std.testing.expectError(
        error.IdentityConflict,
        bridge.outcome(
            context,
            saved.value,
            .refused,
            .{ .exited = peer.exits.rejected },
            deadline.Deadline.after(fixture.io, 2_000),
        ),
    );
    const cancelled = try intent.read(fixture.allocator, fixture.io, f.cache.dir, anchor, true);
    defer cancelled.deinit();
    try std.testing.expect(cancelled.value.cancelled and !cancelled.value.committed);
    try sess.dir.deleteFile(fixture.io, "note-alias");
    try bridge.settle(context, null, cancelled.value);
    try std.testing.expect(!intent.pending(fixture.io, f.cache.dir, &sess.id));
}
