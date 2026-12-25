//! `--app FILE.fwapp` (RA8EMU-1138): `fw_rtos` module apps for the SDHI card.
//!
//! An app reaches the board the way it does on hardware: as a file in the
//! card's root that ra8-firmware's loader reads, verifies and hands to the
//! Module Manager (`mod_sd_hello_m85`). The emulator only admits each app's
//! header against the firmware's rules before boot, so a malformed app is
//! refused with the same error the loader would name instead of after a
//! boot; the signature stays the firmware's check. Root lays the admitted
//! apps beside the `--sd-dir` folder's own entries for the card builder.
//!
//! `--app FILE.fwapp=MODULE.elf` (RA8EMU-1141) also reads the module's ELF,
//! kept beside the app under the header's display name: the name the loader
//! hands the Module Manager, so a debugger can pair a loaded instance with
//! its symbols. The ELF never goes on the card.
const std = @import("std");

const fwapp = @import("ra8_board").image.fwapp;
const host_folder = @import("ra8_host").folder;

/// The most `--app` flags one run takes.
pub const max_apps = 8;
/// Hard upper bound on a single staged app or module ELF file.
const max_file_bytes: usize = 64 * 1024 * 1024;

/// An admitted app: the name it takes in the card's root, its bytes, the
/// name the manager gives the instance (the app file's stem), and the
/// module ELF paired with it, if any.
pub const Staged = struct {
    name: []const u8,
    bytes: []const u8,
    label: []const u8 = "",
    elf: ?[]const u8 = null,
};

/// The separator between an app and its module ELF in one `--app` value.
pub const pair_mark = ".fwapp=";

/// The app path and the module ELF path, when `value` pairs them.
pub fn split(value: []const u8) struct { app: []const u8, elf: ?[]const u8 } {
    const at = std.mem.indexOf(u8, value, pair_mark) orelse return .{ .app = value, .elf = null };
    const cut = at + pair_mark.len - 1;
    return .{ .app = value[0..cut], .elf = value[cut + 1 ..] };
}

/// Read each app, admit its header, and fill `out`; free with `unload`.
/// A file that can't be read or isn't admitted is reported by path.
pub fn load(io: std.Io, allocator: std.mem.Allocator, paths: []const []const u8, out: []Staged) ![]Staged {
    var count: usize = 0;
    errdefer unload(allocator, out[0..count]);
    for (paths) |path| {
        if (count >= out.len) return error.TooManyApps;
        out[count] = try loadOne(io, allocator, path);
        count += 1;
    }
    return out[0..count];
}

fn loadOne(io: std.Io, allocator: std.mem.Allocator, value: []const u8) !Staged {
    const paths = split(value);
    const bytes = try readFile(io, allocator, paths.app);
    errdefer allocator.free(bytes);
    const header = fwapp.parse(bytes) catch |err| {
        std.debug.print("--app {s}: refused, {s}\n", .{ paths.app, @errorName(err) });
        return err;
    };
    const name = std.fs.path.basename(paths.app);
    const module = if (paths.elf) |path| blk: {
        if (path.len == 0) return error.BadAppPair;
        break :blk try readFile(io, allocator, path);
    } else null;
    std.debug.print("app: {s} ({s}, \"{s}\") -> card root\n", .{ name, header.id(), header.name() });
    return .{ .name = name, .bytes = bytes, .label = stem(name), .elf = module };
}

