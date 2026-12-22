//! A history root: the one directory sessions live in, opened once and
//! marked as ours. Everything under it is reached through this handle by a
//! single checked name, and `owns` is the boundary every delete passes.
const std = @import("std");

const fixture = @import("test_fixture.zig");
const layout = @import("layout.zig");
const lock = @import("lock.zig");
const metadata = @import("metadata.zig");
const name = @import("name.zig");
const provider = @import("move/provider.zig");
const recovery = @import("recover.zig");
const sweep = @import("sweep.zig");
const test_session = @import("session.zig");

pub const Role = enum { cache, kept, runtime };
pub const Options = struct {
    native_provider: ?provider.Provider = null,
    recover: bool = true,
};

pub const gate_wait = struct {
    pub const tries = 100;
    pub const pause_ms = 10;
};

pub const Gate = struct {
    io: std.Io,
    file: std.Io.File,

    pub fn release(self: *Gate) void {
        self.file.close(self.io);
    }
};

pub const Base = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    role: Role,
    /// The root's resolved absolute path.
    path: []u8,
    native_provider: ?provider.Provider = null,

    /// The root at `path`, made and marked when it is new. `Unmarked` when
    /// the directory already holds something and is not a history root.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8, role: Role) !Base {
        return openConfigured(allocator, io, path, role, .{});
    }

    pub fn openConfigured(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        role: Role,
        options: Options,
    ) !Base {
        if (!std.fs.path.isAbsolute(path)) return error.RelativePath;
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, path, layout.directory_permissions);
        return attach(allocator, io, path, role, true, options);
    }

    /// The root at `path`, which must already be one.
    pub fn existing(allocator: std.mem.Allocator, io: std.Io, path: []const u8, role: Role) !Base {
        return existingConfigured(allocator, io, path, role, .{});
    }

    pub fn existingConfigured(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        role: Role,
        options: Options,
    ) !Base {
        return attach(allocator, io, path, role, false, options);
    }

    fn attach(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        role: Role,
        adopt: bool,
        options: Options,
    ) !Base {
        if (!std.fs.path.isAbsolute(path)) return error.RelativePath;
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(io);
        try verifyPreGate(io, dir, adopt);
        const gate_file = try acquire(io, dir, .exclusive);
        var gate_open = true;
        defer if (gate_open) gate_file.close(io);
        try verifyRoleAndTag(io, dir, role, adopt);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try dir.realPath(io, &buffer);
        var result: Base = .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .role = role,
            .path = try allocator.dupe(u8, buffer[0..len]),
            .native_provider = options.native_provider,
        };
        errdefer allocator.free(result.path);
        gate_file.close(io);
        gate_open = false;
        if (role != .runtime and options.recover) try result.recoverLocked();
        return result;
    }

    fn verifyPreGate(io: std.Io, dir: std.Io.Dir, adopt: bool) !void {
        if (marked(io, dir)) return;
        if (adopt and try empty(io, dir)) return;
        // A concurrent creator may be writing its marker while it
        // holds the gate. Wait on that existing file before deciding.
        const stat = dir.statFile(io, layout.root.gate, .{ .follow_symlinks = false }) catch return error.Unmarked;
        if (stat.kind != .file) return error.Unmarked;
    }

    fn verifyRoleAndTag(io: std.Io, dir: std.Io.Dir, role: Role, adopt: bool) !void {
        if (!marked(io, dir)) {
            if (!adopt or !try empty(io, dir)) return error.Unmarked;
            try metadata.ensure(io, dir, layout.root.marker, markerText(role));
        }
        if (!markedAs(io, dir, role)) return error.WrongRole;
        if (role == .cache) {
            try metadata.ensureTag(io, dir, layout.root.tag, layout.root.tag_text);
            return;
        }
        dir.access(io, layout.root.tag, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        if (tagged(io, dir)) return error.WrongRole;
    }

    pub fn close(self: *Base) void {
        self.dir.close(self.io);
        self.allocator.free(self.path);
    }

    /// Hold the root's gate: shared to publish or reopen a session,
    /// exclusive to decide a deletion. `GateBusy` after about a second.
    pub fn gate(self: *const Base, how: std.Io.File.Lock) !Gate {
        try self.checkMarked();
        return .{ .io = self.io, .file = try acquire(self.io, self.dir, how) };
    }

    /// Pass only when `entry` is a real directory directly inside this
    /// root: one checked component, not a link or a junction, resolving to
    /// exactly the root's path plus that name.
    pub fn owns(self: *const Base, entry: []const u8) error{ BadName, NotFound, OutsideRoot }!void {
        self.checkMarked() catch return error.OutsideRoot;
        _ = try name.component(entry);
        const stat = self.dir.statFile(self.io, entry, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return error.OutsideRoot,
        };
        if (stat.kind != .directory) return error.OutsideRoot;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = self.dir.realPathFile(self.io, entry, &buffer) catch return error.OutsideRoot;
        if (!self.directChild(buffer[0..len], entry)) return error.OutsideRoot;
    }

    /// True when the absolute path `real` is `entry` directly in this root.
    fn directChild(self: *const Base, real: []const u8, entry: []const u8) bool {
        if (real.len != self.path.len + 1 + entry.len) return false;
        if (!std.mem.startsWith(u8, real, self.path) or real[self.path.len] != std.fs.path.sep) return false;
        return std.mem.eql(u8, real[self.path.len + 1 ..], entry);
    }

    /// The absolute path of `entry` in this root, owned by the caller.
    pub fn pathOf(self: *const Base, allocator: std.mem.Allocator, entry: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ self.path, std.fs.path.sep, try name.component(entry) });
    }

    pub fn checkMarked(self: *const Base) error{Unmarked}!void {
        if (!markedAs(self.io, self.dir, self.role)) return error.Unmarked;
    }

    /// Repair a process killed while its lease was parked. Never touch a
    /// held lease or an entry belonging to another host. No recursive delete.
    pub fn recover(self: *const Base) !void {
        try self.recoverLocked();
    }

    pub fn recoverReport(self: *const Base, observer: ?recovery.Observer) !recovery.Report {
        return recovery.runReport(self, observer);
    }

    /// Put right what a killed process left, with the exclusive gate held.
    fn recoverLocked(self: *const Base) !void {
        return recovery.run(self);
    }
};

