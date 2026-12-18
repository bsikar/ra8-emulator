//! Thin workspace routes onto host workspace registry and file operations.
const std = @import("std");

const Ack = @import("session/rpc.zig").Ack;
const builds = @import("build.zig");
const Context = @import("session/handlers.zig").Context;
const host = @import("ra8_host").workspace;
const project = @import("project.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_rpc = @import("session/rpc.zig");
const session_server = @import("session/server.zig");
const wire = @import("workspace_wire.zig");

pub const routes = .{
    .{ @backingInt(wire.Method.list), list },
    .{ @backingInt(wire.Method.stat), stat },
    .{ @backingInt(wire.Method.read), read },
    .{ @backingInt(wire.Method.write), write },
    .{ @backingInt(wire.Method.watch), watch },
    .{ @backingInt(wire.Method.unwatch), unwatch },
    .{ @backingInt(wire.Method.create), create },
    .{ @backingInt(wire.Method.open), open },
    .{ @backingInt(wire.Method.info), info },
    .{ @backingInt(wire.Method.list_workspaces), listWorkspaces },
    .{ @backingInt(wire.Method.detach), detach },
    .{ @backingInt(wire.Method.remove), remove },
    .{ @backingInt(wire.Method.tree), tree },
    .{ @backingInt(wire.Method.create_entry), createEntry },
    .{ @backingInt(wire.Method.move_entry), moveEntry },
    .{ @backingInt(wire.Method.delete_entry), deleteEntry },
    .{ @backingInt(wire.Method.meta), meta },
    .{ @backingInt(wire.Method.read_text), readText },
    .{ @backingInt(wire.Method.search), search },
};

pub fn list(context: *Context, args: wire.List) rpc.Outcome(wire.Page) {
    const root = context.workspace orelse return refuse(wire.Page, error.Unavailable);
    if (args.limit == 0 or args.limit > host.max_page_entries) return .{ .err = .bad_args };
    var entries: [host.max_page_entries]host.Entry = undefined;
    var names: [16_384]u8 = undefined;
    const page = root.list(
        args.path,
        args.offset,
        entries[0..args.limit],
        &names,
    ) catch |err| return refuse(
        wire.Page,
        err,
    );
    var out: std.Io.Writer = .fixed(context.scratch[0..@min(context.scratch.len, 65_536)]);
    std.json.Stringify.value(page.entries, .{}, &out) catch |err| return refuse(wire.Page, err);
    return .{
        .ok = .{
            .offset = args.offset,
            .count = @intCast(page.entries.len),
            .more = @intFromBool(page.more),
            .entries = out.buffered(),
        },
    };
}

pub fn stat(context: *Context, args: wire.Path) rpc.Outcome(wire.Version) {
    const root = context.workspace orelse return refuse(wire.Version, error.Unavailable);
    return .{ .ok = root.stat(args.path) catch |err| return refuse(wire.Version, err) };
}

pub fn read(context: *Context, args: wire.Read) rpc.Outcome(wire.Contents) {
    const root = context.workspace orelse return refuse(wire.Contents, error.Unavailable);
    if (context.scratch.len < wire.version_bytes or
        args.length > host.max_file_bytes or
        args.length > context.scratch.len - wire.version_bytes) return refuse(wire.Contents, error.TooLarge);
    const found = root.read(
        args.path,
        args.offset,
        context.scratch[wire.version_bytes..][0..args.length],
    ) catch |err| return refuse(wire.Contents, err);
    const version = wire.encodeVersion(
        found.version,
        context.scratch[0..wire.version_bytes],
    ) catch |err| return refuse(
        wire.Contents,
        err,
    );
    return .{ .ok = .{ .version = version, .eof = @intFromBool(found.eof), .bytes = found.bytes } };
}

pub fn write(context: *Context, args: wire.Write) rpc.Outcome(wire.Version) {
    const root = context.workspace orelse return refuse(wire.Version, error.Unavailable);
    const expected = wire.decodeVersion(args.expected) catch return .{ .err = .bad_args };
    return .{ .ok = root.write(args.path, args.bytes, expected) catch |err| return refuse(wire.Version, err) };
}

pub fn watch(context: *Context, args: wire.Path) rpc.Outcome(wire.Watch) {
    const root = context.workspace orelse return refuse(wire.Watch, error.Unavailable);
    var buffer: [host.path.capacity]u8 = undefined;
    const path = host.path.normalize(args.path, &buffer) catch |err| return refuse(wire.Watch, err);
    const version = root.observe(path) catch |err| return refuse(wire.Watch, err);
    return .{
        .ok = .{
            .id = context.workspace_watches.add(path, version) catch |err| return refuse(wire.Watch, err),
        },
    };
}

pub fn unwatch(context: *Context, args: wire.Watch) rpc.Outcome(Ack) {
    if (context.workspace == null) return refuse(Ack, error.Unavailable);
    context.workspace_watches.remove(args.id) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn create(context: *Context, args: wire.Create) rpc.Outcome(wire.Info) {
    const reg = context.workspace_registry orelse return refuse(wire.Info, error.Unavailable);
    const rec = reg.create(.{
        .id = args.id,
        .name = args.name,
        .root = args.root,
        .preset = args.preset,
        .artifact = args.artifact,
        .scaffold_dirs = true,
    }) catch |err| return refuse(wire.Info, err);
    syncContext(context, reg);
    return .{ .ok = infoFromRecord(rec) };
}

pub fn open(context: *Context, args: wire.Open) rpc.Outcome(wire.Info) {
    const reg = context.workspace_registry orelse return refuse(wire.Info, error.Unavailable);
    const rec = reg.open(.{
        .id = args.id,
        .root = args.root,
        .scaffold_dirs = true,
    }) catch |err| return refuse(wire.Info, err);
    syncContext(context, reg);
    return .{ .ok = infoFromRecord(rec) };
}

pub fn info(context: *Context, _: struct {}) rpc.Outcome(wire.Info) {
    if (context.workspace_registry) |reg| {
        if (reg.current()) |rec| return .{ .ok = infoFromRecord(rec) };
        return .{ .ok = emptyInfo() };
    }
    const ws = context.workspace orelse return refuse(wire.Info, error.Unavailable);
    const cap = @min(context.scratch.len, host.path.capacity);
    const len = ws.dir.realPath(ws.io, context.scratch[0..cap]) catch |err| return refuse(wire.Info, err);
    const root_path = context.scratch[0..len];
    return .{
        .ok = .{
            .attached = 1,
            .id = "",
            .name = host.store.displayNameFromPath(root_path),
            .root = root_path,
            .preset = "",
            .artifact = "",
            .created_ns = 0,
            .updated_ns = 0,
        },
    };
}

pub fn listWorkspaces(context: *Context, _: struct {}) rpc.Outcome(wire.RegistryPage) {
    const reg = context.workspace_registry orelse return refuse(wire.RegistryPage, error.Unavailable);
    const records = reg.recordsSlice();
    var out: std.Io.Writer = .fixed(context.scratch[0..@min(context.scratch.len, 65_536)]);
    host.store.writeRecordsJson(records, &out) catch |err| return refuse(wire.RegistryPage, err);
    return .{
        .ok = .{
            .count = @intCast(@min(records.len, host.store.max_workspaces)),
            .active_id = reg.activeId(),
            .entries = out.buffered(),
        },
    };
}

pub fn detach(context: *Context, _: struct {}) rpc.Outcome(Ack) {
    const reg = context.workspace_registry orelse return refuse(Ack, error.Unavailable);
    reg.detach() catch |err| return refuse(Ack, err);
    syncContext(context, reg);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn remove(context: *Context, args: wire.Id) rpc.Outcome(Ack) {
    const reg = context.workspace_registry orelse return refuse(Ack, error.Unavailable);
    reg.remove(args.id) catch |err| return refuse(Ack, err);
    syncContext(context, reg);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn tree(context: *Context, args: wire.Tree) rpc.Outcome(wire.TreePage) {
    const root = context.workspace orelse return refuse(wire.TreePage, error.Unavailable);
    var work: WorkAlloc = .init(context, host.tree_mod.max_json_bytes);
    defer work.deinit();
    const res = root.tree(work.allocator(), .{
        .path = args.path,
        .max_depth = args.max_depth,
        .max_entries = args.max_entries,
        .flags = args.flags,
    }, work.json_out) catch |err| return refuse(wire.TreePage, err);
    return .{
        .ok = .{
            .count = res.count,
            .truncated = @intFromBool(res.truncated),
            .entries = res.json,
        },
    };
}

pub fn createEntry(context: *Context, args: wire.CreateEntry) rpc.Outcome(wire.Version) {
    const root = context.workspace orelse return refuse(wire.Version, error.Unavailable);
    const ver = root.createEntry(
        args.path,
        args.kind,
        args.mkdir_p != 0,
    ) catch |err| return refuse(wire.Version, err);
    return .{ .ok = ver };
}

pub fn moveEntry(context: *Context, args: wire.MoveEntry) rpc.Outcome(wire.Version) {
    const root = context.workspace orelse return refuse(wire.Version, error.Unavailable);
    const ver = root.moveEntry(
        args.from,
        args.to,
        args.overwrite != 0,
    ) catch |err| return refuse(wire.Version, err);
    return .{ .ok = ver };
}

pub fn deleteEntry(context: *Context, args: wire.DeleteEntry) rpc.Outcome(Ack) {
    const root = context.workspace orelse return refuse(Ack, error.Unavailable);
    root.deleteEntry(args.path, args.recursive != 0) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn meta(context: *Context, args: wire.Path) rpc.Outcome(wire.Meta) {
    const root = context.workspace orelse return refuse(wire.Meta, error.Unavailable);
    return .{ .ok = root.meta(args.path) catch |err| return refuse(wire.Meta, err) };
}

pub fn readText(context: *Context, args: wire.ReadText) rpc.Outcome(wire.TextContents) {
    const root = context.workspace orelse return refuse(wire.TextContents, error.Unavailable);
    if (context.scratch.len < wire.version_bytes or
        args.length > host.max_file_bytes or
        args.length > context.scratch.len - wire.version_bytes)
    {
        return refuse(wire.TextContents, error.TooLarge);
    }
    const found = root.readText(
        args.path,
        args.offset,
        context.scratch[wire.version_bytes..][0..args.length],
        args.reject_binary != 0,
    ) catch |err| return refuse(wire.TextContents, err);
    const version = wire.encodeVersion(
        found.version,
        context.scratch[0..wire.version_bytes],
    ) catch |err| return refuse(wire.TextContents, err);
    return .{
        .ok = .{
            .version = version,
            .eof = @intFromBool(found.eof),
            .binary = @intFromBool(found.binary),
            .bytes = found.bytes,
        },
    };
}

pub fn search(context: *Context, args: wire.Search) rpc.Outcome(wire.SearchResult) {
    const root = context.workspace orelse return refuse(wire.SearchResult, error.Unavailable);
    var work: WorkAlloc = .init(context, host.search_mod.max_json_bytes);
    defer work.deinit();
    const res = root.search(work.allocator(), .{
        .path = args.path,
        .query = args.query,
        .flags = args.flags,
        .max_results = args.max_results,
        .max_files = args.max_files,
    }, work.json_out) catch |err| return refuse(wire.SearchResult, err);
    return .{
        .ok = .{
            .file_count = res.file_count,
            .match_count = res.match_count,
            .searched_files = res.searched_files,
            .skipped_binary = res.skipped_binary,
            .truncated = @intFromBool(res.truncated),
            .results = res.json,
        },
    };
}

const WorkAlloc = struct {
    json_out: []u8,
    arena: ?std.heap.ArenaAllocator = null,
    fba: std.heap.FixedBufferAllocator = undefined,

    fn init(context: *Context, max_json: usize) WorkAlloc {
        if (context.gpa) |gpa| {
            const cap = @min(context.scratch.len, max_json);
            return .{
                .json_out = context.scratch[0..cap],
                .arena = std.heap.ArenaAllocator.init(gpa),
            };
        }
        const cap = @min(context.scratch.len / 4, max_json);
        return .{
            .json_out = context.scratch[0..cap],
            .fba = std.heap.FixedBufferAllocator.init(context.scratch[cap..]),
        };
    }

    fn allocator(self: *WorkAlloc) std.mem.Allocator {
        if (self.arena) |*a| return a.allocator();
        return self.fba.allocator();
    }

    fn deinit(self: *WorkAlloc) void {
        if (self.arena) |*a| a.deinit();
    }
};

fn syncContext(context: *Context, reg: *host.Registry) void {
    project.forget(context);
    builds.forget(context);
    context.workspace_watches.clear();
    const active = reg.activeWorkspace();
    context.workspace = active;
    context.project_base_workspace = active;
    if (context.workspace_sync) |sync| {
        sync.syncFn(sync.context, context);
        return;
    }
    if (context.project) |proj| {
        if (active) |ws| proj.base = ws;
    }
}

fn infoFromRecord(rec: host.Record) wire.Info {
    return .{
        .attached = 1,
        .id = rec.id,
        .name = rec.name,
        .root = rec.root,
        .preset = rec.preset,
        .artifact = rec.artifact,
        .created_ns = rec.created_ns,
        .updated_ns = rec.updated_ns,
    };
}

fn emptyInfo() wire.Info {
    return .{
        .attached = 0,
        .id = "",
        .name = "",
        .root = "",
        .preset = "",
        .artifact = "",
        .created_ns = 0,
        .updated_ns = 0,
    };
}

fn refuse(comptime T: type, err: anyerror) rpc.Outcome(T) {
    const code: u16 = switch (err) {
        error.Unavailable => wire.codes.unavailable,
        error.InvalidPath, error.SymLinkLoop, error.NotDir, error.NoHome => wire.codes.invalid_path,
        error.Conflict, error.WouldBlock, error.PathAlreadyExists => wire.codes.conflict,
        error.TooLarge,
        error.NoSpaceLeft,
        error.WriteFailed,
        error.NameTooLong,
        error.TooManyWatches,
        error.TooManyEntries,
        error.TooManyWorkspaces,
        error.OutOfMemory,
        => wire.codes.too_large,
        error.FileNotFound => wire.codes.not_found,
        error.InvalidWatch => wire.codes.invalid_watch,
        error.NotFile => wire.codes.not_file,
        error.BinaryFile => wire.codes.binary_file,
        error.InvalidPattern => wire.codes.invalid_pattern,
        error.DirNotEmpty => wire.codes.not_empty,
        error.BadPage, error.BadOffset, error.InvalidName, error.InvalidId => return .{ .err = .bad_args },
        else => wire.codes.io,
    };
    return .{ .err = @fromBackingInt(code) };
}

// --- tests ---

const proto = session_rpc;
const served = session_server;
const io = std.testing.io;

const Fixture = struct {
    session: ra8_session.api.Session = .{ .live = undefined }, // never run by filesystem routes
    context: served.Context = undefined,
    loop: rpc.Loopback = undefined,
    client: proto.Client = undefined,
    server: served.Host = undefined,
    tx: []u8 = undefined,
    client_rx: []u8 = undefined,
    server_rx: []u8 = undefined,

    fn init(self: *Fixture, gpa: std.mem.Allocator, root: ?*ra8_host.workspace.Workspace) !void {
        const size = proto.Client.Env.max_frame;
        self.tx = try gpa.alloc(u8, size);
        self.client_rx = try gpa.alloc(u8, 2 * size);
        self.server_rx = try gpa.alloc(u8, 2 * size);
        self.loop = rpc.Loopback.init(try gpa.alloc(u8, 2 * size), try gpa.alloc(u8, 2 * size));
        self.context = .{
            .session = &self.session,
            .scratch = try gpa.alloc(u8, proto.max_payload),
            .workspace = root,
        };
        try self.connect();
    }

    fn connect(self: *Fixture) !void {
        self.client = proto.Client.init(self.loop.a(), self.client_rx, proto.capabilities);
        self.server = served.Host.init(self.loop.b(), self.server_rx, &self.context);
        try self.client.greet(self.tx);
        try std.testing.expectEqual(rpc.Step.greeted, try self.server.poll(self.tx));
        const ready = (try self.client.poll(self.tx)).?.ready;
        try std.testing.expectEqual(self.context.workspace != null, ready & wire.capability != 0);
    }

    fn call(self: *Fixture, comptime T: type, method: wire.Method, args: T) !proto.Client.Env.Result {
        _ = try self.client.call(T, @backingInt(method), args, 0, self.tx);
        try std.testing.expectEqual(rpc.Step.answered, try self.server.poll(self.tx));
        return (try self.client.poll(self.tx)).?.response.result;
    }
};

fn answer(comptime T: type, result: proto.Client.Env.Result) !T {
    return switch (result) {
        .ok => |bytes| try proto.decode(T, bytes),
        .err => error.Refused,
    };
}

fn refused(result: proto.Client.Env.Result, expected: u16) !void {
    switch (result) {
        .ok => return error.UnexpectedSuccess,
        .err => |code| try std.testing.expectEqual(expected, @as(u16, @backingInt(code))),
    }
}

test "workspace RPC creates reads lists and saves with conflict protection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8_host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var fixture: Fixture = .{};
    try fixture.init(arena.allocator(), &root);
    defer fixture.server.deinit();
    var token: [wire.version_bytes]u8 = undefined;
    const missing = try wire.encodeVersion(.{}, &token);
    const original = try answer(
        wire.Version,
        try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = missing, .bytes = "original" }),
    );
    const read_out = try answer(
        wire.Contents,
        try fixture.call(wire.Read, .read, .{ .path = "source.zig", .offset = 0, .length = 128 }),
    );
    try std.testing.expectEqualStrings("original", read_out.bytes);
    try std.testing.expect(original.same(try wire.decodeVersion(read_out.version)));
    const expected = try wire.encodeVersion(original, &token);
    _ = try answer(
        wire.Version,
        try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = expected, .bytes = "edited" }),
    );
    try refused(
        try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = expected, .bytes = "stale" }),
        wire.codes.conflict,
    );
    const page = try answer(wire.Page, try fixture.call(wire.List, .list, .{ .path = "", .offset = 0, .limit = 1 }));
    try std.testing.expectEqual(@as(u16, 1), page.count);
    try std.testing.expect(std.mem.indexOf(u8, page.entries, "source.zig") != null);
    var bytes: [32]u8 = undefined;
    try std.testing.expectEqualStrings("edited", (try root.read("source.zig", 0, &bytes)).bytes);
    try refused(try fixture.call(wire.Path, .stat, .{ .path = "../outside" }), wire.codes.invalid_path);
    try refused(
        try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = "bad", .bytes = "bad" }),
        @backingInt(rpc.Code.bad_args),
    );
}

