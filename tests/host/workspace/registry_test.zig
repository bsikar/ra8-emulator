const std = @import("std");

const workspace = @import("ra8").host.workspace;

const io = std.testing.io;

fn tempPaths(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !struct { base: []u8, store: []u8, home: []u8 } {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const base = try allocator.dupe(u8, buf[0..len]);
    errdefer allocator.free(base);
    const store = try std.fs.path.join(allocator, &.{ base, "registry" });
    errdefer allocator.free(store);
    const home = try std.fs.path.join(allocator, &.{ base, "home" });
    return .{ .base = base, .store = store, .home = home };
}

test "workspace registry creates directory-scoped project and persists metadata across restarts" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dirs = try tempPaths(gpa, &tmp);
    defer gpa.free(dirs.base);
    defer gpa.free(dirs.store);
    defer gpa.free(dirs.home);

    const expected_root = try std.fs.path.join(gpa, &.{ dirs.home, "work", "ra8d2-demo" });
    defer gpa.free(expected_root);

    var created_id: []u8 = undefined;
    {
        var reg = try workspace.Registry.init(gpa, io, dirs.store, dirs.home);
        defer reg.deinit();

        const rec = try reg.create(.{
            .name = "EK-RA8D2 Demo",
            .root = "~/work/ra8d2-demo",
            .preset = "ra8d2",
        });
        created_id = try gpa.dupe(u8, rec.id);
        try std.testing.expect(rec.id.len > 0);
        try std.testing.expectEqualStrings("EK-RA8D2 Demo", rec.name);
        try std.testing.expectEqualStrings(expected_root, rec.root);
        try std.testing.expectEqualStrings("ra8d2", rec.preset);
        try std.testing.expectEqualStrings("", rec.artifact);

        const active = reg.activeWorkspace().?;
        try std.testing.expectEqual(workspace.entry.Kind.directory, (try active.stat("src")).kind);
        try std.testing.expectEqual(workspace.entry.Kind.directory, (try active.stat("build")).kind);
        try std.testing.expectEqual(workspace.entry.Kind.directory, (try active.stat("boards")).kind);
        _ = try active.write("src/app.zig", "pub const ok = true;\n", .{});
    }
    defer gpa.free(created_id);

    // Simulate a backend restart with a fresh Registry reading the persisted index.
    var restarted = try workspace.Registry.init(gpa, io, dirs.store, dirs.home);
    defer restarted.deinit();

    try std.testing.expectEqual(@as(usize, 1), restarted.recordsSlice().len);
    try std.testing.expectEqualStrings(created_id, restarted.activeId());
    try std.testing.expectEqualStrings(expected_root, restarted.recordsSlice()[0].root);
    try std.testing.expectEqualStrings("EK-RA8D2 Demo", restarted.recordsSlice()[0].name);
    try std.testing.expectEqualStrings("ra8d2", restarted.recordsSlice()[0].preset);

    // Re-attaching by empty options re-opens the last persisted active workspace without clobbering files.
    const reopened = try restarted.open(.{});
    try std.testing.expectEqualStrings(created_id, reopened.id);
    try std.testing.expectEqualStrings(expected_root, reopened.root);
    var read_buf: [64]u8 = undefined;
    const read = try restarted.activeWorkspace().?.read("src/app.zig", 0, &read_buf);
    try std.testing.expectEqualStrings("pub const ok = true;\n", read.bytes);
}

test "reconnecting or recreating same root re-attaches without duplicating records" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dirs = try tempPaths(gpa, &tmp);
    defer gpa.free(dirs.base);
    defer gpa.free(dirs.store);
    defer gpa.free(dirs.home);

    var reg = try workspace.Registry.init(gpa, io, dirs.store, dirs.home);
    defer reg.deinit();

    const first = try reg.create(.{
        .id = "ws:alpha",
        .name = "Alpha Project",
        .root = "alpha",
        .preset = "ra8p1",
    });
    const first_root = try gpa.dupe(u8, first.root);
    defer gpa.free(first_root);
    _ = try reg.activeWorkspace().?.write("src/keep.zig", "keep", .{});

    // Calling create again with the same root (even without id) must re-attach instead of duplicating.
    const again = try reg.create(.{
        .name = "Alpha Project",
        .root = first_root,
        .preset = "ra8p1",
        .artifact = "build/firmware.elf",
    });
    try std.testing.expectEqualStrings("ws:alpha", again.id);
    try std.testing.expectEqualStrings(first_root, again.root);
    try std.testing.expectEqualStrings("build/firmware.elf", again.artifact);
    try std.testing.expectEqual(@as(usize, 1), reg.recordsSlice().len);

    // Calling create with the same id and a different root must be rejected as conflict.
    try std.testing.expectError(error.Conflict, reg.create(.{
        .id = "ws:alpha",
        .name = "Conflict",
        .root = "different-dir",
    }));

    // Existing files inside the workspace remain intact.
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("keep", (try reg.activeWorkspace().?.read("src/keep.zig", 0, &buf)).bytes);
}

test "workspace registry rejects traversal paths and preserves files on detach and remove" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dirs = try tempPaths(gpa, &tmp);
    defer gpa.free(dirs.base);
    defer gpa.free(dirs.store);
    defer gpa.free(dirs.home);

    var reg = try workspace.Registry.init(gpa, io, dirs.store, dirs.home);
    defer reg.deinit();

    try std.testing.expectError(error.InvalidPath, reg.create(.{ .name = "Bad", .root = "../escape" }));
    try std.testing.expectError(error.InvalidPath, reg.create(.{ .name = "Bad", .root = "~/../../escape" }));
    try std.testing.expectError(error.InvalidPath, reg.create(.{ .name = "Bad", .artifact = "../outside.elf" }));
    try std.testing.expectError(error.InvalidName, reg.create(.{ .name = "" }));

    const rec = try reg.create(.{ .name = "Persistent", .preset = "ra8e1" });
    const id = try gpa.dupe(u8, rec.id);
    defer gpa.free(id);
    const root_path = try gpa.dupe(u8, rec.root);
    defer gpa.free(root_path);
    _ = try reg.activeWorkspace().?.write("src/hello.txt", "hello", .{});

    try reg.detach();
    try std.testing.expect(reg.activeWorkspace() == null);
    try std.testing.expect(reg.current() == null);
    try std.testing.expectEqual(@as(usize, 1), reg.recordsSlice().len);

    // Re-open by id restores active handle.
    const reopened = try reg.open(.{ .id = id });
    try std.testing.expectEqualStrings(root_path, reopened.root);
    try std.testing.expect(reg.activeWorkspace() != null);

    // Removing unregisters metadata without deleting files on disk.
    try reg.remove(id);
    try std.testing.expectEqual(@as(usize, 0), reg.recordsSlice().len);
    try std.testing.expect(reg.activeWorkspace() == null);

    var dir = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer dir.close(io);
    const kept = try dir.readFileAlloc(io, "src/hello.txt", gpa, .limited(64));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("hello", kept);
}
