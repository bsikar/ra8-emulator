//! Host loader for `--parts-dir <dir>` (`parts.toml` or `manifest.toml`).
//!
//! Shared between the `ra8_emulator` CLI and embedded MCP server so declarative
//! hardware manifests and relative asset paths (`profile`, `sd_image`,
//! `camera_image`) resolve identically everywhere.
const std = @import("std");

const board_registry = @import("ra8_board").registry;
const parts_manifest = @import("ra8_board").parts_manifest;
const served_card = @import("served_card.zig");

pub const max_manifest_bytes: usize = 256 * 1024;

pub const Loaded = struct {
    raw_text: []u8,
    manifest: parts_manifest.Manifest,
    profile_path: ?[]u8 = null,
    sd_image_path: ?[]u8 = null,
    camera_image_path: ?[]u8 = null,

    pub fn deinit(self: *Loaded, gpa: std.mem.Allocator) void {
        if (self.profile_path) |p| gpa.free(p);
        if (self.sd_image_path) |p| gpa.free(p);
        if (self.camera_image_path) |p| gpa.free(p);
        gpa.free(self.raw_text);
        self.* = undefined;
    }
};

/// Read `<dir_path>/parts.toml` (falling back to `<dir_path>/manifest.toml`),
/// parse its declarative board/parts entries, and resolve relative asset paths.
pub fn load(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !Loaded {
    const raw = try readManifestBytes(gpa, io, dir_path);
    errdefer gpa.free(raw);
    const manifest = try parts_manifest.parse(raw);

    const profile_path = try resolveOptional(gpa, dir_path, manifest.profile);
    errdefer if (profile_path) |p| gpa.free(p);
    const sd_image_path = try resolveOptional(gpa, dir_path, manifest.sd_image);
    errdefer if (sd_image_path) |p| gpa.free(p);
    const camera_image_path = try resolveOptional(gpa, dir_path, manifest.camera_image);
    errdefer if (camera_image_path) |p| gpa.free(p);

    return .{
        .raw_text = raw,
        .manifest = manifest,
        .profile_path = profile_path,
        .sd_image_path = sd_image_path,
        .camera_image_path = camera_image_path,
    };
}

fn readManifestBytes(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]u8 {
    const candidates = [_][]const u8{ "parts.toml", "manifest.toml" };
    for (candidates) |name| {
        const joined = try std.fs.path.join(gpa, &.{ dir_path, name });
        defer gpa.free(joined);
        return std.Io.Dir.cwd().readFileAlloc(io, joined, gpa, .limited(max_manifest_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.ManifestNotFound;
}

pub const ResolvedStartup = struct {
    part: ?[]const u8 = null,
    sdhi: served_card.Options = .{},
};

fn resolveManifestPart(l: *const Loaded, reg: ?*const board_registry.BoardRegistry) ?[]const u8 {
    if (reg) |r| {
        if (l.manifest.board_name.len > 0 and r.resolve(l.manifest.board_name) != null) {
            return l.manifest.board_name;
        }
    }
    return if (l.manifest.base_mcu.len > 0) l.manifest.base_mcu else null;
}

/// Combine explicit CLI flags with an optional loaded `--parts-dir` manifest.
pub fn resolveStartup(
    explicit_part: ?[]const u8,
    explicit_sd_image: ?[]const u8,
    explicit_sd_writable: bool,
    loaded: ?*const Loaded,
    reg: ?*const board_registry.BoardRegistry,
) ResolvedStartup {
    const part = explicit_part orelse if (loaded) |l| resolveManifestPart(l, reg) else null;
    return .{
        .part = part,
        .sdhi = .{
            .image = explicit_sd_image orelse if (loaded) |l| l.sd_image_path else null,
            .writable = explicit_sd_writable or if (loaded) |l| l.manifest.sd_writable else false,
        },
    };
}

fn resolveOptional(gpa: std.mem.Allocator, dir_path: []const u8, rel: ?[]const u8) !?[]u8 {
    const path = rel orelse return null;
    if (std.fs.path.isAbsolute(path)) return try gpa.dupe(u8, path);
    return try std.fs.path.join(gpa, &.{ dir_path, path });
}

test "load reads parts.toml and manifest.toml fallback and resolves relative assets" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_abs = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(dir_abs);

    try std.testing.expectError(error.ManifestNotFound, load(gpa, std.testing.io, dir_abs));

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "manifest.toml",
        .data =
        \\[board]
        \\name = "demo-board"
        \\base_mcu = "ra8p1"
        \\sd_image = "sd.img"
        \\sd_writable = true
        \\
        \\[[part]]
        \\model = "max17048"
        \\endpoint = "i2c:riic@0x36"
        ,
    });

    var loaded = try load(gpa, std.testing.io, dir_abs);
    defer loaded.deinit(gpa);
    try std.testing.expectEqualStrings("demo-board", loaded.manifest.board_name);
    try std.testing.expectEqualStrings("ra8p1", loaded.manifest.base_mcu);
    try std.testing.expect(loaded.manifest.sd_writable);
    try std.testing.expect(std.mem.endsWith(u8, loaded.sd_image_path.?, "sd.img"));
    try std.testing.expectEqual(@as(usize, 1), loaded.manifest.attachItems().len);

    // parts.toml takes precedence over manifest.toml when both exist.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "parts.toml",
        .data = "[board]\nname = \"override-board\"\nbase_mcu = \"ra8d2\"\n",
    });
    var loaded2 = try load(gpa, std.testing.io, dir_abs);
    defer loaded2.deinit(gpa);
    try std.testing.expectEqualStrings("override-board", loaded2.manifest.board_name);
    try std.testing.expectEqualStrings("ra8d2", loaded2.manifest.base_mcu);
}