fn acquire(io: std.Io, dir: std.Io.Dir, how: std.Io.File.Lock) !std.Io.File {
    try metadata.ensure(io, dir, layout.root.gate, "");
    const file = try metadata.empty(io, dir, layout.root.gate, .read_write);
    errdefer file.close(io);
    for (0..gate_wait.tries) |_| {
        if (try file.tryLock(io, how)) return file;
        try std.Io.sleep(io, .fromMilliseconds(gate_wait.pause_ms), .awake);
    }
    return error.GateBusy;
}

fn marked(io: std.Io, dir: std.Io.Dir) bool {
    return markedAs(io, dir, .cache) or markedAs(io, dir, .kept) or markedAs(io, dir, .runtime);
}

fn markedAs(io: std.Io, dir: std.Io.Dir, role: Role) bool {
    metadata.expect(io, dir, layout.root.marker, markerText(role)) catch return false;
    return true;
}

fn markerText(role: Role) []const u8 {
    return switch (role) {
        .cache => layout.root.marker_text,
        .kept => layout.root.kept_marker_text,
        .runtime => layout.root.runtime_marker_text,
    };
}

fn empty(io: std.Io, dir: std.Io.Dir) !bool {
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.name, layout.root.gate)) return false;
    }
    return true;
}

fn tagged(io: std.Io, dir: std.Io.Dir) bool {
    _ = dir.statFile(io, layout.root.tag, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const base = @This();

test "host lifecycle roots have exact markers and cache-only tags" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        layout.root.marker_text,
        try f.cache.dir.readFile(
            fixture.io,
            layout.root.marker,
            &buffer,
        ),
    );
    try std.testing.expectEqualStrings(
        layout.root.tag_text,
        try f.cache.dir.readFile(
            fixture.io,
            layout.root.tag,
            &buffer,
        ),
    );
    try std.testing.expectError(error.FileNotFound, f.kept.dir.access(fixture.io, layout.root.tag, .{}));
    try std.testing.expectError(
        error.WrongRole,
        base.Base.existing(
            fixture.allocator,
            fixture.io,
            f.cache.path,
            .kept,
        ),
    );
}

test "host lifecycle refuses nonempty unmarked roots empty markers and relative paths" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try std.testing.expectError(error.RelativePath, base.Base.open(fixture.allocator, fixture.io, "relative", .cache));
    try f.cache.dir.writeFile(fixture.io, .{ .sub_path = layout.root.marker, .data = "" });
    try std.testing.expectError(error.Unmarked, f.cache.checkMarked());
    try std.testing.expectError(
        error.Unmarked,
        base.Base.existing(
            fixture.allocator,
            fixture.io,
            f.cache.path,
            .cache,
        ),
    );
    try std.testing.expectError(error.Unmarked, base.Base.open(fixture.allocator, fixture.io, f.cache.path, .cache));
}

test "host lifecycle recursive boundary requires exact direct child resolution" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('1');
    defer _ = sess.close(null, .stay) catch @panic("test_session cleanup failed");
    try f.cache.owns(&sess.id);
    try std.testing.expectError(error.BadName, f.cache.owns("../outside"));
    const child = try f.cache.pathOf(fixture.allocator, &sess.id);
    defer fixture.allocator.free(child);
    try std.testing.expect(f.cache.directChild(child, &sess.id));
    try std.testing.expect(!f.cache.directChild(f.cache.path, &sess.id));
    try std.testing.expect(!f.cache.directChild("C:\\outside\\11111111111111111111111111111111", &sess.id));
}

