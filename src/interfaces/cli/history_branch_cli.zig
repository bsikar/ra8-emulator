//! Offline command line branch operations for persistent histories (Slice 20.4).
const std = @import("std");

const history_cli = @import("history_cli.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");

const history = ra8_host.history;
const branches_file = history.branches_file;

const lifecycle = ra8_session.history_lifecycle;
const branches_recover = ra8_session.history_branches_recover;
const codec = ra8_session.history_branches_codec;

fn printBranchItems(out: *std.Io.Writer, items: []const lifecycle.BranchInfo) !void {
    for (items) |it| {
        try out.print("branch {d}: parent {d}, fork {d}, end {d}, children {d} ({s})", .{
            it.id,
            it.parent,
            it.fork_at.r,
            it.recorded_end.r,
            it.child_count,
            @tagName(it.reason),
        });
        if (it.is_live) try out.writeAll(", live");
        if (it.is_kept) try out.writeAll(", kept");
        if (it.is_pinned) try out.writeAll(", pinned");
        try out.writeAll("\n");
    }
}

fn listOneSession(
    allocator: std.mem.Allocator,
    base: *const history.base.Base,
    name: []const u8,
    out: *std.Io.Writer,
) !void {
    var dir = try base.dir.openDir(base.io, name, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(base.io);

    var candidates = try branches_file.readCandidates(base.io, dir, allocator);
    defer candidates.deinit(allocator);

    var rec = try branches_recover.recover(allocator, candidates.current, candidates.temp, null);
    defer rec.graph.deinit();

    const items = try lifecycle.list(allocator, &rec.graph, 0);
    defer allocator.free(items);

    try printBranchItems(out, items);
}

pub fn listBranches(
    allocator: std.mem.Allocator,
    base: *const history.base.Base,
    session_name: ?[]const u8,
    out: *std.Io.Writer,
) !u8 {
    if (session_name) |name| {
        try listOneSession(allocator, base, name, out);
        return 0;
    }

    var entries = try history.catalog.Iterator.init(base);
    while (try entries.next()) |entry| {
        if (entry.kind != .session) continue;
        try out.print("session {s}:\n", .{entry.name});
        listOneSession(allocator, base, entry.name, out) catch |err| {
            try out.print("  error: {s}\n", .{@errorName(err)});
        };
    }
    return 0;
}

pub fn removeBranch(
    allocator: std.mem.Allocator,
    base: *const history.base.Base,
    session_name: []const u8,
    branch_id: u32,
    confirm: bool,
    out: *std.Io.Writer,
) !u8 {
    if (!confirm) return error.ConfirmRequired;

    var dir = try base.dir.openDir(base.io, session_name, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(base.io);

    var id: history.name.Id = undefined;
    @memcpy(&id, history.name.classify(session_name).id);
    const held = (try history.lock.take(base.io, base.dir, &id)) orelse return error.SessionLocked;
    defer held.close(base.io);

    try history.rename.settle(base.io, dir);

    var candidates = try branches_file.readCandidates(base.io, dir, allocator);
    defer candidates.deinit(allocator);

    var rec = try branches_recover.recover(allocator, candidates.current, candidates.temp, null);
    defer rec.graph.deinit();

    // A branches.bin that is there but decodes to nothing is not an empty
    // history: writing the base-only graph back would drop every branch
    // while reporting a removal, so the removal refuses and the file stays.
    if (rec.action == .use_base and (candidates.current != null or candidates.temp != null)) {
        return error.BranchesUnreadable;
    }
    switch (rec.action) {
        .use_temp => try branches_file.settle(base.io, dir),
        .use_current, .use_base => branches_file.cleanupTemp(base.io, dir),
    }

    const plan = try lifecycle.removeBranchPure(&rec.graph, null, branch_id, confirm);
    const encoded = try codec.encodeAlloc(&rec.graph, allocator);
    defer allocator.free(encoded);

    try branches_file.writeAtomic(base.io, dir, encoded);
    try out.print("removed branch {d} ({s})\n", .{ branch_id, @tagName(plan.kind) });
    return 0;
}

const mod = history_cli;
const branch_mod = ra8_session.history_branch;
const Position = ra8_session.history_position.Position;

fn pos(b: u32, r: u64) Position {
    return .{ .branch = b, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

test "history branch ls and rm operate offline on session branches.bin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    var base = try history.base.Base.open(allocator, io, root, .cache);
    defer base.close();

    var session = try history.session.Session.create(&base, .{});
    const id = session.id;

    // Build initial branch graph: root 0 and child 1
    var graph = try branch_mod.BranchGraph.init(allocator);
    defer graph.deinit();

    var n0 = graph.get(0).?;
    n0.recorded_end = pos(0, 100);
    try graph.insertNode(n0);

    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = pos(0, 40),
        .reason = .writes,
        .recorded_end = pos(1, 80),
    });

    const encoded = try codec.encodeAlloc(&graph, allocator);
    defer allocator.free(encoded);
    try branches_file.writeAtomic(io, session.dir, encoded);

    // Close session handles so lock and directory can be reopened offline
    session.dir.close(io);
    session.lock.close(io);

    const session_name = try std.fmt.allocPrint(allocator, "{s}", .{&id});
    defer allocator.free(session_name);

    // 1. List branches
    var list_buf: [4096]u8 = undefined;
    var list_stream: std.Io.Writer = .fixed(&list_buf);
    try std.testing.expectEqual(@as(u8, 0), try listBranches(allocator, &base, session_name, &list_stream));
    const list_out = list_buf[0..list_stream.end];
    try std.testing.expect(std.mem.indexOf(u8, list_out, "branch 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out, "branch 1") != null);

    // 2. Remove branch without confirm -> error
    var rm_buf: [4096]u8 = undefined;
    var rm_stream: std.Io.Writer = .fixed(&rm_buf);
    try std.testing.expectError(
        error.ConfirmRequired,
        removeBranch(allocator, &base, session_name, 1, false, &rm_stream),
    );

    // 3. Remove branch with confirm -> success
    try std.testing.expectEqual(@as(u8, 0), try removeBranch(allocator, &base, session_name, 1, true, &rm_stream));
    const rm_out = rm_buf[0..rm_stream.end];
    try std.testing.expect(std.mem.indexOf(u8, rm_out, "removed branch 1") != null);

    // 4. Verify branch 1 is gone from branches.bin
    var list_buf2: [4096]u8 = undefined;
    var list_stream2: std.Io.Writer = .fixed(&list_buf2);
    try std.testing.expectEqual(@as(u8, 0), try listBranches(allocator, &base, session_name, &list_stream2));
    const list_out2 = list_buf2[0..list_stream2.end];
    try std.testing.expect(std.mem.indexOf(u8, list_out2, "branch 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out2, "branch 1") == null);
}

test "an unreadable branches.bin refuses a removal and is left as it was" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var base = try history.base.Base.open(allocator, io, root, .cache);
    defer base.close();
    var session = try history.session.Session.create(&base, .{});
    const id = session.id;
    try branches_file.writeAtomic(io, session.dir, "not a branch list at all");
    session.dir.close(io);
    session.lock.close(io);
    const session_name = try std.fmt.allocPrint(allocator, "{s}", .{&id});
    defer allocator.free(session_name);

    var out_buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    try std.testing.expectError(error.BranchesUnreadable, removeBranch(allocator, &base, session_name, 1, true, &out));

    var dir = try base.dir.openDir(io, session_name, .{});
    defer dir.close(io);
    const kept = (try branches_file.readAlloc(io, dir, "branches.bin", allocator)).?;
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("not a branch list at all", kept);
}