fn readFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| {
        std.debug.print("--app {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
}

/// The name a manager call passes for this app: the file name without
/// its .fwapp extension (`mod_sd_hello_m85`'s loader names instances this
/// way, and the emulator only knows the file name).
fn stem(name: []const u8) []const u8 {
    const mark = std.mem.lastIndexOf(u8, name, pair_mark[0..0] ++ ".fwapp") orelse return name;
    return name[0..mark];
}

/// The paired values among `values`, each with its display name and module
/// ELF, for a debugger to place as modules load; nothing is printed and
/// unpaired values are skipped. Free with `unload`.
pub fn paired(io: std.Io, allocator: std.mem.Allocator, values: []const []const u8, out: []Staged) ![]Staged {
    var count: usize = 0;
    errdefer unload(allocator, out[0..count]);
    for (values) |value| {
        const paths = split(value);
        const module = paths.elf orelse continue;
        if (module.len == 0) return error.BadAppPair;
        if (count >= out.len) return error.TooManyApps;
        const bytes = try readFile(io, allocator, paths.app);
        out[count] = .{ .name = std.fs.path.basename(paths.app), .bytes = bytes };
        count += 1;
        _ = try fwapp.parse(bytes);
        out[count - 1].label = stem(out[count - 1].name);
        out[count - 1].elf = try readFile(io, allocator, module);
    }
    return out[0..count];
}

pub fn unload(allocator: std.mem.Allocator, apps: []const Staged) void {
    for (apps) |app| {
        allocator.free(app.bytes);
        if (app.elf) |module| allocator.free(module);
    }
}

/// The card's root as the builder reads it: the `--sd-dir` folder, when
/// there is one, with the apps added as files. An app whose name the folder
/// already has is refused rather than either copy quietly winning.
pub const Root = struct {
    base: ?host_folder.Folder,
    apps: []const Staged,

    pub fn close(self: *Root) void {
        if (self.base) |*base| base.close();
    }

    pub fn list(self: Root, allocator: std.mem.Allocator) ![]host_folder.Entry {
        var entries: std.ArrayList(host_folder.Entry) = if (self.base) |base|
            .fromOwnedSlice(try base.list(allocator))
        else
            .empty;
        errdefer {
            for (entries.items) |entry| {
                allocator.free(entry.name);
            }
            entries.deinit(allocator);
        }
        for (self.apps) |app| {
            for (entries.items) |entry| {
                if (std.mem.eql(u8, entry.name, app.name)) return error.AppNameTaken;
            }
            const name = try allocator.dupe(u8, app.name);
            errdefer allocator.free(name);
            try entries.append(allocator, .{ .name = name, .kind = .file });
        }
        return entries.toOwnedSlice(allocator);
    }

    pub fn free(allocator: std.mem.Allocator, entries: []host_folder.Entry) void {
        host_folder.Folder.free(allocator, entries);
    }

    /// A subfolder of the `--sd-dir` folder; apps sit only in the root.
    pub fn sub(self: Root, name: []const u8) !host_folder.Folder {
        const base = self.base orelse return error.FileNotFound;
        return base.sub(name);
    }

    pub fn size(self: Root, name: []const u8) !u64 {
        if (self.find(name)) |app| return app.bytes.len;
        const base = self.base orelse return error.FileNotFound;
        return base.size(name);
    }

    pub fn read(self: Root, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        if (self.find(name)) |app| return allocator.dupe(u8, app.bytes);
        const base = self.base orelse return error.FileNotFound;
        return base.read(allocator, name);
    }

    fn find(self: Root, name: []const u8) ?Staged {
        for (self.apps) |app| {
            if (std.mem.eql(u8, app.name, name)) return app;
        }
        return null;
    }
};

const test_code_len = 16;
const test_data_len = 8;
const test_image_len = fwapp.header_len + test_code_len + test_data_len;

fn testFwappSample() [test_image_len]u8 {
    var bytes = @as([test_image_len]u8, @splat(0));
    const words = [_]u32{
        fwapp.magic,
        fwapp.version,
        0,
        test_code_len,
        test_data_len,
        0x400,
        1,
        fwapp.Capability.display,
    };
    for (words, 0..) |w, i| {
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], w, .little);
    }
    @memcpy(bytes[32..40], "demo.app");
    @memcpy(bytes[64..68], "Demo");
    return bytes;
}

