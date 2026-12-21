//! One explicitly opened host workspace. Descendants never follow symlinks.
const builtin = @import("builtin");
const std = @import("std");

pub const entry = @import("entry.zig");
pub const observation = @import("observe.zig");
pub const ops = @import("ops.zig");
pub const path = @import("path.zig");
pub const regex = @import("regex.zig");
pub const registry = @import("registry.zig");
const saving = @import("save.zig");
pub const scaffold = @import("scaffold.zig");
pub const search_mod = @import("search.zig");
pub const store = @import("store.zig");
pub const tree_mod = @import("tree.zig");

pub const CreateKind = ops.CreateKind;
pub const CreateOptions = registry.CreateOptions;
pub const Entry = entry.Entry;
pub const Meta = entry.Meta;
pub const OpenOptions = registry.OpenOptions;
pub const Record = registry.Record;
pub const Registry = registry.Registry;
pub const SearchOptions = search_mod.Options;
pub const SearchResult = search_mod.Result;
pub const TextRead = ops.TextRead;
pub const TreeOptions = tree_mod.Options;
pub const TreeResult = tree_mod.Result;
pub const Version = entry.Version;
pub const max_file_bytes = 262_144;
pub const max_page_entries = 64;
pub const max_offset = 65_536;

pub const Workspace = struct {
    dir: std.Io.Dir,
    io: std.Io,

    pub fn open(io: std.Io, root: []const u8) !Workspace {
        return .{ .dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }), .io = io };
    }

    pub fn close(self: *Workspace) void {
        self.dir.close(self.io);
    }

    pub fn stat(self: *Workspace, name: []const u8) !Version {
        var buffer: [path.capacity]u8 = undefined;
        const normalized = try path.normalize(name, &buffer);
        const parent = try path.parent(self.dir, self.io, normalized);
        defer parent.close(self.io);
        return entry.at(parent.dir, self.io, parent.name);
    }

    pub fn observe(self: *Workspace, name: []const u8) !observation.Snapshot {
        var buffer: [path.capacity]u8 = undefined;
        return observation.inspect(self.dir, self.io, try path.normalize(name, &buffer));
    }

    pub const Read = struct { bytes: []const u8, version: Version, eof: bool };
    pub fn read(self: *Workspace, name: []const u8, offset: u64, into: []u8) !Read {
        if (into.len > max_file_bytes) return error.TooLarge;
        var buffer: [path.capacity]u8 = undefined;
        const normalized = try path.normalize(name, &buffer);
        const parent = try path.parent(self.dir, self.io, normalized);
        defer parent.close(self.io);
        const kind = (try entry.at(parent.dir, self.io, parent.name)).kind;
        if (kind == .missing) return error.FileNotFound;
        if (kind != .file) return error.NotFile;
        const file = try parent.dir.openFile(
            self.io,
            parent.name,
            .{ .allow_directory = false, .follow_symlinks = false },
        );
        defer file.close(self.io);
        const before = try entry.version(try file.stat(self.io));
        if (before.kind != .file) return error.NotFile;
        if (offset > before.size) return error.BadOffset;
        const count: usize = @intCast(@min(before.size - offset, into.len));
        if (try file.readPositionalAll(self.io, into[0..count], offset) != count) return error.Conflict;
        if (!before.same(try entry.version(try file.stat(self.io)))) return error.Conflict;
        return .{ .bytes = into[0..count], .version = before, .eof = offset + count == before.size };
    }

    pub fn write(self: *Workspace, name: []const u8, bytes: []const u8, expected: Version) !Version {
        if (bytes.len > max_file_bytes) return error.TooLarge;
        var buffer: [path.capacity]u8 = undefined;
        const normalized = try path.normalize(name, &buffer);
        if (normalized.len == 0) return error.NotFile;
        const parent = try path.parent(self.dir, self.io, normalized);
        defer parent.close(self.io);
        return saving.save(parent.dir, self.io, parent.name, bytes, expected);
    }

    pub const Page = struct { entries: []const Entry, more: bool };
    pub fn list(self: *Workspace, name: []const u8, offset: u32, entries: []Entry, names: []u8) !Page {
        if (offset > max_offset or entries.len == 0 or entries.len > max_page_entries) return error.BadPage;
        var buffer: [path.capacity]u8 = undefined;
        const normalized = try path.normalize(name, &buffer);
        const parent = try path.parent(self.dir, self.io, normalized);
        defer parent.close(self.io);
        const kind = (try entry.at(parent.dir, self.io, parent.name)).kind;
        if (kind == .missing) return error.FileNotFound;
        if (kind != .directory) return error.NotDir;
        const dir = try parent.dir.openDir(self.io, parent.name, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(self.io);
        if ((try dir.stat(self.io)).kind != .directory) return error.NotDir;
        var iterator = dir.iterate();
        var skipped: u32 = 0;
        var count: usize = 0;
        var used: usize = 0;
        while (try iterator.next(self.io)) |item| {
            if (skipped < offset) {
                skipped += 1;
                continue;
            }
            if (count == entries.len) return .{ .entries = entries[0..count], .more = true };
            if (item.name.len > names.len - used) return error.NoSpaceLeft;
            @memcpy(names[used..][0..item.name.len], item.name);
            entries[count] = .{ .name = names[used..][0..item.name.len], .kind = entry.kind(item.kind) };
            used += item.name.len;
            count += 1;
        }
        return .{ .entries = entries[0..count], .more = false };
    }

    pub fn meta(self: *Workspace, name: []const u8) !Meta {
        return ops.meta(self.dir, self.io, name);
    }

    pub fn readText(self: *Workspace, name: []const u8, offset: u64, into: []u8, reject_binary: bool) !TextRead {
        return ops.readText(self.dir, self.io, name, offset, into, reject_binary);
    }

    pub fn createEntry(self: *Workspace, name: []const u8, kind: CreateKind, mkdir_p: bool) !Version {
        return ops.createEntry(self.dir, self.io, name, kind, mkdir_p);
    }

    pub fn moveEntry(self: *Workspace, from: []const u8, to: []const u8, overwrite: bool) !Version {
        return ops.moveEntry(self.dir, self.io, from, to, overwrite);
    }

    pub fn deleteEntry(self: *Workspace, name: []const u8, recursive: bool) !void {
        return ops.deleteEntry(self.dir, self.io, name, recursive);
    }

    pub fn tree(self: *Workspace, allocator: std.mem.Allocator, opts: TreeOptions, json_out: []u8) !TreeResult {
        return tree_mod.walk(allocator, self.dir, self.io, opts, json_out);
    }

    pub fn search(
        self: *Workspace,
        allocator: std.mem.Allocator,
        opts: SearchOptions,
        json_out: []u8,
    ) !SearchResult {
        return search_mod.run(allocator, self.dir, self.io, opts, json_out);
    }
};

