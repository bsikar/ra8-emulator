//! Workspace requests cross the real codec, client and server route table.
const std = @import("std");
const ra8 = @import("ra8");
const rpc = ra8.rpc.session.server.rpc_lib;
const proto = ra8.rpc.session.rpc;
const wire = ra8.rpc.workspace_wire;
const served = ra8.rpc.session.server;
const io = std.testing.io;

const Fixture = struct {
    session: ra8.session.api.Session = .{ .live = undefined }, // never run by filesystem routes
    context: served.Context = undefined,
    loop: rpc.Loopback = undefined,
    client: proto.Client = undefined,
    server: served.Host = undefined,
    tx: []u8 = undefined,
    client_rx: []u8 = undefined,
    server_rx: []u8 = undefined,

    fn init(self: *Fixture, gpa: std.mem.Allocator, root: ?*ra8.host.workspace.Workspace) !void {
        const size = proto.Client.Env.max_frame;
        self.tx = try gpa.alloc(u8, size);
        self.client_rx = try gpa.alloc(u8, 2 * size);
        self.server_rx = try gpa.alloc(u8, 2 * size);
        self.loop = rpc.Loopback.init(try gpa.alloc(u8, 2 * size), try gpa.alloc(u8, 2 * size));
        self.context = .{ .session = &self.session, .scratch = try gpa.alloc(u8, proto.max_payload), .workspace = root };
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
    var root: ra8.host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var fixture: Fixture = .{};
    try fixture.init(arena.allocator(), &root);
    defer fixture.server.deinit();
    var token: [wire.version_bytes]u8 = undefined;
    const missing = try wire.encodeVersion(.{}, &token);
    const original = try answer(wire.Version, try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = missing, .bytes = "original" }));
    const read = try answer(wire.Contents, try fixture.call(wire.Read, .read, .{ .path = "source.zig", .offset = 0, .length = 128 }));
    try std.testing.expectEqualStrings("original", read.bytes);
    try std.testing.expect(original.same(try wire.decodeVersion(read.version)));
    const expected = try wire.encodeVersion(original, &token);
    _ = try answer(wire.Version, try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = expected, .bytes = "edited" }));
    try refused(try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = expected, .bytes = "stale" }), wire.codes.conflict);
    const page = try answer(wire.Page, try fixture.call(wire.List, .list, .{ .path = "", .offset = 0, .limit = 1 }));
    try std.testing.expectEqual(@as(u16, 1), page.count);
    try std.testing.expect(std.mem.indexOf(u8, page.entries, "source.zig") != null);
    var bytes: [32]u8 = undefined;
    try std.testing.expectEqualStrings("edited", (try root.read("source.zig", 0, &bytes)).bytes);
    try refused(try fixture.call(wire.Path, .stat, .{ .path = "../outside" }), wire.codes.invalid_path);
    try refused(try fixture.call(wire.Write, .write, .{ .path = "source.zig", .expected = "bad", .bytes = "bad" }), @backingInt(rpc.Code.bad_args));
}

test "workspace capability is opt-in and reconnect clears the old client's watches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8.host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var fixture: Fixture = .{};
    try fixture.init(arena.allocator(), null);
    try refused(try fixture.call(wire.Path, .stat, .{ .path = "" }), wire.codes.unavailable);
    fixture.server.deinit();
    fixture.context.workspace = &root;
    try fixture.connect();
    const old = try answer(wire.Watch, try fixture.call(wire.Path, .watch, .{ .path = "future" }));
    fixture.server.deinit();
    for (fixture.context.workspace_watches.slots) |slot| try std.testing.expectEqual(@as(u32, 0), slot.id);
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
        var reg = try ra8.host.workspace.Registry.init(std.testing.allocator, io, store_dir, home_dir);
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
        try std.testing.expectEqual(ra8.host.workspace.entry.Kind.directory, src_stat.kind);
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
    var restarted = try ra8.host.workspace.Registry.init(std.testing.allocator, io, store_dir, home_dir);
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
