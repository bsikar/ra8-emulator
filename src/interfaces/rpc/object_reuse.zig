//! Publishes new loose objects atomically and verifies existing loose bytes
//! before reuse. Linux synchronizes the containing directory after publication.
//! Windows uses a no-replace write-through move, then flushes the final file's
//! data and metadata. Neither platform bypasses the storage device's contract.
const builtin = @import("builtin");
const std = @import("std");

const history = @import("ra8_host").history;
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const StageStore = @import("test_object_stage.zig").StageStore;

const storage = history.storage;
const reuse = @import("ra8_session").history_object_reuse;

pub const prefix = "object-put-";
const max_attempts = 16;

pub const DirSync = struct {
    context: *anyopaque,
    sync: *const fn (*anyopaque) anyerror!void,
};

const TempGen = struct {
    context: *anyopaque,
    next: *const fn (*anyopaque, *[history.name.limits.component]u8) anyerror![]const u8,
};

pub const Options = struct {
    dir_sync: ?DirSync = null,
    temp_gen: ?TempGen = null,
    probe: ?history.move.probe.Probe = null,
};

pub fn putSession(
    gpa: std.mem.Allocator,
    session: *history.session.Session,
    name: []const u8,
    kind: reuse.Kind,
    bytes: []const u8,
) !void {
    const store = storage.Store.from(session);
    var syncer: SessionDirSync = .{ .session = session };
    var gen: RandomTemp = .{ .io = session.base.io };
    var check: SessionIdentity = .{ .session = session };
    return putFull(gpa, store, name, kind, bytes, .{
        .dir_sync = if (builtin.os.tag == .linux) .{ .context = &syncer, .sync = &SessionDirSync.sync } else null,
        .temp_gen = .{ .context = &gen, .next = &RandomTemp.next },
        .probe = session.move_probe,
    }, &check);
}

pub fn put(gpa: std.mem.Allocator, store: storage.Store, name: []const u8, kind: reuse.Kind, bytes: []const u8) !void {
    return putWith(gpa, store, name, kind, bytes, .{});
}

fn putWith(
    gpa: std.mem.Allocator,
    store: storage.Store,
    name: []const u8,
    kind: reuse.Kind,
    bytes: []const u8,
    options: Options,
) !void {
    return putFull(gpa, store, name, kind, bytes, options, null);
}

fn putFull(
    gpa: std.mem.Allocator,
    store: storage.Store,
    name: []const u8,
    kind: reuse.Kind,
    bytes: []const u8,
    options: Options,
    check: ?*SessionIdentity,
) !void {
    _ = try history.paths.leaf(.objects, name);
    var temp_buf: [history.name.limits.component]u8 = undefined;
    var opened = try createTemp(store, name, &temp_buf, options.temp_gen, check);
    defer closeOnce(&opened.file);
    writeAndSync(&opened.file, bytes) catch |err| {
        try cleanupTemp(store, opened.name, check);
        return err;
    };
    if (options.probe) |probe| reachObjectsProbe(probe, .native_before, check, opened.name, name) catch |err| {
        try cleanupTemp(store, opened.name, check);
        return err;
    };
    const publish = if (check) |c|
        storage.publishOwned(c.session, opened.name, name, opened.file.?)
    else
        store.vtable.rename(store.context, .objects, opened.name, name);
    publish catch |err| switch (err) {
        error.PathAlreadyExists => {
            const clean_res = cleanupTemp(store, opened.name, check);
            const reuse_res = existingWith(gpa, store, name, kind, bytes, options.dir_sync);
            try reuse_res;
            try clean_res;
            return;
        },
        else => {
            // A fallback may have persisted a rename intent or published a
            // second link. Cleanup must preserve those recovery inputs.
            try cleanupTemp(store, opened.name, check);
            return err;
        },
    };
    if (options.probe) |probe| try reachObjectsProbe(probe, .native_moved, check, opened.name, name);
    // Read the published name immediately, including after a concurrent move.
    // On Windows the subsequent file sync flushes post-rename metadata too.
    try existingWith(gpa, store, name, kind, bytes, options.dir_sync);
}