test "workspace capability is opt-in and reconnect clears the old client's watches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8_host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var fixture: Fixture = .{};
    try fixture.init(arena.allocator(), null);
    try refused(try fixture.call(wire.Path, .stat, .{ .path = "" }), wire.codes.unavailable);
    fixture.server.deinit();
    fixture.context.workspace = &root;
    try fixture.connect();
    const old = try answer(wire.Watch, try fixture.call(wire.Path, .watch, .{ .path = "future" }));
    fixture.server.deinit();
    for (fixture.context.workspace_watches.slots) |slot| {
        try std.testing.expectEqual(@as(u32, 0), slot.id);
    }
    try fixture.connect();
    defer fixture.server.deinit();
    const next = try answer(wire.Watch, try fixture.call(wire.Path, .watch, .{ .path = "future" }));
    try std.testing.expect(next.id > old.id);
    try refused(try fixture.call(wire.Watch, .unwatch, old), wire.codes.invalid_watch);
    _ = try answer(proto.Ack, try fixture.call(wire.Watch, .unwatch, next));
}

test "workspace RPC creates directory-scoped project without session, re-attaches on reconnect, and survives restart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const store_dir = try std.fs.path.join(gpa, &.{ base_buf[0..base_len], "registry" });
    const home_dir = try std.fs.path.join(gpa, &.{ base_buf[0..base_len], "home" });

    var created_id: []const u8 = "";
    var created_root: []const u8 = "";
    {
        var reg = try ra8_host.workspace.Registry.init(std.testing.allocator, io, store_dir, home_dir);
        defer reg.deinit();

        var fixture: Fixture = .{};
        try fixture.init(gpa, null);
        fixture.server.deinit();
        // Workspace operations work even when no emulator session is loaded.
        fixture.context.session = null;
        fixture.context.workspace_registry = &reg;
        try fixture.connect();

        // Initially detached: info reports attached=0 and file operations report unavailable.
        const initial = try answer(wire.Info, try fixture.call(struct {}, .info, .{}));
        try std.testing.expectEqual(@as(u8, 0), initial.attached);
        try refused(try fixture.call(wire.Path, .stat, .{ .path = "src" }), wire.codes.unavailable);

        const created = try answer(wire.Info, try fixture.call(wire.Create, .create, .{
            .name = "Board Lab",
            .root = "~/projects/board-lab",
            .preset = "ra8d2",
        }));
        try std.testing.expectEqual(@as(u8, 1), created.attached);
        try std.testing.expectEqualStrings("Board Lab", created.name);
        try std.testing.expectEqualStrings("ra8d2", created.preset);
        created_id = try gpa.dupe(u8, created.id);
        created_root = try gpa.dupe(u8, created.root);

        // Standard directories are scaffolded and files can be written immediately.
        const src_stat = try answer(wire.Version, try fixture.call(wire.Path, .stat, .{ .path = "src" }));
        try std.testing.expectEqual(ra8_host.workspace.entry.Kind.directory, src_stat.kind);
        var token: [wire.version_bytes]u8 = undefined;
        const missing = try wire.encodeVersion(.{}, &token);
        _ = try answer(wire.Version, try fixture.call(wire.Write, .write, .{
            .path = "src/main.zig",
            .expected = missing,
            .bytes = "const x = 1;\n",
        }));

        // Disconnect and reconnect: workspace remains attached and CAP_WORKSPACE is advertised.
        fixture.server.deinit();
        try fixture.connect();
        defer fixture.server.deinit();
        const reattached = try answer(wire.Info, try fixture.call(wire.Create, .create, .{
            .name = "Board Lab",
            .root = "~/projects/board-lab",
            .preset = "ra8d2",
        }));
        try std.testing.expectEqualStrings(created_id, reattached.id);
        try std.testing.expectEqualStrings(created_root, reattached.root);
        const listed = try answer(wire.RegistryPage, try fixture.call(struct {}, .list_workspaces, .{}));
        try std.testing.expectEqual(@as(u16, 1), listed.count);
        try std.testing.expectEqualStrings(created_id, listed.active_id);
        const content = try answer(wire.Contents, try fixture.call(wire.Read, .read, .{
            .path = "src/main.zig",
            .offset = 0,
            .length = 64,
        }));
        try std.testing.expectEqualStrings("const x = 1;\n", content.bytes);
    }

    // Backend restart: a fresh Registry reloads persisted metadata and re-attaches without clobbering files.
    var restarted = try ra8_host.workspace.Registry.init(std.testing.allocator, io, store_dir, home_dir);
    defer restarted.deinit();
    var fixture2: Fixture = .{};
    try fixture2.init(gpa, null);
    fixture2.server.deinit();
    fixture2.context.session = null;
    fixture2.context.workspace_registry = &restarted;
    try fixture2.connect();
    defer fixture2.server.deinit();

    const listed = try answer(wire.RegistryPage, try fixture2.call(struct {}, .list_workspaces, .{}));
    try std.testing.expectEqual(@as(u16, 1), listed.count);
    const expected_root = try std.json.Stringify.valueAlloc(gpa, created_root, .{});
    defer gpa.free(expected_root);
    try std.testing.expect(std.mem.indexOf(u8, listed.entries, expected_root) != null);

    const reopened = try answer(wire.Info, try fixture2.call(wire.Open, .open, .{ .id = created_id }));
    try std.testing.expectEqual(@as(u8, 1), reopened.attached);
    try std.testing.expectEqualStrings(created_root, reopened.root);
    const content = try answer(wire.Contents, try fixture2.call(wire.Read, .read, .{
        .path = "src/main.zig",
        .offset = 0,
        .length = 64,
    }));
    try std.testing.expectEqualStrings("const x = 1;\n", content.bytes);

    _ = try answer(proto.Ack, try fixture2.call(struct {}, .detach, .{}));
    const detached = try answer(wire.Info, try fixture2.call(struct {}, .info, .{}));
    try std.testing.expectEqual(@as(u8, 0), detached.attached);
    try refused(try fixture2.call(wire.Path, .stat, .{ .path = "src" }), wire.codes.unavailable);
}

