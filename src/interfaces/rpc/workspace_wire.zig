//! Workspace RPC contract. All paths are relative to the configured root.
const std = @import("std");

const rpc_wire = @import("ra8_rpc_wire");

const host = @import("ra8_host").workspace;
const session_rpc = @import("session/rpc.zig");

pub const capability: u32 = 1 << 16;
pub const changed_topic: u16 = 0x0180;
pub const Version = host.Version;
pub const version_bytes = 25;
pub fn encodeVersion(version: Version, into: []u8) ![]const u8 {
    return rpc_wire.codec.encode(Version, version, into);
}
pub fn decodeVersion(bytes: []const u8) !Version {
    return rpc_wire.codec.decode(Version, bytes);
}
pub const Method = enum(u16) {
    list = 0x0140,
    stat = 0x0141,
    read = 0x0142,
    write = 0x0143,
    watch = 0x0144,
    unwatch = 0x0145,
    create = 0x0146,
    open = 0x0147,
    info = 0x0148,
    list_workspaces = 0x0149,
    detach = 0x014a,
    remove = 0x014b,
    tree = 0x014c,
    create_entry = 0x014d,
    move_entry = 0x014e,
    delete_entry = 0x014f,
    meta = 0x0150,
    read_text = 0x0151,
    search = 0x0152,
};
pub const Create = struct {
    id: []const u8 = "",
    name: []const u8,
    root: []const u8 = "",
    preset: []const u8 = "",
    artifact: []const u8 = "",
    pub const max_len = .{
        .id = host.store.max_id_bytes,
        .name = host.store.max_name_bytes,
        .root = host.path.capacity,
        .preset = host.store.max_preset_bytes,
        .artifact = host.path.capacity,
    };
};
pub const Open = struct {
    id: []const u8 = "",
    root: []const u8 = "",
    pub const max_len = .{
        .id = host.store.max_id_bytes,
        .root = host.path.capacity,
    };
};
pub const Id = struct {
    id: []const u8,
    pub const max_len = .{ .id = host.store.max_id_bytes };
};
pub const Info = struct {
    attached: u8,
    id: []const u8,
    name: []const u8,
    root: []const u8,
    preset: []const u8,
    artifact: []const u8,
    created_ns: i64,
    updated_ns: i64,
    pub const max_len = .{
        .id = host.store.max_id_bytes,
        .name = host.store.max_name_bytes,
        .root = host.path.capacity,
        .preset = host.store.max_preset_bytes,
        .artifact = host.path.capacity,
    };
};
/// Entries are JSON workspace metadata records persisted in the registry.
pub const RegistryPage = struct {
    count: u16,
    active_id: []const u8,
    entries: []const u8,
    pub const max_len = .{ .active_id = host.store.max_id_bytes, .entries = 65_536 };
};
pub const Path = struct {
    path: []const u8,
    pub const max_len = .{ .path = host.path.capacity };
};
pub const List = struct {
    path: []const u8,
    offset: u32,
    limit: u16,
    pub const max_len = .{ .path = host.path.capacity };
};
/// Entries are JSON name/kind objects; directory order is unspecified.
pub const Page = struct {
    offset: u32,
    count: u16,
    more: u8,
    entries: []const u8,
    pub const max_len = .{ .entries = 65_536 };
};
pub const Read = struct {
    path: []const u8,
    offset: u64,
    length: u32,
    pub const max_len = .{ .path = host.path.capacity };
};
pub const Contents = struct {
    version: []const u8,
    eof: u8,
    bytes: []const u8,
    pub const max_len = .{ .version = version_bytes, .bytes = host.max_file_bytes };
};
/// A missing version creates exclusively; no unconditional overwrite.
pub const Write = struct {
    path: []const u8,
    expected: []const u8,
    bytes: []const u8,
    pub const max_len = .{ .path = host.path.capacity, .expected = version_bytes, .bytes = host.max_file_bytes };
};
pub const Watch = struct { id: u32 };
pub const Change = struct {
    id: u32,
    state: State,
    path: []const u8,
    version: []const u8,
    pub const max_len = .{ .path = host.path.capacity, .version = version_bytes };
};
pub const State = enum(u8) { changed, removed, unavailable };
pub const CreateKind = host.CreateKind;
pub const Meta = host.Meta;
pub const Tree = struct {
    path: []const u8 = "",
    max_depth: u16 = 0,
    max_entries: u16 = 0,
    flags: u8 = 0,
    pub const max_len = .{ .path = host.path.capacity };
};
/// Entries are JSON objects with path, name, kind, size, and modified_ns.
pub const TreePage = struct {
    count: u32,
    truncated: u8,
    entries: []const u8,
    pub const max_len = .{ .entries = host.tree_mod.max_json_bytes };
};
pub const CreateEntry = struct {
    path: []const u8,
    kind: CreateKind,
    mkdir_p: u8 = 0,
    pub const max_len = .{ .path = host.path.capacity };
};
pub const MoveEntry = struct {
    from: []const u8,
    to: []const u8,
    overwrite: u8 = 0,
    pub const max_len = .{ .from = host.path.capacity, .to = host.path.capacity };
};
pub const DeleteEntry = struct {
    path: []const u8,
    recursive: u8 = 0,
    pub const max_len = .{ .path = host.path.capacity };
};
pub const ReadText = struct {
    path: []const u8,
    offset: u64,
    length: u32,
    reject_binary: u8 = 0,
    pub const max_len = .{ .path = host.path.capacity };
};
pub const TextContents = struct {
    version: []const u8,
    eof: u8,
    binary: u8,
    bytes: []const u8,
    pub const max_len = .{ .version = version_bytes, .bytes = host.max_file_bytes };
};
pub const Search = struct {
    path: []const u8 = "",
    query: []const u8,
    flags: u8 = 0,
    max_results: u16 = 0,
    max_files: u16 = 0,
    pub const max_len = .{ .path = host.path.capacity, .query = host.search_mod.max_query_bytes };
};
/// Results are JSON file groups with line, column, length, and preview matches.
pub const SearchResult = struct {
    file_count: u32,
    match_count: u32,
    searched_files: u32,
    skipped_binary: u32,
    truncated: u8,
    results: []const u8,
    pub const max_len = .{ .results = host.search_mod.max_json_bytes };
};
pub const codes = struct {
    pub const unavailable: u16 = 0x0150;
    pub const invalid_path: u16 = 0x0151;
    pub const conflict: u16 = 0x0152;
    pub const too_large: u16 = 0x0153;
    pub const not_found: u16 = 0x0154;
    pub const invalid_watch: u16 = 0x0155;
    pub const io: u16 = 0x0156;
    pub const not_file: u16 = 0x0157;
    pub const binary_file: u16 = 0x0158;
    pub const invalid_pattern: u16 = 0x0159;
    pub const not_empty: u16 = 0x015a;
};