pub fn existing(
    gpa: std.mem.Allocator,
    store: storage.Store,
    name: []const u8,
    kind: reuse.Kind,
    bytes: []const u8,
) !void {
    return existingWith(gpa, store, name, kind, bytes, null);
}

fn existingWith(
    gpa: std.mem.Allocator,
    store: storage.Store,
    name: []const u8,
    kind: reuse.Kind,
    bytes: []const u8,
    dir_sync: ?DirSync,
) !void {
    const file = try store.vtable.open(store.context, .objects, name, .update);
    defer file.vtable.close(file.context);
    if (try file.vtable.length(file.context) != bytes.len) return error.ObjectConflict;
    if (kind == .data) {
        var buffer: [4096]u8 = undefined;
        var at: usize = 0;
        while (at < bytes.len) {
            const part = buffer[0..@min(buffer.len, bytes.len - at)];
            try readExact(file, at, part);
            if (!std.mem.eql(u8, part, bytes[at..][0..part.len])) return error.ObjectConflict;
            at += part.len;
        }
    } else {
        // Metadata is bounded by the incoming capture, not an on-disk count.
        const old = try gpa.alloc(u8, bytes.len);
        defer gpa.free(old);
        try readExact(file, 0, old);
        try reuse.validate(gpa, kind, old, bytes);
    }
    // A previous put may have written all bytes or renamed before syncing.
    try file.vtable.sync(file.context);
    if (dir_sync) |ds| try ds.sync(ds.context);
}

const OpenedTemp = struct {
    name: []const u8,
    file: ?storage.ByteFile,
};

fn nextTempName(
    final: []const u8,
    buf: *[history.name.limits.component]u8,
    temp_gen: ?TempGen,
    fallback: *FallbackTemp,
) ![]const u8 {
    const candidate = if (temp_gen) |gen| try gen.next(gen.context, buf) else try fallback.next(buf);
    _ = try history.paths.leaf(.objects, candidate);
    if (!std.mem.startsWith(u8, candidate, prefix) or std.ascii.eqlIgnoreCase(candidate, final)) {
        return error.BadName;
    }
    return candidate;
}

fn createTemp(
    store: storage.Store,
    final: []const u8,
    buf: *[history.name.limits.component]u8,
    temp_gen: ?TempGen,
    check: ?*SessionIdentity,
) !OpenedTemp {
    var fallback: FallbackTemp = .{};
    var attempt: usize = 0;
    while (attempt < max_attempts) : (attempt += 1) {
        const candidate = try nextTempName(final, buf, temp_gen, &fallback);
        const file = store.vtable.open(store.context, .objects, candidate, .create) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        if (check) |c| c.record(candidate, file) catch |err| {
            file.vtable.close(file.context);
            // No identity was established. Preserve the entry for diagnosis.
            return err;
        };
        return .{ .name = candidate, .file = file };
    }
    return error.PathAlreadyExists;
}

fn writeAndSync(file_slot: *?storage.ByteFile, bytes: []const u8) !void {
    const file = file_slot.*.?;
    try file.vtable.write(file.context, 0, bytes);
    try file.vtable.sync(file.context);
}

fn closeOnce(file_slot: *?storage.ByteFile) void {
    if (file_slot.*) |file| {
        file_slot.* = null;
        file.vtable.close(file.context);
    }
}

fn cleanupTemp(store: storage.Store, temp_name: []const u8, check: ?*SessionIdentity) !void {
    if (check) |c| return storage.removeOwned(c.session, temp_name, c.held.?);
    try store.vtable.remove(store.context, .objects, temp_name);
}

fn reachObjectsProbe(
    probe: history.move.probe.Probe,
    phase: history.move.probe.Phase,
    check: ?*SessionIdentity,
    from: []const u8,
    to: []const u8,
) !void {
    if (check) |c| {
        var dir = try history.paths.area(c.session, .objects);
        defer dir.close(c.session.base.io);
        try history.move.probe.reach(probe, phase, dir, from, dir, to);
        return;
    }
    try history.move.probe.reach(probe, phase, undefined, from, undefined, to);
}