const workspace = @This();

test "workspace lazy pages and ranged reads stay within the explicitly opened root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "src", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.zig", .data = "abcdef" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "second", .data = "two" });
    var files: workspace.Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    var entries: [1]workspace.Entry = undefined;
    var names: [512]u8 = undefined;
    const first = try files.list("", 0, &entries, &names);
    try std.testing.expectEqual(@as(usize, 1), first.entries.len);
    try std.testing.expect(first.more);
    const second = try files.list(".", 1, &entries, &names);
    try std.testing.expectEqual(@as(usize, 1), second.entries.len);
    try std.testing.expect(!second.more);
    var bytes: [3]u8 = undefined;
    const read = try files.read("src\\main.zig", 2, &bytes);
    try std.testing.expectEqualStrings("cde", read.bytes);
    try std.testing.expect(!read.eof);
    try std.testing.expect((try files.read("src/main.zig", 3, &bytes)).eof);
    try std.testing.expectEqual(workspace.entry.Kind.missing, (try files.stat("missing")).kind);
    try std.testing.expectError(error.FileNotFound, files.read("missing", 0, &bytes));
    try std.testing.expectError(error.FileNotFound, files.list("missing", 0, &entries, &names));
    try std.testing.expectError(error.InvalidPath, files.read("../outside", 0, &bytes));
    try std.testing.expectError(error.BadOffset, files.read("src/main.zig", 7, &bytes));
    try std.testing.expectError(error.NotFile, files.read("src", 0, &bytes));
}

