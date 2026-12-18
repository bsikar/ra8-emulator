//! Lifecycle dispatch keeps native host moves first and supplies authority.
const builtin = @import("builtin");
const std = @import("std");

const bridge = @import("bridge.zig");
const Context = @import("context.zig").Context;
const fixture = @import("../test_fixture.zig");
const intent = @import("intent.zig");
const name = @import("../name.zig");
const preserve = @import("move.zig").preserve;
const probe_api = @import("probe.zig");
const test_context = @import("context.zig");
const tree = @import("tree.zig");

pub fn directory(context: Context, from: []const u8, to: []const u8, purpose: []const u8, probe: ?tree.Probe) !void {
    const base = context.source;
    if (builtin.os.tag != .linux or
        base.native_provider == null or
        (if (probe) |hook| hook.force_fallback else false)) return tree.directoryProbed(
        base.allocator,
        base.io,
        base.dir,
        from,
        context.target.dir,
        to,
        purpose,
        probe,
    );
    var buffer: name.Buffer = undefined;
    const anchor = try intent.leaf(&buffer, name.classify(from).id);
    if (present(base.io, base.dir, anchor)) {
        const parsed = try intent.read(base.allocator, base.io, base.dir, anchor, true);
        defer parsed.deinit();
        return bridge.settle(context, base.native_provider.?, parsed.value);
    }
    if (try tree.moving(base.io, base.dir, from)) return tree.directoryProbed(
        base.allocator,
        base.io,
        base.dir,
        from,
        context.target.dir,
        to,
        purpose,
        probe,
    );
    try context.validate(from);
    {
        var source = try base.dir.openDir(base.io, from, .{ .iterate = true, .follow_symlinks = false });
        defer source.close(base.io);
        try tree.preflight(base.io, source, 0);
    }
    try probe_api.reach(probe, .native_before, base.dir, from, context.target.dir, to);
    preserve(base.io, base.dir, from, context.target.dir, to) catch |err| switch (err) {
        error.OperationUnsupported => try bridge.move(context, from, to, purpose),
        else => return err,
    };
    try probe_api.reach(probe, .native_moved, base.dir, from, context.target.dir, to);
}

fn present(io: std.Io, root: std.Io.Dir, path: []const u8) bool {
    _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const dispatch = @This();

test "native lifecycle dispatch preserves an existing foreign empty destination" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var session = try f.create('f');
    defer fixture.Fixture.abandon(&session);
    try f.cache.dir.createDir(fixture.io, "foreign", .default_dir);
    const before = try f.cache.dir.statFile(fixture.io, "foreign", .{});
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    try std.testing.expectError(
        error.PathAlreadyExists,
        dispatch.directory(
            .{
                .source = &f.cache,
                .target = &f.cache,
                .authorities = &.{ gate.file, session.lock },
            },
            &session.id,
            "foreign",
            "publish\n",
            null,
        ),
    );
    const after = try f.cache.dir.statFile(fixture.io, "foreign", .{});
    try std.testing.expectEqual(before.inode, after.inode);
    var dir = try f.cache.dir.openDir(fixture.io, "foreign", .{ .iterate = true });
    defer dir.close(fixture.io);
    var entries = dir.iterate();
    try std.testing.expect((try entries.next(fixture.io)) == null);
}

test "Windows native peer activation stays off even when a native provider is attached" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var session = try f.create('b');
    var moved = false;
    defer if (!moved) fixture.Fixture.abandon(&session);

    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const ctx: test_context.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, session.lock },
    };

    if (builtin.os.tag == .windows) {
        f.cache.native_provider = .{ .executable = "C:\\nonexistent-native-move-peer.exe", .sha256 = @splat('0') };
        defer f.cache.native_provider = null;
        try std.testing.expectError(
            error.OperationUnsupported,
            bridge.move(
                ctx,
                &session.id,
                "relocated",
                "publish\n",
            ),
        );

        session.dir.close(fixture.io);
        session.lock.close(fixture.io);
        moved = true;
        try dispatch.directory(
            .{ .source = &f.cache, .target = &f.cache, .authorities = &.{gate.file} },
            &session.id,
            "trash-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "trash\n",
            null,
        );
        try f.cache.dir.access(fixture.io, "trash-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .{});
    } else {
        try std.testing.expect(f.cache.native_provider == null);
        try std.testing.expectError(
            error.NativePeerUnavailable,
            bridge.move(
                ctx,
                &session.id,
                "relocated",
                "publish\n",
            ),
        );
    }
}
