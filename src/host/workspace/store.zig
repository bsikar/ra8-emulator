//! Workspace registry persistence, validation, and path resolution.
const std = @import("std");

const paths = @import("path.zig");

pub const format_version: u32 = 1;
pub const max_workspaces: usize = 64;
pub const max_id_bytes: usize = 128;
pub const max_name_bytes: usize = 256;
pub const max_preset_bytes: usize = 64;
pub const max_index_bytes: usize = 262_144;
pub const index_filename = "index.json";

/// Public view of one persisted workspace record.
pub const Record = struct {
    id: []const u8,
    name: []const u8,
    root: []const u8,
    preset: []const u8 = "",
    artifact: []const u8 = "",
    created_ns: i64 = 0,
    updated_ns: i64 = 0,
};

/// Heap-owned workspace record stored in a Registry.
pub const OwnedRecord = struct {
    id: []u8,
    name: []u8,
    root: []u8,
    preset: []u8,
    artifact: []u8,
    created_ns: i64,
    updated_ns: i64,

    pub fn view(self: OwnedRecord) Record {
        return .{
            .id = self.id,
            .name = self.name,
            .root = self.root,
            .preset = self.preset,
            .artifact = self.artifact,
            .created_ns = self.created_ns,
            .updated_ns = self.updated_ns,
        };
    }

    pub fn deinit(self: *OwnedRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.root);
        allocator.free(self.preset);
        allocator.free(self.artifact);
    }

    pub fn cloneFrom(allocator: std.mem.Allocator, rec: Record) !OwnedRecord {
        const id = try allocator.dupe(u8, rec.id);
        errdefer allocator.free(id);
        const name = try allocator.dupe(u8, rec.name);
        errdefer allocator.free(name);
        const root = try allocator.dupe(u8, rec.root);
        errdefer allocator.free(root);
        const preset = try allocator.dupe(u8, rec.preset);
        errdefer allocator.free(preset);
        const artifact = try allocator.dupe(u8, rec.artifact);
        return .{
            .id = id,
            .name = name,
            .root = root,
            .preset = preset,
            .artifact = artifact,
            .created_ns = rec.created_ns,
            .updated_ns = rec.updated_ns,
        };
    }
};

const IndexFile = struct {
    version: u32 = format_version,
    active_id: []const u8 = "",
    workspaces: []const Record = &.{},
};

pub const LoadedIndex = struct {
    records: std.ArrayList(OwnedRecord) = .empty,
    active_id: ?[]u8 = null,

    pub fn deinit(self: *LoadedIndex, allocator: std.mem.Allocator) void {
        for (self.records.items) |*item| {
            item.deinit(allocator);
        }
        self.records.deinit(allocator);
        if (self.active_id) |id| allocator.free(id);
    }
};

pub fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > max_name_bytes) return error.InvalidName;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidName;
}

pub fn validateId(id: []const u8) !void {
    if (id.len > max_id_bytes) return error.InvalidId;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.InvalidId;
    if (std.mem.indexOfAny(u8, id, "/\\\x00") != null) return error.InvalidId;
}

pub fn validatePreset(preset: []const u8) !void {
    if (preset.len > max_preset_bytes) return error.InvalidName;
    if (std.mem.indexOfScalar(u8, preset, 0) != null) return error.InvalidName;
}

pub fn validateArtifact(artifact: []const u8) !void {
    if (artifact.len == 0) return;
    var buffer: [paths.capacity]u8 = undefined;
    _ = try paths.normalize(artifact, &buffer);
}

pub fn nowNs(io: std.Io) i64 {
    return std.math.cast(i64, std.Io.Timestamp.now(io, .real).nanoseconds) orelse 0;
}

pub fn generateId(io: std.Io, out: *[19]u8) []const u8 {
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    out[0..3].* = "ws-".*;
    out[3..19].* = hex;
    return out[0..19];
}

pub fn dirSlugForId(id: []const u8, out: []u8) []const u8 {
    const count = @min(id.len, out.len);
    for (id[0..count], 0..) |ch, i| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        out[i] = if (ok) ch else '-';
    }
    return out[0..count];
}

pub fn displayNameFromPath(root: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (trimmed.len == 0) return "workspace";
    const base = std.fs.path.basename(trimmed);
    return if (base.len == 0) "workspace" else base;
}

