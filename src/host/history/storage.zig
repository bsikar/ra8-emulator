//! File-free callback shape for injection at the application boundary.
//! The host adapter owns OS handles. Callers close every ByteFile before
//! closing Session, and keep Session/Base addresses stable while using it.
const builtin = @import("builtin");
const std = @import("std");

const fixture = @import("test_fixture.zig");
const layout = @import("layout.zig");
const move = @import("move/root.zig");
const paths = @import("paths.zig");
const rename_file = @import("rename.zig");
const scratch = @import("scratch.zig");
const Session = @import("session.zig").Session;
const test_file = @import("move/file.zig");
const test_session = @import("session.zig");

pub const Mode = enum { read, update, create };
pub const ByteFile = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        read: *const fn (*anyopaque, u64, []u8) anyerror!usize,
        write: *const fn (*anyopaque, u64, []const u8) anyerror!void,
        length: *const fn (*anyopaque) anyerror!u64,
        truncate: *const fn (*anyopaque, u64) anyerror!void,
        sync: *const fn (*anyopaque) anyerror!void,
        close: *const fn (*anyopaque) void,
    };
};

pub const Visitor = struct {
    context: *anyopaque,
    visit: *const fn (*anyopaque, []const u8, u64) anyerror!void,
};

pub const Store = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        open: *const fn (*anyopaque, layout.Space, []const u8, Mode) anyerror!ByteFile,
        remove: *const fn (*anyopaque, layout.Space, []const u8) anyerror!void,
        rename: *const fn (*anyopaque, layout.Space, []const u8, []const u8) anyerror!void,
        list: *const fn (*anyopaque, layout.Space, Visitor) anyerror!void,
        /// Native orphan sweeps pin validated recovery inputs under the
        /// lifecycle gate. Injected stores may use ordinary list/remove.
        sweep: ?*const fn (*anyopaque, std.mem.Allocator, *std.StringHashMap(void), Visitor) anyerror!void = null,
    };

    pub fn from(session: *Session) Store {
        return .{ .context = session, .vtable = &adapter };
    }
};

const adapter: Store.Vtable = .{ .open = open, .remove = remove, .rename = rename, .list = list, .sweep = sweep };

fn sessionOf(context: *anyopaque) *Session {
    return @ptrCast(@alignCast(context));
}

fn open(context: *anyopaque, space: layout.Space, text: []const u8, mode: Mode) !ByteFile {
    const session = sessionOf(context);
    const io = session.base.io;
    _ = try paths.leaf(space, text);
    var dir = try paths.area(session, space);
    defer dir.close(io);
    const file = if (space == .frames or space == .scratch) blk: {
        if (mode != .create) return error.EphemeralOnly;
        break :blk try scratch.open(session, if (space == .frames) .frames else .scratch, text);
    } else switch (mode) {
        .create => try dir.createFile(io, text, .{ .read = true, .exclusive = true, .resolve_beneath = true }),
        .read, .update => blk: {
            try paths.regular(io, dir, text);
            break :blk try dir.openFile(
                io,
                text,
                .{
                    .mode = if (mode == .read) .read_only else .read_write,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                },
            );
        },
    };
    errdefer file.close(io);
    const owned = try session.base.allocator.create(OwnedFile);
    owned.* = .{ .allocator = session.base.allocator, .io = io, .file = file };
    return .{ .context = owned, .vtable = &OwnedFile.vtable };
}

fn remove(context: *anyopaque, space: layout.Space, text: []const u8) !void {
    const session = sessionOf(context);
    _ = try paths.leaf(space, text);
    var dir = try paths.area(session, space);
    defer dir.close(session.base.io);
    try paths.regular(session.base.io, dir, text);
    try dir.deleteFile(session.base.io, text);
}

fn rename(context: *anyopaque, space: layout.Space, from: []const u8, to: []const u8) !void {
    const session = sessionOf(context);
    var gate = try session.base.gate(.exclusive);
    defer gate.release();
    return renameHeld(session, space, from, to, null);
}

/// Publication and owned cleanup share the lifecycle gate with rename intents.
/// The caller retains the file handle so a deleted inode cannot be recycled.
pub fn publishOwned(session: *Session, from: []const u8, to: []const u8, held: ByteFile) !void {
    var gate = try session.base.gate(.exclusive);
    defer gate.release();
    return renameHeld(session, .objects, from, to, held);
}

fn renameHeld(session: *Session, space: layout.Space, from: []const u8, to: []const u8, held: ?ByteFile) !void {
    try rename_file.settle(session.base.io, session.dir);
    _ = try paths.leaf(space, from);
    _ = try paths.leaf(space, to);
    var dir = try paths.area(session, space);
    defer dir.close(session.base.io);
    try paths.regular(session.base.io, dir, from);
    if (held) |byte| try verifyIn(session.base.io, dir, from, byte);
    if (held != null and
        builtin.os.tag == .windows) return move.windows.publish(
        session.base.allocator,
        session.base.io,
        dir,
        from,
        to,
    );
    const forced = if (session.move_probe) |probe| probe.force_fallback else false;
    const moved = if (forced) error.OperationUnsupported else move.preserve(session.base.io, dir, from, dir, to);
    moved catch |err| switch (err) {
        error.OperationUnsupported => return rename_file.linkedProbed(
            session.base.io,
            session.dir,
            dir,
            space,
            from,
            to,
            session.move_probe,
        ),
        else => return err,
    };
}

