//! Session-independent directory-scoped workspace registry and lifecycle.
const std = @import("std");

const scaffold = @import("scaffold.zig");
const store = @import("store.zig");
const Workspace = @import("workspace.zig").Workspace;

pub const Record = store.Record;
pub const OwnedRecord = store.OwnedRecord;
pub const max_workspaces = store.max_workspaces;

pub const CreateOptions = struct {
    id: []const u8 = "",
    name: []const u8,
    root: []const u8 = "",
    preset: []const u8 = "",
    artifact: []const u8 = "",
    scaffold_dirs: bool = true,
};

pub const OpenOptions = struct {
    id: []const u8 = "",
    root: []const u8 = "",
    scaffold_dirs: bool = true,
};

/// Owns the persisted workspace index and the currently attached Workspace handle.
/// Outlives individual RPC connections and emulator firmware sessions.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store_dir: []u8,
    home_dir: ?[]u8 = null,
    records: std.ArrayList(OwnedRecord) = .empty,
    active_id: ?[]u8 = null,
    active_workspace: ?Workspace = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        store_dir: []const u8,
        home_dir: ?[]const u8,
    ) !Registry {
        const owned_store = try allocator.dupe(u8, store_dir);
        errdefer allocator.free(owned_store);
        const owned_home = if (home_dir) |h| try allocator.dupe(u8, h) else null;
        errdefer if (owned_home) |h| allocator.free(h);

        var loaded = try store.loadIndex(allocator, io, store_dir);
        errdefer loaded.deinit(allocator);

        return .{
            .allocator = allocator,
            .io = io,
            .store_dir = owned_store,
            .home_dir = owned_home,
            .records = loaded.records,
            .active_id = loaded.active_id,
            .active_workspace = null,
        };
    }

    pub fn deinit(self: *Registry) void {
        if (self.active_workspace) |*ws| ws.close();
        self.active_workspace = null;
        for (self.records.items) |*item| {
            item.deinit(self.allocator);
        }
        self.records.deinit(self.allocator);
        if (self.active_id) |id| self.allocator.free(id);
        if (self.home_dir) |h| self.allocator.free(h);
        self.allocator.free(self.store_dir);
    }

    pub fn activeWorkspace(self: *Registry) ?*Workspace {
        if (self.active_workspace) |*ws| return ws;
        return null;
    }

    pub fn current(self: *const Registry) ?Record {
        if (self.active_workspace == null) return null;
        const id = self.active_id orelse return null;
        const idx = self.findById(id) orelse return null;
        return self.records.items[idx].view();
    }

    pub fn activeId(self: *const Registry) []const u8 {
        return self.active_id orelse "";
    }

    pub fn recordsSlice(self: *const Registry) []const OwnedRecord {
        return self.records.items;
    }

    /// Creates and persists a workspace directory, scaffolds standard subdirectories,
    /// records metadata in the registry, and attaches it. Re-attaches without
    /// duplicating if a workspace with the same `id` or canonical `root` exists.
    pub fn create(self: *Registry, opts: CreateOptions) !Record {
        try store.validateName(opts.name);
        try store.validateId(opts.id);
        try store.validatePreset(opts.preset);
        try store.validateArtifact(opts.artifact);

        if (opts.id.len > 0) {
            if (self.findById(opts.id)) |existing_idx| {
                return self.reattachOnCreate(existing_idx, opts);
            }
        }

        var generated_buf: [19]u8 = undefined;
        const chosen_id = if (opts.id.len > 0) opts.id else store.generateId(self.io, &generated_buf);
        const resolved = try store.resolveRootPath(
            self.allocator,
            self.store_dir,
            self.home_dir,
            opts.root,
            chosen_id,
        );
        defer self.allocator.free(resolved);

        var dir = try scaffold.ensureRoot(self.io, resolved);
        errdefer dir.close(self.io);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const canonical = real_buf[0..try dir.realPath(self.io, &real_buf)];
        if (opts.scaffold_dirs) try scaffold.ensureStandardDirs(dir, self.io);

        if (self.findByRoot(canonical)) |existing_idx| {
            return self.attachMatched(existing_idx, dir, opts.name, opts.preset, opts.artifact);
        }

        try self.ensureCapacity();
        const now = store.nowNs(self.io);
        return self.appendAndActivate(.{
            .id = chosen_id,
            .name = opts.name,
            .root = canonical,
            .preset = opts.preset,
            .artifact = opts.artifact,
            .created_ns = now,
            .updated_ns = now,
        }, dir);
    }

    /// Opens and attaches an existing workspace by `id`, by `root`, or re-attaches
    /// to the last persisted active workspace when both are empty.
    pub fn open(self: *Registry, opts: OpenOptions) !Record {
        try store.validateId(opts.id);
        if (opts.id.len == 0 and opts.root.len == 0) {
            const id = self.active_id orelse return error.FileNotFound;
            const idx = self.findById(id) orelse return error.FileNotFound;
            return self.openAtIndex(idx, opts.scaffold_dirs);
        }
        if (opts.id.len > 0) {
            const idx = self.findById(opts.id) orelse return error.FileNotFound;
            return self.openAtIndex(idx, opts.scaffold_dirs);
        }
        return self.openByRoot(opts.root, opts.scaffold_dirs);
    }

    /// Attaches an explicit directory (e.g. CLI `--workspace DIR`), preserving any
    /// existing registry metadata for that canonical root without scaffolding extra dirs.
    pub fn attachExistingDir(self: *Registry, root_path: []const u8) !Record {
        if (root_path.len == 0 or std.mem.indexOfScalar(u8, root_path, 0) != null) return error.InvalidPath;
        var dir = try scaffold.ensureRoot(self.io, root_path);
        errdefer dir.close(self.io);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const canonical = real_buf[0..try dir.realPath(self.io, &real_buf)];

        if (self.findByRoot(canonical)) |existing_idx| {
            try self.activateIndex(existing_idx, dir);
            return self.records.items[existing_idx].view();
        }

        try self.ensureCapacity();
        var generated_buf: [19]u8 = undefined;
        const id = store.generateId(self.io, &generated_buf);
        const now = store.nowNs(self.io);
        return self.appendAndActivate(.{
            .id = id,
            .name = store.displayNameFromPath(canonical),
            .root = canonical,
            .created_ns = now,
            .updated_ns = now,
        }, dir);
    }

    /// Attempts to re-attach the last persisted active workspace after a restart.
    /// Returns null if none was active or its directory is no longer present.
    pub fn attachActive(self: *Registry) !?Record {
        const id = self.active_id orelse return null;
        const idx = self.findById(id) orelse return null;
        return self.openAtIndex(idx, false) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
    }

    /// Updates the optional staged artifact path on the active workspace.
    pub fn updateArtifact(self: *Registry, artifact: []const u8) !Record {
        try store.validateArtifact(artifact);
        const id = self.active_id orelse return error.Unavailable;
        const idx = self.findById(id) orelse return error.FileNotFound;
        const next = try self.allocator.dupe(u8, artifact);
        self.allocator.free(self.records.items[idx].artifact);
        self.records.items[idx].artifact = next;
        self.records.items[idx].updated_ns = store.nowNs(self.io);
        try self.save();
        return self.records.items[idx].view();
    }

    /// Detaches the active workspace handle without removing its directory or metadata.
    pub fn detach(self: *Registry) !void {
        if (self.active_workspace) |*ws| ws.close();
        self.active_workspace = null;
        if (self.active_id) |id| self.allocator.free(id);
        self.active_id = null;
        try self.save();
    }

    /// Removes one workspace record from the registry index without deleting files on disk.
    pub fn remove(self: *Registry, id: []const u8) !void {
        try store.validateId(id);
        if (id.len == 0) return error.InvalidId;
        const idx = self.findById(id) orelse return error.FileNotFound;
        if (self.active_id) |active| {
            if (std.mem.eql(u8, active, id)) {
                if (self.active_workspace) |*ws| ws.close();
                self.active_workspace = null;
                self.allocator.free(active);
                self.active_id = null;
            }
        }
        var removed = self.records.orderedRemove(idx);
        removed.deinit(self.allocator);
        try self.save();
    }

    pub fn save(self: *Registry) !void {
        try store.saveIndex(self.allocator, self.io, self.store_dir, self.active_id, self.records.items);
    }

    fn reattachOnCreate(self: *Registry, existing_idx: usize, opts: CreateOptions) !Record {
        const existing_root = self.records.items[existing_idx].root;
        if (opts.root.len > 0) {
            const resolved = try store.resolveRootPath(
                self.allocator,
                self.store_dir,
                self.home_dir,
                opts.root,
                opts.id,
            );
            defer self.allocator.free(resolved);
            var probe = try scaffold.ensureRoot(self.io, resolved);
            defer probe.close(self.io);
            var real_buf: [std.fs.max_path_bytes]u8 = undefined;
            const canonical = real_buf[0..try probe.realPath(self.io, &real_buf)];
            if (!std.mem.eql(u8, canonical, existing_root)) return error.Conflict;
        }
        var dir = try scaffold.ensureRoot(self.io, existing_root);
        errdefer dir.close(self.io);
        if (opts.scaffold_dirs) try scaffold.ensureStandardDirs(dir, self.io);
        return self.attachMatched(existing_idx, dir, opts.name, opts.preset, opts.artifact);
    }

    fn attachMatched(
        self: *Registry,
        idx: usize,
        dir: std.Io.Dir,
        name: []const u8,
        preset: []const u8,
        artifact: []const u8,
    ) !Record {
        var rec = &self.records.items[idx];
        if (name.len > 0) try replaceString(self.allocator, &rec.name, name);
        if (preset.len > 0) try replaceString(self.allocator, &rec.preset, preset);
        if (artifact.len > 0) try replaceString(self.allocator, &rec.artifact, artifact);
        try self.activateIndex(idx, dir);
        return self.records.items[idx].view();
    }

    fn openAtIndex(self: *Registry, idx: usize, do_scaffold: bool) !Record {
        const root = self.records.items[idx].root;
        var dir = try std.Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true });
        errdefer dir.close(self.io);
        if ((try dir.stat(self.io)).kind != .directory) return error.NotDir;
        if (do_scaffold) try scaffold.ensureStandardDirs(dir, self.io);
        try self.activateIndex(idx, dir);
        return self.records.items[idx].view();
    }

    fn openByRoot(self: *Registry, raw_root: []const u8, do_scaffold: bool) !Record {
        const resolved = try store.resolveRootPath(self.allocator, self.store_dir, self.home_dir, raw_root, "");
        defer self.allocator.free(resolved);
        var dir = try std.Io.Dir.cwd().openDir(self.io, resolved, .{ .iterate = true });
        errdefer dir.close(self.io);
        if ((try dir.stat(self.io)).kind != .directory) return error.NotDir;
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const canonical = real_buf[0..try dir.realPath(self.io, &real_buf)];
        if (do_scaffold) try scaffold.ensureStandardDirs(dir, self.io);

        if (self.findByRoot(canonical)) |existing_idx| {
            try self.activateIndex(existing_idx, dir);
            return self.records.items[existing_idx].view();
        }
        try self.ensureCapacity();
        var generated_buf: [19]u8 = undefined;
        const id = store.generateId(self.io, &generated_buf);
        const now = store.nowNs(self.io);
        return self.appendAndActivate(.{
            .id = id,
            .name = store.displayNameFromPath(canonical),
            .root = canonical,
            .created_ns = now,
            .updated_ns = now,
        }, dir);
    }

    fn appendAndActivate(self: *Registry, rec: Record, dir: std.Io.Dir) !Record {
        var owned = try OwnedRecord.cloneFrom(self.allocator, rec);
        var appended = false;
        errdefer if (!appended) owned.deinit(self.allocator);
        try self.records.append(self.allocator, owned);
        appended = true;
        errdefer {
            var dropped = self.records.pop().?;
            dropped.deinit(self.allocator);
        }
        const idx = self.records.items.len - 1;
        try self.activateIndex(idx, dir);
        return self.records.items[idx].view();
    }

    fn activateIndex(self: *Registry, idx: usize, dir: std.Io.Dir) !void {
        const next_id = try self.allocator.dupe(u8, self.records.items[idx].id);
        errdefer self.allocator.free(next_id);
        const old_id = self.active_id;
        const old_ws = self.active_workspace;
        self.active_id = next_id;
        self.active_workspace = .{ .dir = dir, .io = self.io };
        self.records.items[idx].updated_ns = store.nowNs(self.io);
        self.save() catch |err| {
            self.active_workspace = old_ws;
            self.active_id = old_id;
            self.allocator.free(next_id);
            return err;
        };
        if (old_ws) |ws| {
            var closing = ws;
            closing.close();
        }
        if (old_id) |id| self.allocator.free(id);
    }

    fn ensureCapacity(self: *Registry) !void {
        if (self.records.items.len < max_workspaces) return;
        var i: usize = 0;
        while (i < self.records.items.len) {
            const is_active = if (self.active_id) |aid| std.mem.eql(u8, aid, self.records.items[i].id) else false;
            if (!is_active and !dirExists(self.io, self.records.items[i].root)) {
                var stale = self.records.orderedRemove(i);
                stale.deinit(self.allocator);
                continue;
            }
            i += 1;
        }
        if (self.records.items.len >= max_workspaces) return error.TooManyWorkspaces;
    }

    fn findById(self: *const Registry, id: []const u8) ?usize {
        for (self.records.items, 0..) |item, i| {
            if (std.mem.eql(u8, item.id, id)) return i;
        }
        return null;
    }

    fn findByRoot(self: *const Registry, root: []const u8) ?usize {
        for (self.records.items, 0..) |item, i| {
            if (std.mem.eql(u8, item.root, root)) return i;
        }
        return null;
    }
};

fn replaceString(allocator: std.mem.Allocator, slot: *[]u8, value: []const u8) !void {
    const duped = try allocator.dupe(u8, value);
    allocator.free(slot.*);
    slot.* = duped;
}

fn dirExists(io: std.Io, dir_path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return false;
    d.close(io);
    return true;
}
