//! Workspace-wide confined text and regex search with deterministic ordering and caps.
const std = @import("std");

const entry = @import("entry.zig");
const paths = @import("path.zig");
const regex = @import("regex.zig");
const tree = @import("tree.zig");

pub const max_query_bytes: usize = regex.max_pattern_bytes;
pub const max_results_default: u16 = 200;
pub const max_results_limit: u16 = 500;
pub const max_files_default: u16 = 100;
pub const max_files_limit: u16 = 250;
pub const max_json_bytes: usize = 262_144;
pub const max_preview_bytes: usize = 256;
pub const max_search_file_bytes: usize = 524_288;
pub const max_search_depth: u16 = 64;

pub const flag_regex: u8 = 1 << 0;
pub const flag_case_insensitive: u8 = 1 << 1;
pub const flag_include_ignored: u8 = 1 << 2;

pub const Options = struct {
    path: []const u8 = "",
    query: []const u8,
    flags: u8 = 0,
    max_results: u16 = 0,
    max_files: u16 = 0,
};

pub const Result = struct {
    file_count: u32,
    match_count: u32,
    searched_files: u32,
    skipped_binary: u32,
    truncated: bool,
    json: []const u8,
};

const LineMatch = struct {
    line: u32,
    column: u32,
    length: u32,
    preview: []const u8,
};

const FileGroup = struct {
    path: []const u8,
    matches: []const LineMatch,
};

const ChildItem = struct {
    name: []u8,
    version: entry.Version,
};

