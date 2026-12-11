//! Confined recursive directory tree walker with deterministic ordering and caps.
const std = @import("std");

const entry = @import("entry.zig");
const paths = @import("path.zig");

pub const max_depth_default: u16 = 16;
pub const max_depth_limit: u16 = 64;
pub const max_entries_default: u16 = 1024;
pub const max_entries_limit: u16 = 2048;
pub const max_json_bytes: usize = 262_144;
pub const flag_skip_ignored: u8 = 1 << 0;

pub const Options = struct {
    path: []const u8 = "",
    max_depth: u16 = 0,
    max_entries: u16 = 0,
    flags: u8 = 0,
};

pub const Result = struct {
    count: u32,
    truncated: bool,
    json: []const u8,
};

const JsonNode = struct {
    path: []const u8,
    name: []const u8,
    kind: entry.Kind,
    size: u64,
    modified_ns: i64,
};

const ChildItem = struct {
    name: []u8,
    version: entry.Version,
};

pub fn isDefaultIgnoredDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".zig-cache");
}

pub fn walk(
    allocator: std.mem.Allocator,
    root: std.Io.Dir,
    io: std.Io,
    opts: Options,
    json_out: []u8,
) !Result {
    if (json_out.len < 2) return error.NoSpaceLeft;
    if (opts.max_depth > max_depth_limit or opts.max_entries > max_entries_limit) return error.BadPage;
    const max_depth: u16 = if (opts.max_depth == 0) max_depth_default else opts.max_depth;
    const max_entries: u16 = if (opts.max_entries == 0) max_entries_default else opts.max_entries;

    var norm_buf: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(opts.path, &norm_buf);
    const start_parent = try paths.parent(root, io, normalized);
    defer start_parent.close(io);

    const start_ver = try entry.at(start_parent.dir, io, start_parent.name);
    if (start_ver.kind == .missing) return error.FileNotFound;
    if (start_ver.kind != .directory) return error.NotDir;

    var start_dir = try start_parent.dir.openDir(
        io,
        start_parent.name,
        .{ .iterate = true, .follow_symlinks = false },
    );
    defer start_dir.close(io);
    if ((try start_dir.stat(io)).kind != .directory) return error.NotDir;

    var state: WalkState = .{
        .allocator = allocator,
        .io = io,
        .max_depth = max_depth,
        .max_entries = max_entries,
        .skip_ignored = (opts.flags & flag_skip_ignored) != 0,
        .json_out = json_out,
    };
    state.json_out[0] = '[';
    state.json_len = 1;
    try state.descend(start_dir, normalized, 0);
    state.json_out[state.json_len] = ']';
    state.json_len += 1;

    return .{
        .count = state.count,
        .truncated = state.truncated,
        .json = state.json_out[0..state.json_len],
    };
}

const WalkState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    max_depth: u16,
    max_entries: u16,
    skip_ignored: bool,
    json_out: []u8,
    json_len: usize = 0,
    count: u32 = 0,
    truncated: bool = false,

    fn descend(self: *WalkState, dir: std.Io.Dir, prefix: []const u8, depth: u16) anyerror!void {
        var children = try collectChildren(self.allocator, dir, self.io);
        defer freeChildren(self.allocator, &children);
        std.mem.sort(ChildItem, children.items, {}, compareChild);

        for (children.items) |child| {
            if (self.truncated) return;
            if (self.skip_ignored and child.version.kind == .directory and isDefaultIgnoredDir(child.name)) {
                continue;
            }
            const rel_path = try joinRelativeAlloc(self.allocator, prefix, child.name);
            defer self.allocator.free(rel_path);
            if (!self.appendNode(.{
                .path = rel_path,
                .name = child.name,
                .kind = child.version.kind,
                .size = child.version.size,
                .modified_ns = child.version.modified_ns,
            })) {
                self.truncated = true;
                return;
            }
            if (child.version.kind == .directory and depth + 1 < self.max_depth) {
                try self.descendChild(dir, child.name, rel_path, depth + 1);
            }
        }
    }

    fn descendChild(
        self: *WalkState,
        parent_dir: std.Io.Dir,
        name: []const u8,
        rel_path: []const u8,
        depth: u16,
    ) !void {
        var sub = parent_dir.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            return switch (err) {
                error.NotDir, error.SymLinkLoop, error.AccessDenied, error.FileNotFound => {},
                else => err,
            };
        };
        defer sub.close(self.io);
        const st = sub.stat(self.io) catch return;
        if (st.kind != .directory) return;
        try self.descend(sub, rel_path, depth);
    }

    fn appendNode(self: *WalkState, node: JsonNode) bool {
        if (self.count >= self.max_entries) return false;
        const comma: usize = @intFromBool(self.count > 0);
        // Reserve 1 byte for the closing `]`.
        if (self.json_len + comma + 1 >= self.json_out.len) return false;
        const avail = self.json_out[self.json_len + comma .. self.json_out.len - 1];
        var writer: std.Io.Writer = .fixed(avail);
        std.json.Stringify.value(node, .{}, &writer) catch return false;
        if (comma == 1) self.json_out[self.json_len] = ',';
        self.json_len += comma + writer.buffered().len;
        self.count += 1;
        return true;
    }
};

fn collectChildren(allocator: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !std.ArrayList(ChildItem) {
    var list: std.ArrayList(ChildItem) = .empty;
    errdefer freeChildren(allocator, &list);
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        const ver = entry.at(dir, io, item.name) catch continue;
        if (ver.kind == .missing) continue;
        const owned_name = try allocator.dupe(u8, item.name);
        errdefer allocator.free(owned_name);
        try list.append(allocator, .{ .name = owned_name, .version = ver });
    }
    return list;
}

fn freeChildren(allocator: std.mem.Allocator, list: *std.ArrayList(ChildItem)) void {
    for (list.items) |item| {
        allocator.free(item.name);
    }
    list.deinit(allocator);
}

fn compareChild(_: void, a: ChildItem, b: ChildItem) bool {
    const a_dir = a.version.kind == .directory;
    const b_dir = b.version.kind == .directory;
    if (a_dir != b_dir) return a_dir;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn joinRelativeAlloc(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) {
        if (name.len > paths.capacity) return error.NameTooLong;
        return allocator.dupe(u8, name);
    }
    const needed = prefix.len + 1 + name.len;
    if (needed > paths.capacity) return error.NameTooLong;
    const out = try allocator.alloc(u8, needed);
    @memcpy(out[0..prefix.len], prefix);
    out[prefix.len] = '/';
    @memcpy(out[prefix.len + 1 ..], name);
    return out;
}