pub fn verifyOwned(session: *Session, text: []const u8, held: ByteFile) !void {
    _ = try paths.leaf(.objects, text);
    var dir = try paths.area(session, .objects);
    defer dir.close(session.base.io);
    try verifyIn(session.base.io, dir, text, held);
}

pub fn removeOwned(session: *Session, text: []const u8, held: ByteFile) !void {
    var gate = try session.base.gate(.exclusive);
    defer gate.release();
    // A retained intent, including an incomplete note, owns its source.
    if (try rename_file.pending(session.base.io, session.dir)) |note_value| {
        var note = note_value;
        note.deinit();
        return;
    }
    _ = try paths.leaf(.objects, text);
    var dir = try paths.area(session, .objects);
    defer dir.close(session.base.io);
    verifyIn(session.base.io, dir, text, held) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try dir.deleteFile(session.base.io, text);
}

fn verifyIn(io: std.Io, dir: std.Io.Dir, text: []const u8, held: ByteFile) !void {
    const handle = try native(held);
    const opened = try handle.stat(io);
    const named = try dir.statFile(io, text, .{ .follow_symlinks = false });
    if (opened.kind != .file or
        named.kind != .file or
        opened.inode != named.inode or
        opened.nlink != 1 or
        named.nlink != 1) return error.IdentityConflict;
    if (builtin.os.tag == .linux) {
        if (!(try move.file.opened(handle)).same(try move.file.state(dir, text))) return error.IdentityConflict;
    }
}

fn sweep(context: *anyopaque, allocator: std.mem.Allocator, names: *std.StringHashMap(void), visitor: Visitor) !void {
    const session = sessionOf(context);
    var gate = try session.base.gate(.exclusive);
    defer gate.release();
    // Validate before listing even the first orphan. Keep the gate through
    // every deletion so publication cannot change the protected intent.
    try rename_file.protect(session.base.io, session.dir, allocator, names);
    try list(context, .objects, visitor);
}

fn list(context: *anyopaque, space: layout.Space, visitor: Visitor) !void {
    const session = sessionOf(context);
    var dir = try paths.area(session, space);
    defer dir.close(session.base.io);
    var entries = dir.iterate();
    while (try entries.next(session.base.io)) |entry| {
        _ = paths.leaf(space, entry.name) catch continue;
        const stat = try dir.statFile(session.base.io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind == .file) try visitor.visit(visitor.context, entry.name, stat.size);
    }
}

const OwnedFile = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,

    const vtable: ByteFile.Vtable = .{
        .read = read,
        .write = write,
        .length = length,
        .truncate = truncate,
        .sync = sync,
        .close = close,
    };

    fn cast(context: *anyopaque) *OwnedFile {
        return @ptrCast(@alignCast(context));
    }

    fn read(context: *anyopaque, offset: u64, buffer: []u8) !usize {
        const self = cast(context);
        return self.file.readPositionalAll(self.io, buffer, offset);
    }

    fn write(context: *anyopaque, offset: u64, buffer: []const u8) !void {
        const self = cast(context);
        try self.file.writePositionalAll(self.io, buffer, offset);
    }

    fn length(context: *anyopaque) !u64 {
        const self = cast(context);
        return (try self.file.stat(self.io)).size;
    }

    fn truncate(context: *anyopaque, size: u64) !void {
        const self = cast(context);
        try self.file.setLength(self.io, size);
    }

    fn sync(context: *anyopaque) !void {
        const self = cast(context);
        try self.file.sync(self.io);
    }

    fn close(context: *anyopaque) void {
        const self = cast(context);
        self.file.close(self.io);
        self.allocator.destroy(self);
    }
};

/// Borrow the native handle of this adapter's file. The ByteFile retains it.
pub fn native(file: ByteFile) !std.Io.File {
    if (file.vtable != &OwnedFile.vtable) return error.ForeignFile;
    return OwnedFile.cast(file.context).file;
}

const storage = @This();
const test_rename = rename_file;