const SessionDirSync = struct {
    session: *const history.session.Session,

    fn sync(ctx: *anyopaque) !void {
        const self: *SessionDirSync = @ptrCast(@alignCast(ctx));
        var dir = try history.paths.area(self.session, .objects);
        defer dir.close(self.session.base.io);
        try history.move.file.syncDir(dir);
    }
};

const RandomTemp = struct {
    io: std.Io,

    fn next(ctx: *anyopaque, buf: *[history.name.limits.component]u8) ![]const u8 {
        const self: *RandomTemp = @ptrCast(@alignCast(ctx));
        const id = history.name.newId(self.io);
        return std.fmt.bufPrint(buf, prefix ++ "{s}", .{&id});
    }
};

const FallbackTemp = struct {
    counter: u64 = 0,

    fn next(self: *FallbackTemp, buf: *[history.name.limits.component]u8) ![]const u8 {
        self.counter +%= 1;
        const mix = std.hash.Wyhash.hash(self.counter, std.mem.asBytes(&self));
        return std.fmt.bufPrint(buf, prefix ++ "{x:0>16}{x:0>16}", .{ mix, self.counter });
    }
};

const SessionIdentity = struct {
    session: *history.session.Session,
    held: ?storage.ByteFile = null,

    fn record(self: *SessionIdentity, temp_name: []const u8, byte: storage.ByteFile) !void {
        self.held = byte;
        try storage.verifyOwned(self.session, temp_name, byte);
    }
};

fn readExact(file: storage.ByteFile, offset: u64, bytes: []u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        const count = try file.vtable.read(file.context, offset + at, bytes[at..]);
        if (count == 0) return error.ObjectConflict;
        if (count > bytes.len - at) return error.ObjectConflict;
        at += count;
    }
}

const test_gpa = std.testing.allocator;

