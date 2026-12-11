//! End-to-end RPC tests for workspace file mutations, tree, meta, text read, and search.
const std = @import("std");

const ra8 = @import("ra8");

const io = std.testing.io;
const proto = ra8.rpc.session.rpc;
const rpc = ra8.rpc.session.server.rpc_lib;
const served = ra8.rpc.session.server;
const wire = ra8.rpc.workspace_wire;

const Fixture = struct {
    session: ra8.session.api.Session = .{ .live = undefined },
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
        self.context = .{
            .session = &self.session,
            .scratch = try gpa.alloc(u8, proto.max_payload),
            .workspace = root,
        };
        self.client = proto.Client.init(self.loop.a(), self.client_rx, proto.capabilities);
        self.server = served.Host.init(self.loop.b(), self.server_rx, &self.context);
        try self.client.greet(self.tx);
        try std.testing.expectEqual(rpc.Step.greeted, try self.server.poll(self.tx));
        _ = (try self.client.poll(self.tx)).?.ready;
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

test "workspace RPC file create, meta, read_text, move, delete, tree, and search round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8.host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };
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
    try std.testing.expectEqual(ra8.host.workspace.entry.Kind.file, text_meta.kind);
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
        .flags = ra8.host.workspace.search_mod.flag_regex,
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
        ra8.host.workspace.entry.Kind.missing,
        (try answer(wire.Version, try fixture.call(wire.Path, .stat, .{ .path = "src" }))).kind,
    );
}

test "workspace RPC file and search routes enforce error codes and unavailability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ra8.host.workspace.Workspace = .{ .dir = tmp.dir, .io = io };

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
        try attached.call(wire.Search, .search, .{ .query = "[bad", .flags = ra8.host.workspace.search_mod.flag_regex }),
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