test "host lifecycle injected byte store supports exact offsets sync truncate test_rename and listing" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('1');
    const store = storage.Store.from(&sess);
    const stored = try store.vtable.open(store.context, .log, "events-0", .create);
    try stored.vtable.write(stored.context, 0, "abcdef");
    try stored.vtable.write(stored.context, 2, "XY");
    try stored.vtable.sync(stored.context);
    try std.testing.expectEqual(@as(u64, 6), (try (try storage.native(stored)).stat(std.testing.io)).size);
    var buffer: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), try stored.vtable.read(stored.context, 0, &buffer));
    try std.testing.expectEqualStrings("abXYef", &buffer);
    try stored.vtable.truncate(stored.context, 4);
    try std.testing.expectEqual(@as(u64, 4), try stored.vtable.length(stored.context));
    stored.vtable.close(stored.context);
    try store.vtable.rename(store.context, .log, "events-0", "events-1");
    var seen: u64 = 0;
    const callback = struct {
        fn visit(context: *anyopaque, text: []const u8, size: u64) !void {
            const counter: *u64 = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("events-1", text);
            try std.testing.expectEqual(@as(u64, 4), size);
            counter.* += 1;
        }
    };
    try store.vtable.list(store.context, .log, .{ .context = &seen, .visit = callback.visit });
    try std.testing.expectEqual(@as(u64, 1), seen);
    try store.vtable.remove(store.context, .log, "events-1");
    try std.testing.expectEqual(test_session.Outcome.deleted, try sess.close(null, .stay));
}

test "host lifecycle injected store refuses marker mutation traversal and replacement" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('2');
    defer _ = sess.close(null, .stay) catch @panic("test_session cleanup failed");
    const store = storage.Store.from(&sess);
    try std.testing.expectError(error.Reserved, store.vtable.open(store.context, .top, "owner.lock", .create));
    try std.testing.expectError(error.BadName, store.vtable.open(store.context, .objects, "../owner", .read));
    const first = try store.vtable.open(store.context, .objects, "hash1", .create);
    first.vtable.close(first.context);
    const second = try store.vtable.open(store.context, .objects, "hash2", .create);
    second.vtable.close(second.context);
    try std.testing.expectError(
        error.PathAlreadyExists,
        store.vtable.rename(
            store.context,
            .objects,
            "hash1",
            "hash2",
        ),
    );
    try std.testing.expectError(error.PathAlreadyExists, store.vtable.open(store.context, .objects, "hash1", .create));
    try std.testing.expectError(error.EphemeralOnly, store.vtable.open(store.context, .frames, "frame1", .read));
}

test "Linux owned cleanup retains a real prelink intent and abandoned test_session reopens for publication" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('3');
    const id = sess.id;
    const store = storage.Store.from(&sess);
    const held = try store.vtable.open(store.context, .objects, "object-put-held", .create);
    try held.vtable.write(held.context, 0, "complete bytes");
    try held.vtable.sync(held.context);
    var dir = try paths.area(&sess, .objects);
    try test_rename.begin(std.testing.io, sess.dir, dir, .objects, "object-put-held", "target");
    try storage.removeOwned(&sess, "object-put-held", held);
    try std.testing.expectEqual(@as(u64, 14), (try dir.statFile(std.testing.io, "object-put-held", .{})).size);
    try std.testing.expectError(error.FileNotFound, dir.statFile(std.testing.io, "target", .{}));
    dir.close(std.testing.io);
    held.vtable.close(held.context);
    fixture.Fixture.abandon(&sess);
    var again = try test_session.Session.reopen(&f.cache, id);
    defer _ = again.close(null, .stay) catch @panic("test_session cleanup failed");
    try std.testing.expect((try test_rename.pending(std.testing.io, again.dir)) == null);
    const reopened = storage.Store.from(&again);
    const payload = try reopened.vtable.open(reopened.context, .objects, "object-put-held", .update);
    defer payload.vtable.close(payload.context);
    try storage.publishOwned(&again, "object-put-held", "target", payload);
    try payload.vtable.sync(payload.context);
    var final_dir = try paths.area(&again, .objects);
    defer final_dir.close(std.testing.io);
    try test_file.syncDir(final_dir);
    var bytes: [14]u8 = undefined;
    try std.testing.expectEqual(bytes.len, try payload.vtable.read(payload.context, 0, &bytes));
    try std.testing.expectEqualStrings("complete bytes", &bytes);
}

test "native orphan sweep holds the lifecycle gate through its removal visitor" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('4');
    defer _ = sess.close(null, .stay) catch @panic("test_session cleanup failed");
    const store = storage.Store.from(&sess);
    const stored = try store.vtable.open(store.context, .objects, "orphan", .create);
    stored.vtable.close(stored.context);
    var names = std.StringHashMap(void).init(std.testing.allocator);
    defer names.deinit();
    const Probe = struct {
        session: *test_session.Session,
        visited: bool = false,

        fn visit(context: *anyopaque, name: []const u8, _: u64) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectError(error.GateBusy, self.session.base.gate(.exclusive));
            const native_store = storage.Store.from(self.session);
            try native_store.vtable.remove(native_store.context, .objects, name);
            self.visited = true;
        }
    };
    var probe: Probe = .{ .session = &sess };
    try store.vtable.sweep.?(
        store.context,
        std.testing.allocator,
        &names,
        .{
            .context = &probe,
            .visit = Probe.visit,
        },
    );
    try std.testing.expect(probe.visited);
    var gate = try sess.base.gate(.exclusive);
    gate.release();
}