const Fake = struct {
    bytes: []const u8,
    fault: enum { none, open, length, read, sync, eof } = .none,
    closes: usize = 0,
    syncs: usize = 0,
    max_read: usize = 3,

    fn cast(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn store(self: *Fake) storage.Store {
        return .{ .context = self, .vtable = &.{ .open = open, .remove = remove, .rename = rename, .list = list } };
    }
    fn open(
        ctx: *anyopaque,
        space: ra8_host.history.layout.Space,
        name: []const u8,
        mode: storage.Mode,
    ) !storage.ByteFile {
        try std.testing.expectEqual(.objects, space);
        try std.testing.expectEqualStrings("object", name);
        try std.testing.expectEqual(.update, mode);
        if (cast(ctx).fault == .open) return error.Injected;
        return .{
            .context = ctx,
            .vtable = &.{
                .read = read,
                .write = write,
                .length = length,
                .truncate = truncate,
                .sync = sync,
                .close = close,
            },
        };
    }
    fn read(ctx: *anyopaque, offset: u64, out: []u8) !usize {
        const self = cast(ctx);
        if (self.fault == .read) return error.Injected;
        if (self.fault == .eof) return 0;
        const at: usize = @intCast(offset);
        const count = @min(out.len, self.bytes.len - at, self.max_read);
        @memcpy(out[0..count], self.bytes[at..][0..count]);
        return count;
    }
    fn length(ctx: *anyopaque) !u64 {
        if (cast(ctx).fault == .length) return error.Injected;
        return cast(ctx).bytes.len;
    }
    fn sync(ctx: *anyopaque) !void {
        const self = cast(ctx);
        self.syncs += 1;
        if (self.fault == .sync) return error.Injected;
    }
    fn close(ctx: *anyopaque) void {
        cast(ctx).closes += 1;
    }
    fn write(_: *anyopaque, _: u64, _: []const u8) !void {
        return error.UnexpectedMutation;
    }
    fn truncate(_: *anyopaque, _: u64) !void {
        return error.UnexpectedMutation;
    }
    fn remove(_: *anyopaque, _: ra8_host.history.layout.Space, _: []const u8) !void {
        return error.UnexpectedMutation;
    }
    fn rename(_: *anyopaque, _: ra8_host.history.layout.Space, _: []const u8, _: []const u8) !void {
        return error.UnexpectedMutation;
    }
    fn list(_: *anyopaque, _: ra8_host.history.layout.Space, _: storage.Visitor) !void {
        return error.UnexpectedOperation;
    }
};

test "existing data handles short reads multiple chunks and zero bytes before syncing" {
    var bytes: [8193]u8 = @splat(42);
    var fake: Fake = .{ .bytes = &bytes };
    try @This().existing(test_gpa, fake.store(), "object", .data, &bytes);
    try std.testing.expectEqual(@as(usize, 1), fake.closes);
    try std.testing.expectEqual(@as(usize, 1), fake.syncs);
    var empty: Fake = .{ .bytes = "" };
    try @This().existing(test_gpa, empty.store(), "object", .data, "");
    try std.testing.expectEqual(@as(usize, 1), empty.syncs);
}

test "partial and same-size corrupted existing data are refused without repair" {
    for ([_][]const u8{ "pa", "Partial" }) |old| {
        var fake: Fake = .{ .bytes = old };
        try std.testing.expectError(
            error.ObjectConflict,
            @This().existing(test_gpa, fake.store(), "object", .data, "partial"),
        );
        try std.testing.expectEqual(@as(usize, 1), fake.closes);
        try std.testing.expectEqual(@as(usize, 0), fake.syncs);
        try std.testing.expectEqualStrings(old, fake.bytes);
    }
}

test "existing-file IO failures propagate and close once including failed sync retry" {
    const faults = [_]@FieldType(Fake, "fault"){ .open, .length, .read, .sync };
    for (faults) |fault| {
        var fake: Fake = .{ .bytes = "partial", .fault = fault };
        try std.testing.expectError(
            error.Injected,
            @This().existing(test_gpa, fake.store(), "object", .data, "partial"),
        );
        try std.testing.expectEqual(@as(usize, if (fault == .open) 0 else 1), fake.closes);
        if (fault == .sync) {
            fake.fault = .none;
            try @This().existing(test_gpa, fake.store(), "object", .data, "partial");
            try std.testing.expectEqual(@as(usize, 2), fake.syncs);
            try std.testing.expectEqual(@as(usize, 2), fake.closes);
        }
    }
    var short: Fake = .{ .bytes = "partial", .fault = .eof };
    try std.testing.expectError(
        error.ObjectConflict,
        @This().existing(test_gpa, short.store(), "object", .data, "partial"),
    );
    try std.testing.expectEqual(@as(usize, 1), short.closes);
    try std.testing.expectEqual(@as(usize, 0), short.syncs);
}

fn makeManifest(id: u32, round: u64) ![]u8 {
    const manifest = ra8_session.history_manifest;
    const position: ra8_session.history_position.Position = .{ .r = round };
    var pages = [_]manifest.PageRef{.{ .space = .cpu0_sram, .page_index = 0, .object = .compute("page") }};
    const value: manifest.Manifest = .{
        .position = position,
        .checkpoint_id = id,
        .pages = &pages,
        .blobs = &.{},
        .root_hash = manifest.computeMerkleRoot(position, id, null, &pages, &.{}),
    };
    var out: std.Io.Writer.Allocating = try .initCapacity(test_gpa, 256);
    defer out.deinit();
    try manifest.encode(&value, &out.writer);
    return test_gpa.dupe(u8, out.written());
}

fn makeTouched(since: u32, words: []const u64) ![]u8 {
    const touched = ra8_session.history_touched_pages;
    var value: touched.Touched = .{ .allocator = test_gpa, .since = since, .masks = @splat(&.{}) };
    value.masks[0] = @constCast(words);
    var out: std.Io.Writer.Allocating = try .initCapacity(test_gpa, 256);
    defer out.deinit();
    try value.encode(&out.writer);
    return test_gpa.dupe(u8, out.written());
}

test "atomic put stages and syncs temp before rename and retries cleanly after write sync or rename failure" {
    var stage: StageStore = .{};
    defer stage.deinit();
    stage.write_limit = 2;
    try std.testing.expectError(
        error.InjectedWrite,
        putWith(test_gpa, stage.store(), "target", .data, "complete", .{ .dir_sync = stage.dirSync() }),
    );
    try std.testing.expect(!stage.final_live);
    try std.testing.expect(!stage.temp_live);
    try std.testing.expectEqual(@as(usize, 0), stage.open_handles);
    try std.testing.expectEqual(@as(usize, 0), stage.renames);

    stage.write_limit = null;
    stage.fail_sync_temp = true;
    try std.testing.expectError(
        error.InjectedSync,
        putWith(test_gpa, stage.store(), "target", .data, "complete", .{ .dir_sync = stage.dirSync() }),
    );
    try std.testing.expect(!stage.final_live);
    try std.testing.expect(!stage.temp_live);
    try std.testing.expectEqual(@as(usize, 0), stage.renames);

    stage.fail_sync_temp = false;
    stage.fail_rename = error.InjectedRename;
    try std.testing.expectError(
        error.InjectedRename,
        putWith(test_gpa, stage.store(), "target", .data, "complete", .{ .dir_sync = stage.dirSync() }),
    );
    try std.testing.expect(!stage.final_live);
    try std.testing.expect(!stage.temp_live);
    try std.testing.expectEqual(@as(usize, 1), stage.renames);

    stage.fail_rename = null;
    stage.fail_dir_sync = true;
    try std.testing.expectError(
        error.InjectedDirSync,
        putWith(test_gpa, stage.store(), "target", .data, "complete", .{ .dir_sync = stage.dirSync() }),
    );
    try std.testing.expect(stage.final_live);
    try std.testing.expectEqualStrings("complete", stage.finalSlice());
    try std.testing.expect(!stage.temp_live);

    stage.fail_dir_sync = false;
    try putWith(test_gpa, stage.store(), "target", .data, "complete", .{ .dir_sync = stage.dirSync() });
    try std.testing.expectEqualStrings("complete", stage.finalSlice());
    try std.testing.expectEqual(@as(usize, 2), stage.final_syncs);
    try std.testing.expectEqual(@as(usize, 2), stage.dir_syncs);
}

test "rename collision preserves valid aliases and rejects conflicts while cleaning owned temp" {
    var stage: StageStore = .{};
    defer stage.deinit();
    const m1 = try makeManifest(1, 4);
    defer test_gpa.free(m1);
    const m2 = try makeManifest(2, 4);
    defer test_gpa.free(m2);
    const m_bad = try makeManifest(3, 5);
    defer test_gpa.free(m_bad);
    try stage.seedFinal("manifest-obj", m1);
    try putWith(test_gpa, stage.store(), "manifest-obj", .manifest, m2, .{ .dir_sync = stage.dirSync() });
    try std.testing.expectEqualSlices(u8, m1, stage.finalSlice());
    try std.testing.expect(!stage.temp_live);
    try std.testing.expectError(
        error.ObjectConflict,
        putWith(
            test_gpa,
            stage.store(),
            "manifest-obj",
            .manifest,
            m_bad,
            .{ .dir_sync = stage.dirSync() },
        ),
    );
    try std.testing.expectEqualSlices(u8, m1, stage.finalSlice());
    try std.testing.expect(!stage.temp_live);

    const t1 = try makeTouched(0, &.{1});
    defer test_gpa.free(t1);
    const t2 = try makeTouched(1, &.{0});
    defer test_gpa.free(t2);
    const t_bad = try makeTouched(0, &.{0});
    defer test_gpa.free(t_bad);
    try stage.seedFinal("touched-obj", t1);
    try putWith(test_gpa, stage.store(), "touched-obj", .touched, t2, .{ .dir_sync = stage.dirSync() });
    try std.testing.expectEqualSlices(u8, t1, stage.finalSlice());
    try std.testing.expect(!stage.temp_live);
    try std.testing.expectError(
        error.ObjectConflict,
        putWith(
            test_gpa,
            stage.store(),
            "touched-obj",
            .touched,
            t_bad,
            .{ .dir_sync = stage.dirSync() },
        ),
    );
    try std.testing.expectEqualSlices(u8, t1, stage.finalSlice());
    try std.testing.expect(!stage.temp_live);
}

test "temp collision never touches foreign temp and cleanup failure propagates with boundary sizes" {
    var stage: StageStore = .{ .foreign_name = "object-put-00000000000000000000000000000001" };
    defer stage.deinit();
    const SeqGen = struct {
        step: usize = 0,
        exhaust: bool = false,
        fn next(ctx: *anyopaque, buf: *[ra8_host.history.name.limits.component]u8) ![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.step += 1;
            if (self.exhaust or self.step == 0) {
                return std.fmt.bufPrint(buf, "object-put-00000000000000000000000000000001", .{});
            }
            return std.fmt.bufPrint(buf, "object-put-00000000000000000000000000000002", .{});
        }
    };
    var gen: SeqGen = .{};
    const max_leaf: [ra8_host.history.name.limits.component]u8 = @splat('a');
    var large: [8193]u8 = @splat(0x5a);
    try putWith(
        test_gpa,
        stage.store(),
        &max_leaf,
        .data,
        &large,
        .{ .temp_gen = .{ .context = &gen, .next = SeqGen.next } },
    );
    try std.testing.expect(!stage.foreign_removed);
    try std.testing.expectEqualSlices(u8, &large, stage.finalSlice());

    try @This().put(test_gpa, stage.store(), "empty-obj", .data, "");
    try std.testing.expectEqualStrings("", stage.finalSlice());

    var exhausted: SeqGen = .{ .exhaust = true };
    try std.testing.expectError(
        error.PathAlreadyExists,
        putWith(
            test_gpa,
            stage.store(),
            "never",
            .data,
            "x",
            .{ .temp_gen = .{ .context = &exhausted, .next = SeqGen.next } },
        ),
    );
    try std.testing.expect(!stage.foreign_removed);

    stage.fail_rename = error.InjectedRename;
    stage.fail_remove = error.InjectedCleanup;
    try std.testing.expectError(error.InjectedCleanup, @This().put(test_gpa, stage.store(), "cleanup-err", .data, "x"));
    try std.testing.expect(stage.temp_live);
    try std.testing.expectEqual(@as(usize, 0), stage.open_handles);
}

test "every partial write prefix leaves no canonical object and leaks no handles" {
    const bytes = "complete payload";
    for (0..bytes.len + 1) |prefix_len| {
        var stage: StageStore = .{ .write_limit = prefix_len };
        defer stage.deinit();
        try std.testing.expectError(error.InjectedWrite, @This().put(test_gpa, stage.store(), "target", .data, bytes));
        try std.testing.expect(!stage.final_live);
        try std.testing.expect(!stage.temp_live);
        try std.testing.expectEqual(@as(usize, 0), stage.open_handles);
        try std.testing.expectEqual(@as(usize, 0), stage.renames);
        stage.write_limit = null;
        try @This().put(test_gpa, stage.store(), "target", .data, bytes);
        try std.testing.expectEqualStrings(bytes, stage.finalSlice());
        try std.testing.expect(stage.final_reads > 0);
        try std.testing.expectEqual(@as(usize, 1), stage.final_syncs);
        try std.testing.expectEqual(@as(usize, 0), stage.open_handles);
    }
}

test "post-publication final flush failure is returned before the directory barrier and retries" {
    var stage: StageStore = .{ .fail_sync_final = true };
    defer stage.deinit();
    try std.testing.expectError(
        error.InjectedFinalSync,
        @This().put(test_gpa, stage.store(), "target", .data, "complete"),
    );
    try std.testing.expect(stage.final_live);
    try std.testing.expect(!stage.temp_live);
    try std.testing.expect(stage.final_reads > 0);
    try std.testing.expectEqual(@as(usize, 0), stage.dir_syncs);
    try std.testing.expectEqual(@as(usize, 0), stage.open_handles);
    stage.fail_sync_final = false;
    try putWith(test_gpa, stage.store(), "target", .data, "complete", .{ .dir_sync = stage.dirSync() });
    try std.testing.expectEqualStrings("complete", stage.finalSlice());
    try std.testing.expectEqual(@as(usize, 1), stage.dir_syncs);
}