test "workspace RPC file create, meta, read_text, move, delete, tree, and search round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8_host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var fixture: Fixture = .{};
    try fixture.init(arena.allocator(), &root);
    defer fixture.server.deinit();

    const created = try answer(wire.Version, try fixture.call(wire.CreateEntry, .create_entry, .{
        .path = "src/app/main.zig",
        .kind = .file,
        .mkdir_p = 1,
    }));
    var token: [wire.version_bytes]u8 = undefined;
    const expected = try wire.encodeVersion(created, &token);
    _ = try answer(wire.Version, try fixture.call(wire.Write, .write, .{
        .path = "src/app/main.zig",
        .expected = expected,
        .bytes = "pub fn boot() void {\n    const reg_01 = 42;\n}\n",
    }));

    const missing = try wire.encodeVersion(.{}, &token);
    _ = try answer(wire.Version, try fixture.call(wire.Write, .write, .{
        .path = "src/app/img.bin",
        .expected = missing,
        .bytes = "\x7fELF\x00reg_01",
    }));

    const text_meta = try answer(wire.Meta, try fixture.call(wire.Path, .meta, .{ .path = "src/app/main.zig" }));
    try std.testing.expectEqual(ra8_host.workspace.entry.Kind.file, text_meta.kind);
    try std.testing.expectEqual(@as(u8, 0), text_meta.binary);

    const bin_meta = try answer(wire.Meta, try fixture.call(wire.Path, .meta, .{ .path = "src/app/img.bin" }));
    try std.testing.expectEqual(@as(u8, 1), bin_meta.binary);

    const txt = try answer(wire.TextContents, try fixture.call(wire.ReadText, .read_text, .{
        .path = "src/app/main.zig",
        .offset = 0,
        .length = 128,
        .reject_binary = 1,
    }));
    try std.testing.expectEqual(@as(u8, 0), txt.binary);
    try std.testing.expect(std.mem.indexOf(u8, txt.bytes, "reg_01") != null);

    const bin_clean = try answer(wire.TextContents, try fixture.call(wire.ReadText, .read_text, .{
        .path = "src/app/img.bin",
        .offset = 0,
        .length = 128,
        .reject_binary = 0,
    }));
    try std.testing.expectEqual(@as(u8, 1), bin_clean.binary);
    try std.testing.expectEqual(@as(usize, 0), bin_clean.bytes.len);
    try refused(try fixture.call(wire.ReadText, .read_text, .{
        .path = "src/app/img.bin",
        .offset = 0,
        .length = 128,
        .reject_binary = 1,
    }), wire.codes.binary_file);

    const tree_page = try answer(wire.TreePage, try fixture.call(wire.Tree, .tree, .{
        .path = "",
        .max_depth = 8,
        .max_entries = 64,
    }));
    try std.testing.expectEqual(@as(u32, 4), tree_page.count);
    try std.testing.expect(std.mem.indexOf(u8, tree_page.entries, "src/app/main.zig") != null);

    const search_res = try answer(wire.SearchResult, try fixture.call(wire.Search, .search, .{
        .path = "",
        .query = "reg_\\d+",
        .flags = ra8_host.workspace.search_mod.flag_regex,
    }));
    try std.testing.expectEqual(@as(u32, 1), search_res.file_count);
    try std.testing.expectEqual(@as(u32, 1), search_res.match_count);
    try std.testing.expectEqual(@as(u32, 1), search_res.skipped_binary);
    try std.testing.expect(std.mem.indexOf(u8, search_res.results, "src/app/main.zig") != null);

    _ = try answer(wire.Version, try fixture.call(wire.MoveEntry, .move_entry, .{
        .from = "src/app/main.zig",
        .to = "src/app/boot.zig",
    }));
    try refused(
        try fixture.call(wire.DeleteEntry, .delete_entry, .{ .path = "src", .recursive = 0 }),
        wire.codes.not_empty,
    );
    try refused(
        try fixture.call(wire.DeleteEntry, .delete_entry, .{ .path = ".", .recursive = 1 }),
        wire.codes.invalid_path,
    );
    _ = try answer(proto.Ack, try fixture.call(wire.DeleteEntry, .delete_entry, .{ .path = "src", .recursive = 1 }));
    try std.testing.expectEqual(
        ra8_host.workspace.entry.Kind.missing,
        (try answer(wire.Version, try fixture.call(wire.Path, .stat, .{ .path = "src" }))).kind,
    );
}