test "workspace refuses final and ancestor symlink escapes without modifying outside files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "sentinel", .data = "preserved" });
    var absolute: [std.fs.max_path_bytes]u8 = undefined;
    const count = try outside.dir.realPath(std.testing.io, &absolute);
    tmp.dir.symLink(std.testing.io, absolute[0..count], "outside", .{ .is_directory = true }) catch |err| {
        if (builtin.os.tag == .windows and err == error.PermissionDenied) return error.SkipZigTest;
        return err;
    };
    var target: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrint(&target, "{s}/sentinel", .{absolute[0..count]});
    try tmp.dir.symLink(std.testing.io, file, "linked", .{});
    var root: workspace.Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    var bytes: [32]u8 = undefined;
    try std.testing.expectError(error.NotFile, root.read("linked", 0, &bytes));
    try std.testing.expectError(error.NotFile, root.write("linked", "clobber", try root.stat("linked")));
    if (root.write("outside/sentinel", "clobber", .{})) |_| return error.Escaped else |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.AccessDenied => {},
        else => return err,
    }
    const kept = try outside.dir.readFileAlloc(std.testing.io, "sentinel", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("preserved", kept);
}

const TreeEntryJson = struct {
    path: []const u8,
    name: []const u8,
    kind: []const u8,
    size: u64,
    modified_ns: i64,
};

const SearchMatchJson = struct {
    line: u32,
    column: u32,
    length: u32,
    preview: []const u8,
};

const SearchGroupJson = struct {
    path: []const u8,
    matches: []const SearchMatchJson,
};

test "workspace tree walks deterministically, respects caps, and ignores symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "secret.txt", .data = "secret" });

    try tmp.dir.createDir(std.testing.io, "src", .default_dir);
    try tmp.dir.createDir(std.testing.io, "src/nested", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".git", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/HEAD", .data = "ref: dev\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "README.md", .data = "readme\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/nested/deep.zig", .data = "const d = 1;\n" });

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = out_buf[0..try outside.dir.realPath(std.testing.io, &out_buf)];
    const link_created = try tryCreateDirSymlink(tmp.dir, std.testing.io, out_path, "outside_link");

    var ws: Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    var json_buf: [32_768]u8 = undefined;

    const full = try ws.tree(std.testing.allocator, .{
        .flags = tree_mod.flag_skip_ignored,
    }, &json_buf);
    try std.testing.expect(!full.truncated);
    try std.testing.expect(std.mem.indexOf(u8, full.json, ".git") == null);
    try std.testing.expect(std.mem.indexOf(u8, full.json, "secret.txt") == null);

    const parsed = try std.json.parseFromSlice([]TreeEntryJson, std.testing.allocator, full.json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, full.count), parsed.value.len);
    try std.testing.expectEqualStrings("src", parsed.value[0].path);
    try std.testing.expectEqualStrings("src/nested", parsed.value[1].path);
    for (parsed.value) |item| {
        if (std.mem.eql(u8, item.path, "outside_link")) {
            try std.testing.expect(link_created);
            try std.testing.expectEqualStrings("symlink", item.kind);
        }
    }

    const shallow = try ws.tree(std.testing.allocator, .{
        .max_depth = 1,
        .flags = tree_mod.flag_skip_ignored,
    }, &json_buf);
    try std.testing.expect(std.mem.indexOf(u8, shallow.json, "src/main.zig") == null);

    const capped = try ws.tree(std.testing.allocator, .{
        .max_entries = 2,
        .flags = tree_mod.flag_skip_ignored,
    }, &json_buf);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqual(@as(u32, 2), capped.count);
}