test "host lifecycle lease is made in the root, stays there and is the claim on the name" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('a');
    const id = sess.id;
    var buffer: name.Buffer = undefined;
    const lease = name.lease(&buffer, &id);
    const stat = try f.cache.dir.statFile(fixture.io, lease, .{ .follow_symlinks = false });
    try std.testing.expect(stat.kind == .file);
    try std.testing.expect(stat.size > 0);
    try std.testing.expectError(error.FileNotFound, sess.dir.access(fixture.io, layout.files.lock, .{}));
    const second = try f.cache.dir.openFile(fixture.io, lease, .{ .mode = .read_write });
    try std.testing.expect(!try second.tryLock(fixture.io, .exclusive));
    second.close(fixture.io);
    try std.testing.expectError(error.IdTaken, f.create('a'));
    try std.testing.expectEqual(test_session.Outcome.deleted, try sess.close(null, .stay));
    try std.testing.expectError(error.FileNotFound, f.cache.dir.access(fixture.io, lease, .{}));
    // A lease alone holds the name against a new test_session.
    (try lock.create(fixture.io, f.cache.dir, &id)).close(fixture.io);
    try std.testing.expectError(error.IdTaken, f.create('a'));
}

test "host lifecycle crashed test_session is swept with its lease and a directory without one is protected" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var sess = try f.create('b');
    const id = sess.id;
    fixture.Fixture.abandon(&sess);
    var bare = try f.create('c');
    const bare_id = bare.id;
    fixture.Fixture.abandon(&bare);
    var buffer: name.Buffer = undefined;
    try f.cache.dir.deleteFile(fixture.io, name.lease(&buffer, &bare_id));
    const report = try sweep.run(&f.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 1), report.removed);
    try std.testing.expectError(error.FileNotFound, f.cache.dir.access(fixture.io, name.lease(&buffer, &id), .{}));
    try std.testing.expectError(error.FileNotFound, f.cache.dir.access(fixture.io, &id, .{}));
    try f.cache.dir.access(fixture.io, &bare_id, .{});
    try std.testing.expectError(error.Unmarked, test_session.Session.reopen(&f.cache, bare_id));
}

test "host lifecycle cache attach preserves valid extended tags and rejects outside hardlinks" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try f.cache.dir.deleteFile(fixture.io, layout.root.tag);
    const tag = "Signature: 8a477f597d28d172789f06886806bc55\n# preserved extra comments\n";
    try metadata.ensure(fixture.io, f.cache.dir, layout.root.tag, tag);
    var attached = try base.Base.existing(fixture.allocator, fixture.io, f.cache.path, .cache);
    attached.close();
    try metadata.expect(fixture.io, f.cache.dir, layout.root.tag, tag);
    try f.cache.dir.deleteFile(fixture.io, layout.root.tag);
    try f.tmp.dir.writeFile(fixture.io, .{ .sub_path = "sentinel", .data = "preserved" });
    try f.hardLink("sentinel", f.cache.dir, layout.root.tag);
    try std.testing.expectError(
        error.OutsideRoot,
        base.Base.existing(
            fixture.allocator,
            fixture.io,
            f.cache.path,
            .cache,
        ),
    );
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("preserved", try f.tmp.dir.readFile(fixture.io, "sentinel", &buffer));
}

test "host lifecycle cache attach refuses linked root marker and gate metadata" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(fixture.io, .{ .sub_path = "sentinel", .data = "preserved" });
    try f.cache.dir.deleteFile(fixture.io, layout.root.gate);
    try f.hardLink("sentinel", f.cache.dir, layout.root.gate);
    try std.testing.expectError(error.OutsideRoot, f.cache.gate(.exclusive));
    try f.cache.dir.deleteFile(fixture.io, layout.root.gate);
    try f.cache.dir.deleteFile(fixture.io, layout.root.marker);
    try f.hardLink("sentinel", f.cache.dir, layout.root.marker);
    try std.testing.expectError(error.Unmarked, f.cache.checkMarked());
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("preserved", try f.tmp.dir.readFile(fixture.io, "sentinel", &buffer));
}

test "host lifecycle cache attach rejects metadata symlink and dangling tag without outside writes" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(fixture.io, .{ .sub_path = "sentinel", .data = "preserved" });
    try f.cache.dir.deleteFile(fixture.io, layout.root.tag);
    for ([_][]const u8{ "../sentinel", "../missing-sentinel" }) |target| {
        try fixture.symLink(f.cache.dir, target, layout.root.tag);
        try std.testing.expectError(
            error.OutsideRoot,
            base.Base.existing(
                fixture.allocator,
                fixture.io,
                f.cache.path,
                .cache,
            ),
        );
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings("preserved", try f.tmp.dir.readFile(fixture.io, "sentinel", &buffer));
        try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(fixture.io, "missing-sentinel", .{}));
        try f.cache.dir.deleteFile(fixture.io, layout.root.tag);
    }
}