test "workspace RPC file and search routes enforce error codes and unavailability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8_host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };

    var detached: Fixture = .{};
    try detached.init(arena.allocator(), null);
    defer detached.server.deinit();
    try refused(try detached.call(wire.Tree, .tree, .{}), wire.codes.unavailable);
    try refused(
        try detached.call(wire.CreateEntry, .create_entry, .{ .path = "a", .kind = .file }),
        wire.codes.unavailable,
    );
    try refused(
        try detached.call(wire.MoveEntry, .move_entry, .{ .from = "a", .to = "b" }),
        wire.codes.unavailable,
    );
    try refused(try detached.call(wire.DeleteEntry, .delete_entry, .{ .path = "a" }), wire.codes.unavailable);
    try refused(try detached.call(wire.Path, .meta, .{ .path = "a" }), wire.codes.unavailable);
    try refused(
        try detached.call(wire.ReadText, .read_text, .{ .path = "a", .offset = 0, .length = 16 }),
        wire.codes.unavailable,
    );
    try refused(try detached.call(wire.Search, .search, .{ .query = "x" }), wire.codes.unavailable);

    var attached: Fixture = .{};
    try attached.init(arena.allocator(), &root);
    defer attached.server.deinit();
    try refused(
        try attached.call(
            wire.Search,
            .search,
            .{ .query = "[bad", .flags = ra8_host.workspace.search_mod.flag_regex },
        ),
        wire.codes.invalid_pattern,
    );
    try refused(
        try attached.call(wire.Search, .search, .{ .path = "../escape", .query = "x" }),
        wire.codes.invalid_path,
    );
    try refused(
        try attached.call(wire.Tree, .tree, .{ .path = "../escape" }),
        wire.codes.invalid_path,
    );
}