const Matcher = union(enum) {
    literal: struct { needle: []const u8, case_insensitive: bool },
    pattern: regex.Program,

    fn init(query: []const u8, flags: u8) !Matcher {
        if (query.len == 0) return error.InvalidPattern;
        if (query.len > max_query_bytes) return error.TooLarge;
        const ci = (flags & flag_case_insensitive) != 0;
        if ((flags & flag_regex) != 0) {
            return .{ .pattern = try regex.Program.compile(query, ci) };
        }
        return .{ .literal = .{ .needle = query, .case_insensitive = ci } };
    }

    fn findFrom(self: *const Matcher, line: []const u8, from: usize) ?regex.Match {
        return switch (self.*) {
            .literal => |lit| findLiteralFrom(line, lit.needle, from, lit.case_insensitive),
            .pattern => |*prog| prog.findFrom(line, from),
        };
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    root: std.Io.Dir,
    io: std.Io,
    opts: Options,
    json_out: []u8,
) !Result {
    if (json_out.len < 2) return error.NoSpaceLeft;
    if (opts.max_results > max_results_limit or opts.max_files > max_files_limit) return error.BadPage;
    const matcher = try Matcher.init(opts.query, opts.flags);

    var norm_buf: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(opts.path, &norm_buf);
    const start_parent = try paths.parent(root, io, normalized);
    defer start_parent.close(io);

    const start_ver = try entry.at(start_parent.dir, io, start_parent.name);
    if (start_ver.kind == .missing) return error.FileNotFound;
    if (start_ver.kind != .directory and start_ver.kind != .file) return error.NotDir;

    var state: SearchState = .{
        .allocator = allocator,
        .io = io,
        .matcher = &matcher,
        .skip_ignored = (opts.flags & flag_include_ignored) == 0,
        .max_results = if (opts.max_results == 0) max_results_default else opts.max_results,
        .max_files = if (opts.max_files == 0) max_files_default else opts.max_files,
        .json_out = json_out,
    };
    state.json_out[0] = '[';
    state.json_len = 1;

    if (start_ver.kind == .file) {
        try state.searchFile(start_parent.dir, start_parent.name, normalized, start_ver.size);
    } else {
        try state.openAndWalk(start_parent.dir, start_parent.name, normalized, 0);
    }

    state.json_out[state.json_len] = ']';
    state.json_len += 1;
    return .{
        .file_count = state.file_count,
        .match_count = state.match_count,
        .searched_files = state.searched_files,
        .skipped_binary = state.skipped_binary,
        .truncated = state.truncated,
        .json = state.json_out[0..state.json_len],
    };
}

const SearchState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    matcher: *const Matcher,
    skip_ignored: bool,
    max_results: u16,
    max_files: u16,
    json_out: []u8,
    json_len: usize = 0,
    file_count: u32 = 0,
    match_count: u32 = 0,
    searched_files: u32 = 0,
    skipped_binary: u32 = 0,
    truncated: bool = false,

    fn openAndWalk(
        self: *SearchState,
        parent_dir: std.Io.Dir,
        name: []const u8,
        prefix: []const u8,
        depth: u16,
    ) anyerror!void {
        if (depth >= max_search_depth or self.truncated) return;
        var dir = parent_dir.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            return switch (err) {
                error.NotDir, error.SymLinkLoop, error.AccessDenied, error.FileNotFound => {},
                else => err,
            };
        };
        defer dir.close(self.io);
        const st = dir.stat(self.io) catch return;
        if (st.kind != .directory) return;
        try self.walkDir(dir, prefix, depth);
    }

    fn walkDir(self: *SearchState, dir: std.Io.Dir, prefix: []const u8, depth: u16) !void {
        var children = try collectChildren(self.allocator, dir, self.io);
        defer freeChildren(self.allocator, &children);
        std.mem.sort(ChildItem, children.items, {}, compareChild);

        for (children.items) |child| {
            if (self.truncated) return;
            if (self.skip_ignored and child.version.kind == .directory and tree.isDefaultIgnoredDir(child.name)) {
                continue;
            }
            const rel_path = try joinRelativeAlloc(self.allocator, prefix, child.name);
            defer self.allocator.free(rel_path);
            if (child.version.kind == .directory) {
                try self.openAndWalk(dir, child.name, rel_path, depth + 1);
            } else if (child.version.kind == .file) {
                try self.searchFile(dir, child.name, rel_path, child.version.size);
            }
        }
    }

    fn searchFile(self: *SearchState, dir: std.Io.Dir, name: []const u8, rel_path: []const u8, size: u64) !void {
        if (self.truncated or size == 0) return;
        const file = dir.openFile(self.io, name, .{ .allow_directory = false, .follow_symlinks = false }) catch return;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return;
        if (st.kind != .file or st.size == 0) return;
        if (entry.sniffBinary(file, self.io, st.size) catch return) {
            self.skipped_binary += 1;
            return;
        }
        if (st.size > max_search_file_bytes) return;

        const data = try self.allocator.alloc(u8, @intCast(st.size));
        defer self.allocator.free(data);
        const got = file.readPositionalAll(self.io, data, 0) catch return;
        const content = data[0..got];
        if (entry.isBinaryBytes(content)) {
            self.skipped_binary += 1;
            return;
        }
        self.searched_files += 1;
        try self.scanContent(rel_path, content);
    }

    fn scanContent(self: *SearchState, rel_path: []const u8, content: []const u8) !void {
        const remaining_matches = self.max_results - @as(u16, @intCast(self.match_count));
        if (remaining_matches == 0 or self.file_count >= self.max_files) {
            if (self.hasAnyMatch(content)) self.truncated = true;
            return;
        }
        var matches: std.ArrayList(LineMatch) = .empty;
        defer matches.deinit(self.allocator);
        var hit_cap = false;
        var line_no: u32 = 1;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| : (line_no += 1) {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            hit_cap = try self.scanLine(line, line_no, remaining_matches, &matches);
            if (hit_cap) break;
        }
        if (matches.items.len == 0) return;
        self.appendFileGroup(rel_path, matches.items, hit_cap);
    }

    fn hasAnyMatch(self: *const SearchState, content: []const u8) bool {
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (self.matcher.findFrom(line, 0) != null) return true;
        }
        return false;
    }

    fn scanLine(
        self: *const SearchState,
        line: []const u8,
        line_no: u32,
        limit: usize,
        matches: *std.ArrayList(LineMatch),
    ) !bool {
        var pos: usize = 0;
        while (pos <= line.len) {
            const found = self.matcher.findFrom(line, pos) orelse break;
            if (matches.items.len >= limit) return true;
            try matches.append(self.allocator, .{
                .line = line_no,
                .column = @intCast(found.start + 1),
                .length = @intCast(found.end - found.start),
                .preview = previewWindow(line, found),
            });
            pos = if (found.end > found.start) found.end else found.end + 1;
        }
        return false;
    }

    fn appendFileGroup(self: *SearchState, rel_path: []const u8, matches: []const LineMatch, hit_cap: bool) void {
        var take = matches.len;
        while (take > 0) {
            if (self.tryWriteGroup(.{ .path = rel_path, .matches = matches[0..take] })) {
                self.file_count += 1;
                self.match_count += @intCast(take);
                if (hit_cap or take < matches.len) self.truncated = true;
                return;
            }
            take /= 2;
        }
        self.truncated = true;
    }

    fn tryWriteGroup(self: *SearchState, group: FileGroup) bool {
        const comma: usize = @intFromBool(self.file_count > 0);
        if (self.json_len + comma + 1 >= self.json_out.len) return false;
        const avail = self.json_out[self.json_len + comma .. self.json_out.len - 1];
        var writer: std.Io.Writer = .fixed(avail);
        std.json.Stringify.value(group, .{}, &writer) catch return false;
        if (comma == 1) self.json_out[self.json_len] = ',';
        self.json_len += comma + writer.buffered().len;
        return true;
    }
};

fn findLiteralFrom(line: []const u8, needle: []const u8, from: usize, case_insensitive: bool) ?regex.Match {
    if (from > line.len or needle.len > line.len - from) return null;
    if (!case_insensitive) {
        const idx = std.mem.indexOfPos(u8, line, from, needle) orelse return null;
        return .{ .start = idx, .end = idx + needle.len };
    }
    var i: usize = from;
    const last = line.len - needle.len;
    while (i <= last) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(line[i..][0..needle.len], needle)) {
            return .{ .start = i, .end = i + needle.len };
        }
    }
    return null;
}

fn previewWindow(line: []const u8, found: regex.Match) []const u8 {
    if (line.len <= max_preview_bytes) return line;
    const half = max_preview_bytes / 2;
    var start: usize = if (found.start > half) found.start - half else 0;
    var end: usize = @min(line.len, start + max_preview_bytes);
    if (end - start < max_preview_bytes and end == line.len) {
        start = line.len - max_preview_bytes;
    }
    while (start < found.start and (line[start] & 0xC0) == 0x80) {
        start += 1;
    }
    while (end > found.end and end < line.len and (line[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return line[start..end];
}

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
