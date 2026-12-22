//! One immutable closed-payload rename intent, resolved by exact identities.
const builtin = @import("builtin");
const std = @import("std");

const fixture = @import("test_fixture.zig");
const h = @import("root.zig");
const test_file = @import("move/file.zig");
const test_note = @import("layout.zig").files.renaming;
const test_session = @import("session.zig");

const file = h.move.file;
pub const limits = struct {
    pub const note = 4096;
};
pub const Note = struct {
    version: u32,
    space: h.layout.Space,
    from: []const u8,
    to: []const u8,
    top: file.State,
    area: file.State,
    source: file.State,
};
pub const Pending = struct {
    parsed: std.json.Parsed(Note),
    inode: std.Io.File.INode,

    pub fn deinit(self: *Pending) void {
        self.parsed.deinit();
    }
};

pub fn begin(
    io: std.Io,
    top: std.Io.Dir,
    dir: std.Io.Dir,
    space: h.layout.Space,
    from: []const u8,
    to: []const u8,
) !void {
    _ = try h.paths.leaf(space, from);
    _ = try h.paths.leaf(space, to);
    const source = try file.state(dir, from);
    if (source.kind != .file or source.links != 1) return error.UnexpectedLinkCount;
    const note: Note = .{
        .version = 1,
        .space = space,
        .from = from,
        .to = to,
        .top = try file.here(top),
        .area = try file.here(dir),
        .source = source,
    };
    const bytes = try std.json.Stringify.valueAlloc(std.heap.page_allocator, note, .{});
    defer std.heap.page_allocator.free(bytes);
    if (bytes.len > limits.note) return error.BadMetadata;
    const held = try top.createFile(
        io,
        h.layout.files.renaming,
        .{ .read = true, .exclusive = true, .resolve_beneath = true },
    );
    defer held.close(io);
    try h.metadata.ordinary(try held.stat(io));
    try held.writeStreamingAll(io, bytes);
    try held.sync(io);
    try file.syncDir(top);
}
pub fn linked(
    io: std.Io,
    top: std.Io.Dir,
    dir: std.Io.Dir,
    space: h.layout.Space,
    from: []const u8,
    to: []const u8,
) !void {
    return linkedProbed(io, top, dir, space, from, to, null);
}
pub fn linkedProbed(
    io: std.Io,
    top: std.Io.Dir,
    dir: std.Io.Dir,
    space: h.layout.Space,
    from: []const u8,
    to: []const u8,
    probe: ?h.move.probe.Probe,
) !void {
    try settle(io, top);
    try begin(io, top, dir, space, from, to);
    const inode = (try top.statFile(io, h.layout.files.renaming, .{ .follow_symlinks = false })).inode;
    file.carryProbed(dir, from, dir, to, probe) catch |err| {
        switch (err) {
            error.PathAlreadyExists, error.UnexpectedKind, error.UnexpectedLinkCount => try erase(io, top, inode),
            else => {},
        }
        return err;
    };
    try erase(io, top, inode);
}
/// Inspect an intent without settling it. The returned text is owned.
pub fn pending(io: std.Io, top: std.Io.Dir) !?Pending {
    const held = h.metadata.open(io, top, h.layout.files.renaming, .read_only) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer held.close(io);
    const stat = try held.stat(io);
    if (stat.size == 0 or stat.size > limits.note) return error.BadMetadata;
    var bytes: [limits.note]u8 = undefined;
    const count = try held.readPositionalAll(io, bytes[0..@intCast(stat.size)], 0);
    if (count != stat.size) return error.BadMetadata;
    const parsed = std.json.parseFromSlice(
        Note,
        std.heap.page_allocator,
        bytes[0..count],
        .{ .allocate = .alloc_always },
    ) catch return error.BadMetadata;
    return .{ .parsed = parsed, .inode = stat.inode };
}

pub fn settle(io: std.Io, top: std.Io.Dir) !void {
    var held = (try pending(io, top)) orelse return;
    defer held.deinit();
    const state = try inspect(io, top, held.parsed.value);
    defer state.dir.close(io);
    const note = held.parsed.value;
    if (state.source and state.target) try file.finish(state.dir, note.from, state.dir, note.to);
    try erase(io, top, held.inode);
}