test "workspace search supports regex, literal, case folding, ignore dirs, binary skip, and caps" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "outside.zig", .data = "const needle_token = 1;\n" });

    try tmp.dir.createDir(std.testing.io, "src", .default_dir);
    try tmp.dir.createDir(std.testing.io, "node_modules", .default_dir);
    try tmp.dir.createDir(std.testing.io, "zig-out", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "src/main.zig",
        .data = "const needle_01 = 1;\nconst other = 2;\nconst NEEDLE_02 = needle_03;\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/binary.elf", .data = "\x7fELF\x00needle_01" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "node_modules/pkg.js", .data = "needle_01" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zig-out/out.txt", .data = "needle_01" });

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = out_buf[0..try outside.dir.realPath(std.testing.io, &out_buf)];
    _ = try tryCreateDirSymlink(tmp.dir, std.testing.io, out_path, "ext");

    var ws: Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    var json_buf: [32_768]u8 = undefined;

    const rx_res = try ws.search(std.testing.allocator, .{
        .query = "needle_\\d+",
        .flags = search_mod.flag_regex | search_mod.flag_case_insensitive,
    }, &json_buf);
    try std.testing.expect(!rx_res.truncated);
    try std.testing.expectEqual(@as(u32, 1), rx_res.file_count);
    try std.testing.expectEqual(@as(u32, 3), rx_res.match_count);
    try std.testing.expectEqual(@as(u32, 1), rx_res.skipped_binary);
    try std.testing.expect(std.mem.indexOf(u8, rx_res.json, "outside.zig") == null);

    const parsed = try std.json.parseFromSlice([]SearchGroupJson, std.testing.allocator, rx_res.json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("src/main.zig", parsed.value[0].path);
    try std.testing.expectEqual(@as(u32, 1), parsed.value[0].matches[0].line);
    try std.testing.expectEqual(@as(u32, 7), parsed.value[0].matches[0].column);
    try std.testing.expectEqual(@as(u32, 3), parsed.value[0].matches[1].line);
    try std.testing.expectEqual(@as(u32, 3), parsed.value[0].matches[2].line);

    const lit_res = try ws.search(std.testing.allocator, .{
        .query = "needle_01",
        .flags = search_mod.flag_include_ignored,
    }, &json_buf);
    try std.testing.expectEqual(@as(u32, 3), lit_res.file_count);

    const capped = try ws.search(std.testing.allocator, .{
        .query = "needle",
        .flags = search_mod.flag_case_insensitive,
        .max_results = 2,
    }, &json_buf);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqual(@as(u32, 2), capped.match_count);

    try std.testing.expectError(
        error.InvalidPattern,
        ws.search(std.testing.allocator, .{ .query = "" }, &json_buf),
    );
    try std.testing.expectError(
        error.InvalidPattern,
        ws.search(std.testing.allocator, .{ .query = "(bad", .flags = search_mod.flag_regex }, &json_buf),
    );
    try std.testing.expectError(
        error.InvalidPath,
        ws.search(std.testing.allocator, .{ .path = "../outside", .query = "needle" }, &json_buf),
    );
}

/// Creates a directory symlink, returning `false` on Windows when privilege is absent.
/// Deletes the empty placeholder directory Zig's `dirSymLinkWindows` leaves behind on failure.
fn tryCreateDirSymlink(dir: std.Io.Dir, io: std.Io, target: []const u8, link_name: []const u8) !bool {
    dir.symLink(io, target, link_name, .{ .is_directory = true }) catch |err| {
        if (builtin.os.tag != .windows or err != error.PermissionDenied) return err;
        dir.deleteDir(io, link_name) catch |del_err| switch (del_err) {
            error.FileNotFound => {},
            else => return del_err,
        };
        return false;
    };
    return true;
}

test "workspace tree omits leftover dir symlink placeholder when creation lacks privilege" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "hidden.txt", .data = "no" });
    try tmp.dir.createDir(std.testing.io, "src", .default_dir);

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = out_buf[0..try outside.dir.realPath(std.testing.io, &out_buf)];
    const created = try tryCreateDirSymlink(tmp.dir, std.testing.io, out_path, "outside_link");

    var ws: Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    var json_buf: [4096]u8 = undefined;
    const res = try ws.tree(std.testing.allocator, .{}, &json_buf);
    const parsed = try std.json.parseFromSlice([]TreeEntryJson, std.testing.allocator, res.json, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("src", parsed.value[0].path);
    try std.testing.expect(std.mem.indexOf(u8, res.json, "hidden.txt") == null);
    if (!created) {
        try std.testing.expectEqual(entry.Kind.missing, (try ws.stat("outside_link")).kind);
        try std.testing.expectEqual(@as(usize, 1), parsed.value.len);
    } else {
        try std.testing.expectEqual(entry.Kind.symlink, (try ws.stat("outside_link")).kind);
    }
}

test {
    _ = entry;
    _ = observation;
    _ = ops;
    _ = path;
    _ = regex;
    _ = registry;
    _ = saving;
    _ = scaffold;
    _ = search_mod;
    _ = store;
    _ = tree_mod;
}