test "split and stem separate paired apps from bare paths" {
    const bare = split("dir/hello.fwapp");
    try std.testing.expectEqualStrings("dir/hello.fwapp", bare.app);
    try std.testing.expectEqual(@as(?[]const u8, null), bare.elf);

    const both = split("dir/hello.fwapp=build/hello.elf");
    try std.testing.expectEqualStrings("dir/hello.fwapp", both.app);
    try std.testing.expectEqualStrings("build/hello.elf", both.elf.?);

    const trailing = split("hello.fwapp=");
    try std.testing.expectEqualStrings("hello.fwapp", trailing.app);
    try std.testing.expectEqualStrings("", trailing.elf.?);

    try std.testing.expectEqualStrings("hello", stem("hello.fwapp"));
    try std.testing.expectEqualStrings("plain", stem("plain"));
}

test "load and paired enforce output capacity and reject empty elf paths" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sample = testFwappSample();
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.fwapp", .data = &sample });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.elf", .data = "ELF!" });

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const app_path = try std.fmt.allocPrint(alloc, "{s}/demo.fwapp", .{dir_path});
    defer alloc.free(app_path);
    const pair_path = try std.fmt.allocPrint(alloc, "{s}/demo.fwapp={s}/demo.elf", .{ dir_path, dir_path });
    defer alloc.free(pair_path);
    const bad_pair = try std.fmt.allocPrint(alloc, "{s}/demo.fwapp=", .{dir_path});
    defer alloc.free(bad_pair);

    var empty_out: [0]Staged = .{};
    try std.testing.expectError(error.TooManyApps, load(io, alloc, &.{app_path}, &empty_out));
    try std.testing.expectError(error.TooManyApps, paired(io, alloc, &.{pair_path}, &empty_out));

    var out: [2]Staged = undefined;
    try std.testing.expectError(error.BadAppPair, load(io, alloc, &.{bad_pair}, &out));
    try std.testing.expectError(error.BadAppPair, paired(io, alloc, &.{bad_pair}, &out));

    const loaded = try load(io, alloc, &.{pair_path}, &out);
    defer unload(alloc, loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("demo.fwapp", loaded[0].name);
    try std.testing.expectEqualStrings("demo", loaded[0].label);
    try std.testing.expectEqualStrings("ELF!", loaded[0].elf.?);

    var paired_out: [2]Staged = undefined;
    const only_paired = try paired(io, alloc, &.{ app_path, pair_path }, &paired_out);
    defer unload(alloc, only_paired);
    try std.testing.expectEqual(@as(usize, 1), only_paired.len);
    try std.testing.expectEqualStrings("demo", only_paired[0].label);
    try std.testing.expectEqualStrings("ELF!", only_paired[0].elf.?);
}

test "Root serves staged apps and rejects duplicate names" {
    const alloc = std.testing.allocator;
    const staged = [_]Staged{
        .{ .name = "alpha.fwapp", .bytes = "abc" },
        .{ .name = "beta.fwapp", .bytes = "defgh" },
    };
    var root: Root = .{ .base = null, .apps = &staged };
    defer root.close();

    const entries = try root.list(alloc);
    defer Root.free(alloc, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("alpha.fwapp", entries[0].name);
    try std.testing.expectEqualStrings("beta.fwapp", entries[1].name);

    try std.testing.expectEqual(@as(u64, 5), try root.size("beta.fwapp"));
    const data = try root.read(alloc, "alpha.fwapp");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("abc", data);
    try std.testing.expectError(error.FileNotFound, root.size("missing.fwapp"));
    try std.testing.expectError(error.FileNotFound, root.read(alloc, "missing.fwapp"));
    try std.testing.expectError(error.FileNotFound, root.sub("subdir"));

    const dup = [_]Staged{
        .{ .name = "same.fwapp", .bytes = "1" },
        .{ .name = "same.fwapp", .bytes = "2" },
    };
    const dup_root: Root = .{ .base = null, .apps = &dup };
    try std.testing.expectError(error.AppNameTaken, dup_root.list(alloc));
}