/// Pin only the extant recovery inputs of one validated intent. The caller
/// holds the lifecycle gate until its object sweep finishes. Settlement on
/// retry/reopen clears the intent; any leftover source then becomes garbage.
pub fn protect(io: std.Io, top: std.Io.Dir, allocator: std.mem.Allocator, names: *std.StringHashMap(void)) !void {
    var held = (try pending(io, top)) orelse return;
    defer held.deinit();
    const note = held.parsed.value;
    const state = try inspect(io, top, note);
    defer state.dir.close(io);
    if (note.space != .objects) return;
    if (state.source) try pin(allocator, names, note.from);
    if (state.target) try pin(allocator, names, note.to);
}

fn pin(allocator: std.mem.Allocator, names: *std.StringHashMap(void), text: []const u8) !void {
    if (names.contains(text)) return;
    const key = try allocator.dupe(u8, text);
    errdefer allocator.free(key);
    try names.put(key, {});
}

const Inspected = struct { dir: std.Io.Dir, source: bool, target: bool };

/// Inspection has no namespace effects. Both settlement and sweeping must
/// refuse the same incomplete, replaced or wrongly linked recovery inputs.
fn inspect(io: std.Io, top: std.Io.Dir, note: Note) !Inspected {
    if (note.version != 1 or note.source.kind != .file or note.source.links != 1) return error.BadMetadata;
    _ = try h.paths.leaf(note.space, note.from);
    _ = try h.paths.leaf(note.space, note.to);
    if (!note.top.same(try file.here(top))) return error.IdentityConflict;
    var dir = try top.openDir(
        io,
        if (note.space == .top) "." else @tagName(note.space),
        .{ .iterate = true, .follow_symlinks = false },
    );
    errdefer dir.close(io);
    if (!note.area.same(try file.here(dir))) return error.IdentityConflict;
    const source = try optionalFileState(dir, note.from);
    const target = try optionalFileState(dir, note.to);
    try verifyRenameLinks(note.source, source, target);
    return .{ .dir = dir, .source = source != null, .target = target != null };
}