/// Resolves a requested workspace root path into an absolute path on disk.
/// Expands leading `~/` against `home_dir`; confines relative paths under `store_dir/projects`.
pub fn resolveRootPath(
    allocator: std.mem.Allocator,
    store_dir: []const u8,
    home_dir: ?[]const u8,
    raw_root: []const u8,
    fallback_id: []const u8,
) ![]u8 {
    if (std.mem.indexOfScalar(u8, raw_root, 0) != null) return error.InvalidPath;
    if (raw_root.len == 0) {
        var slug_buf: [max_id_bytes]u8 = undefined;
        const slug = dirSlugForId(fallback_id, &slug_buf);
        if (slug.len == 0) return error.InvalidId;
        return std.fs.path.join(allocator, &.{ store_dir, "projects", slug });
    }
    if (raw_root[0] == '~') return resolveTildePath(allocator, home_dir, raw_root);
    if (std.fs.path.isAbsolute(raw_root)) return allocator.dupe(u8, raw_root);
    var norm_buf: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(raw_root, &norm_buf);
    if (normalized.len == 0) return error.InvalidPath;
    return std.fs.path.join(allocator, &.{ store_dir, "projects", normalized });
}

fn resolveTildePath(allocator: std.mem.Allocator, home_dir: ?[]const u8, raw_root: []const u8) ![]u8 {
    const home = home_dir orelse return error.NoHome;
    if (raw_root.len == 1) return allocator.dupe(u8, home);
    if (raw_root[1] != '/' and raw_root[1] != '\\') return error.InvalidPath;
    var norm_buf: [paths.capacity]u8 = undefined;
    const suffix = try paths.normalize(raw_root[2..], &norm_buf);
    if (suffix.len == 0) return allocator.dupe(u8, home);
    return std.fs.path.join(allocator, &.{ home, suffix });
}

/// Loads persisted workspace records from `<store_dir>/index.json`.
/// Missing index files yield an empty registry.
pub fn loadIndex(allocator: std.mem.Allocator, io: std.Io, store_dir: []const u8) !LoadedIndex {
    var result: LoadedIndex = .{};
    errdefer result.deinit(allocator);
    const bytes = readIndexBytes(allocator, io, store_dir) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(
        IndexFile,
        allocator,
        bytes,
        .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    if (parsed.value.version != format_version) return error.UnsupportedVersion;
    try appendLoadedRecords(allocator, &result.records, parsed.value.workspaces);
    if (parsed.value.active_id.len > 0) {
        result.active_id = try allocator.dupe(u8, parsed.value.active_id);
    }
    return result;
}

fn readIndexBytes(allocator: std.mem.Allocator, io: std.Io, store_dir: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, store_dir, .{});
    defer dir.close(io);
    return dir.readFileAlloc(io, index_filename, allocator, .limited(max_index_bytes));
}

fn appendLoadedRecords(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(OwnedRecord),
    records: []const Record,
) !void {
    for (records) |rec| {
        if (out.items.len >= max_workspaces) break;
        if (rec.id.len == 0 or rec.name.len == 0 or rec.root.len == 0) continue;
        if (hasDuplicate(out.items, rec.id, rec.root)) continue;
        try out.append(allocator, try OwnedRecord.cloneFrom(allocator, rec));
    }
}

fn hasDuplicate(records: []const OwnedRecord, id: []const u8, root: []const u8) bool {
    for (records) |item| {
        if (std.mem.eql(u8, item.id, id) or std.mem.eql(u8, item.root, root)) return true;
    }
    return false;
}

/// Atomically writes `<store_dir>/index.json`.
pub fn saveIndex(
    allocator: std.mem.Allocator,
    io: std.Io,
    store_dir: []const u8,
    active_id: ?[]const u8,
    records: []const OwnedRecord,
) !void {
    try std.Io.Dir.cwd().createDirPath(io, store_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, store_dir, .{});
    defer dir.close(io);

    var views = try allocator.alloc(Record, records.len);
    defer allocator.free(views);
    for (records, 0..) |item, i| {
        views[i] = item.view();
    }
    const payload = try std.json.Stringify.valueAlloc(allocator, IndexFile{
        .version = format_version,
        .active_id = active_id orelse "",
        .workspaces = views,
    }, .{});
    defer allocator.free(payload);

    var staged = try dir.createFileAtomic(io, index_filename, .{
        .replace = true,
        .permissions = std.Io.File.Permissions.default_file,
    });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, payload);
    try staged.file.sync(io);
    try staged.replace(io);
}

/// Serializes workspace records into a JSON array written to `writer`.
pub fn writeRecordsJson(records: []const OwnedRecord, writer: *std.Io.Writer) !void {
    var views: [max_workspaces]Record = undefined;
    const count = @min(records.len, max_workspaces);
    for (records[0..count], 0..) |item, i| {
        views[i] = item.view();
    }
    try std.json.Stringify.value(views[0..count], .{}, writer);
}