test "workspace version tokens preserve identity and reject malformed encodings" {
    var bytes: [version_bytes]u8 = undefined;
    const expected: Version = .{ .kind = .file, .size = 23, .modified_ns = -45, .identity = 67 };
    const token = try encodeVersion(expected, &bytes);
    try std.testing.expectEqual(@as(usize, 25), token.len);
    try std.testing.expect(expected.same(try decodeVersion(token)));
    try std.testing.expectError(error.Truncated, decodeVersion(token[0..24]));
    var encoded: [512]u8 = undefined;
    const request = try session_rpc.encode(
        Write,
        .{ .path = "src/main.zig", .expected = token, .bytes = "edited" },
        &encoded,
    );
    const decoded = try session_rpc.decode(Write, request);
    try std.testing.expectEqualStrings("src/main.zig", decoded.path);
    try std.testing.expectEqualStrings("edited", decoded.bytes);
    try std.testing.expect(expected.same(try decodeVersion(decoded.expected)));
}

test "workspace lifecycle wire requests and replies round-trip cleanly" {
    var encoded: [1024]u8 = undefined;
    const create_req = try session_rpc.encode(Create, .{
        .id = "ws:demo",
        .name = "Demo Project",
        .root = "~/work/demo",
        .preset = "ra8d2",
        .artifact = "build/demo.elf",
    }, &encoded);
    const decoded_create = try session_rpc.decode(Create, create_req);
    try std.testing.expectEqualStrings("ws:demo", decoded_create.id);
    try std.testing.expectEqualStrings("Demo Project", decoded_create.name);
    try std.testing.expectEqualStrings("~/work/demo", decoded_create.root);
    try std.testing.expectEqualStrings("ra8d2", decoded_create.preset);
    try std.testing.expectEqualStrings("build/demo.elf", decoded_create.artifact);

    const info_reply = try session_rpc.encode(Info, .{
        .attached = 1,
        .id = "ws:demo",
        .name = "Demo Project",
        .root = "/tmp/demo",
        .preset = "ra8d2",
        .artifact = "",
        .created_ns = 100,
        .updated_ns = 200,
    }, &encoded);
    const decoded_info = try session_rpc.decode(Info, info_reply);
    try std.testing.expectEqual(@as(u8, 1), decoded_info.attached);
    try std.testing.expectEqualStrings("/tmp/demo", decoded_info.root);
    try std.testing.expectEqual(@as(i64, 100), decoded_info.created_ns);
    try std.testing.expectEqual(@as(i64, 200), decoded_info.updated_ns);
}