fn optionalFileState(dir: std.Io.Dir, leaf: []const u8) !?file.State {
    return file.state(dir, leaf) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn verifyRenameLinks(expected: file.State, source: ?file.State, target: ?file.State) !void {
    if (source) |old| return verifySourcePresent(expected, old, target);
    const new = target orelse return error.IdentityConflict;
    if (!expected.same(new) or new.links != 1) return error.IdentityConflict;
}

fn verifySourcePresent(expected: file.State, old: file.State, target: ?file.State) !void {
    if (!expected.same(old)) return error.IdentityConflict;
    const new = target orelse {
        if (old.links != 1) return error.UnexpectedLinkCount;
        return;
    };
    if (!expected.same(new)) return error.IdentityConflict;
    if (old.links != 2 or new.links != 2) return error.UnexpectedLinkCount;
}
fn erase(io: std.Io, top: std.Io.Dir, inode: std.Io.File.INode) !void {
    const stat = try top.statFile(io, h.layout.files.renaming, .{ .follow_symlinks = false });
    try h.metadata.ordinary(stat);
    if (stat.inode != inode) return error.IdentityConflict;
    try top.deleteFile(io, h.layout.files.renaming);
    try file.syncDir(top);
}

const test_io = fixture.io;
const rename = @This();

test "reading a pending rename owns its names and leaves intent and bytes unchanged" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('9');
    defer fixture.Fixture.abandon(&sess);
    const index = try sess.dir.openDir(test_io, "index", .{});
    defer index.close(test_io);
    try index.writeFile(test_io, .{ .sub_path = "a", .data = "pending" });
    const directory: test_file.State = .{
        .device_major = 0,
        .device_minor = 0,
        .inode = 1,
        .links = 1,
        .kind = .directory,
    };
    const source: test_file.State = .{ .device_major = 0, .device_minor = 0, .inode = 2, .links = 1, .kind = .file };
    const encoded = try std.json.Stringify.valueAlloc(
        std.testing.allocator,
        rename.Note{
            .version = 1,
            .space = .index,
            .from = "a",
            .to = "b",
            .top = directory,
            .area = directory,
            .source = source,
        },
        .{},
    );
    defer std.testing.allocator.free(encoded);
    try sess.dir.writeFile(test_io, .{ .sub_path = test_note, .data = encoded });
    const before = try sess.dir.readFileAlloc(test_io, test_note, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(before);
    var pending_note = (try rename.pending(test_io, sess.dir)).?;
    defer pending_note.deinit();
    try std.testing.expectEqualStrings("a", pending_note.parsed.value.from);
    try std.testing.expectEqualStrings("b", pending_note.parsed.value.to);
    const after = try sess.dir.readFileAlloc(test_io, test_note, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try index.access(test_io, "a", .{});
    try std.testing.expectError(error.FileNotFound, index.access(test_io, "b", .{}));
}

test "host lifecycle linked rename moves the bytes, refuses a taken name and leaves no test_note" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('1');
    defer fixture.Fixture.abandon(&sess);
    var log = try sess.dir.openDir(test_io, "log", .{ .iterate = true });
    defer log.close(test_io);
    try log.writeFile(test_io, .{ .sub_path = "events.part", .data = "event bytes" });
    try log.writeFile(test_io, .{ .sub_path = "taken", .data = "taken sentinel" });
    try std.testing.expectError(
        error.PathAlreadyExists,
        rename.linked(
            test_io,
            sess.dir,
            log,
            .log,
            "events.part",
            "taken",
        ),
    );
    try std.testing.expectError(error.FileNotFound, sess.dir.access(test_io, test_note, .{}));
    try rename.linked(test_io, sess.dir, log, .log, "events.part", "events");
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("event bytes", try log.readFile(test_io, "events", &buffer));
    try std.testing.expectEqualStrings("taken sentinel", try log.readFile(test_io, "taken", &buffer));
    try std.testing.expectError(error.FileNotFound, log.access(test_io, "events.part", .{}));
    try std.testing.expectError(error.FileNotFound, sess.dir.access(test_io, test_note, .{}));
    try std.testing.expectEqual(@as(u32, 1), (try test_file.state(log, "events")).links);
}

test "host lifecycle killed linked rename is ended from its test_note when the test_session reopens" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('2');
    const id = sess.id;
    try sess.dir.writeFile(test_io, .{ .sub_path = "log/a.part", .data = "linked bytes" });
    try sess.dir.writeFile(test_io, .{ .sub_path = "log/b.part", .data = "unlinked bytes" });
    try sess.keep();
    // Record the immutable intent before the link.
    var log = try sess.dir.openDir(test_io, "log", .{});
    try rename.begin(test_io, sess.dir, log, .log, "a.part", "a");
    try test_file.link(log, "a.part", log, "a");
    log.close(test_io);

    fixture.Fixture.abandon(&sess);
    sess = try test_session.Session.reopen(&f.cache, id);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("linked bytes", try sess.dir.readFile(test_io, "log/a", &buffer));
    try std.testing.expectError(error.FileNotFound, sess.dir.access(test_io, "log/a.part", .{}));
    try std.testing.expectError(error.FileNotFound, sess.dir.access(test_io, test_note, .{}));
    // Killed after the test_note and before the link: nothing has happened.
    log = try sess.dir.openDir(test_io, "log", .{});
    try rename.begin(test_io, sess.dir, log, .log, "b.part", "b");
    log.close(test_io);
    try rename.settle(test_io, sess.dir);
    try std.testing.expectEqualStrings("unlinked bytes", try sess.dir.readFile(test_io, "log/b.part", &buffer));
    try std.testing.expectError(error.FileNotFound, sess.dir.access(test_io, "log/b", .{}));
    // Incomplete or conflicting metadata is retained with a precise error.
    try sess.dir.writeFile(test_io, .{ .sub_path = test_note, .data = "{\"version\":" });
    try std.testing.expectError(error.BadMetadata, rename.settle(test_io, sess.dir));
    try std.testing.expectEqualStrings("{\"version\":", try sess.dir.readFile(test_io, test_note, &buffer));
    try sess.dir.deleteFile(test_io, test_note);
    log = try sess.dir.openDir(test_io, "log", .{});
    try rename.begin(test_io, sess.dir, log, .log, "b.part", "a");
    log.close(test_io);
    try std.testing.expectError(error.IdentityConflict, rename.settle(test_io, sess.dir));
    try std.testing.expectEqualStrings("unlinked bytes", try sess.dir.readFile(test_io, "log/b.part", &buffer));
    try std.testing.expectEqualStrings("linked bytes", try sess.dir.readFile(test_io, "log/a", &buffer));
    fixture.Fixture.abandon(&sess);
}
