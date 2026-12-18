//! `--app FILE.ra8app` (RA8EMU-1138): ThreadX module apps for the SDHI card.
//!
//! An app reaches the board the way it does on hardware: as a file in the
//! card's root that ra8-firmware's loader reads, verifies and hands to the
//! Module Manager (txm_sd_hello_m85). The emulator only admits each app's
//! header against the firmware's rules before boot, so a malformed app is
//! refused with the same error the loader would name instead of after a
//! boot; the signature stays the firmware's check. Root lays the admitted
//! apps beside the `--sd-dir` folder's own entries for the card builder.
//!
//! `--app FILE.ra8app=MODULE.elf` (RA8EMU-1141) also reads the module's ELF,
//! kept beside the app under the header's display name: the name the loader
//! hands the Module Manager, so a debugger can pair a loaded instance with
//! its symbols. The ELF never goes on the card.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const elf = @import("ra8_board").image.elf;
const host_folder = @import("ra8_host").folder;
const ra8_host = @import("ra8_host");
const ra8app = @import("ra8_board").image.ra8app;
const sd_image = @import("ra8_components").sd_card.image;
const sd_mkimage = @import("ra8_components").sd_card.mkimage;
const txm_debug = @import("ra8_session").txm.debug;

/// The most `--app` flags one run takes.
pub const max_apps = 8;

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
pub const pair_mark = ".ra8app=";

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
        out[count] = try loadOne(io, allocator, path);
        count += 1;
    }
    return out[0..count];
}

fn loadOne(io: std.Io, allocator: std.mem.Allocator, value: []const u8) !Staged {
    const paths = split(value);
    const bytes = try readFile(io, allocator, paths.app);
    errdefer allocator.free(bytes);
    const header = ra8app.parse(bytes) catch |err| {
        std.debug.print("--app {s}: refused, {s}\n", .{ paths.app, @errorName(err) });
        return err;
    };
    const name = std.fs.path.basename(paths.app);
    const module = if (paths.elf) |path| try readFile(io, allocator, path) else null;
    std.debug.print("app: {s} ({s}, \"{s}\") -> card root\n", .{ name, header.id(), header.name() });
    return .{ .name = name, .bytes = bytes, .label = stem(name), .elf = module };
}

fn readFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(std.math.maxInt(u32))) catch |err| {
        std.debug.print("--app {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
}

/// The name a manager call passes for this app: the file name without
/// its .ra8app extension (txm_sd_hello_m85's loader names instances this
/// way, and the emulator only knows the file name).
fn stem(name: []const u8) []const u8 {
    const mark = std.mem.lastIndexOf(u8, name, pair_mark[0..0] ++ ".ra8app") orelse return name;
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
        const bytes = try readFile(io, allocator, paths.app);
        out[count] = .{ .name = std.fs.path.basename(paths.app), .bytes = bytes };
        count += 1;
        _ = try ra8app.parse(bytes);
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
/// What one card build reports: its file and dir counts and its size in
/// 512-byte blocks.
pub const Built = struct { files: usize, dirs: usize, blocks: u32 };

/// Build the card image from `root` and hand its bytes to `board`'s host
/// card, read back block by block the way the card's RAM store takes them.
pub fn buildCard(board: *Board, allocator: std.mem.Allocator, root: Root, label: []const u8) !Built {
    var img = sd_image.Image.init(allocator);
    defer img.deinit();
    const built = try sd_mkimage.build(allocator, &img, root, label);
    const bytes = try allocator.alloc(u8, @as(usize, img.capacity_blocks) * 512);
    defer allocator.free(bytes);
    var index: u32 = 0;
    while (index < img.capacity_blocks) : (index += 1) {
        _ = img.read(index, bytes[@as(usize, index) * 512 ..][0..512]);
    }
    try board.host_card.loadBytes(bytes);
    return .{ .files = built.files, .dirs = built.dirs, .blocks = img.capacity_blocks };
}

/// Fill `board`'s host card from the `--app` values alone (RA8EMU-1142):
/// the card the GUI and an apps-only serve run boot from.
pub fn fillCard(board: *Board, io: std.Io, allocator: std.mem.Allocator, values: []const []const u8) !void {
    var staged: [max_apps]Staged = undefined;
    const apps = try load(io, allocator, values, &staged);
    defer unload(allocator, apps);
    _ = try buildCard(board, allocator, .{ .base = null, .apps = apps }, "--app");
}

/// The debugger pairs for `apps`' module ELFs (RA8EMU-1141): the app's
/// instance name and its ELF image.
pub fn pairs(apps: []const Staged, into: *[max_apps]txm_debug.Pair) ![]const txm_debug.Pair {
    var count: usize = 0;
    for (apps) |app| {
        const module = app.elf orelse continue;
        into[count] = .{ .label = app.label, .image = try elf.Image.init(module) };
        count += 1;
    }
    return into[0..count];
}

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

const test_io = std.testing.io;
const card_apps = @This();

const code_len = 16;
const data_len = 8;
const image_len = ra8app.header_len + code_len + data_len;

fn sample() [image_len]u8 {
    var bytes = @as([image_len]u8, @splat(0));
    const words = [_]u32{ ra8app.magic, ra8app.version, 4, code_len, data_len, 0x800, 1, ra8app.Capability.display };
    for (words, 0..) |value, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], value, .little);
    }
    @memcpy(bytes[32..][0..9], "com.hello");
    @memcpy(bytes[64..][0..5], "Hello");
    return bytes;
}

fn pathIn(tmp: std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

test "an admitted app keeps its file name and bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = sample();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "hello.ra8app", .data = &bytes });
    const path = try pathIn(tmp, "hello.ra8app");
    defer std.testing.allocator.free(path);
    var out: [card_apps.max_apps]card_apps.Staged = undefined;
    const apps = try card_apps.load(test_io, std.testing.allocator, &.{path}, &out);
    defer card_apps.unload(std.testing.allocator, apps);
    try std.testing.expectEqual(@as(usize, 1), apps.len);
    try std.testing.expectEqualStrings("hello.ra8app", apps[0].name);
    try std.testing.expectEqualSlices(u8, &bytes, apps[0].bytes);
}

test "an app the firmware would refuse never reaches the card" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes = sample();
    bytes[0] ^= 0xff;
    try tmp.dir.writeFile(test_io, .{ .sub_path = "bad.ra8app", .data = &bytes });
    const path = try pathIn(tmp, "bad.ra8app");
    defer std.testing.allocator.free(path);
    var out: [card_apps.max_apps]card_apps.Staged = undefined;
    try std.testing.expectError(error.Validation, card_apps.load(test_io, std.testing.allocator, &.{path}, &out));
}

test "a short app is refused as the firmware refuses it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = sample();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "short.ra8app", .data = bytes[0 .. image_len - 1] });
    const path = try pathIn(tmp, "short.ra8app");
    defer std.testing.allocator.free(path);
    var out: [card_apps.max_apps]card_apps.Staged = undefined;
    try std.testing.expectError(error.ShortImage, card_apps.load(test_io, std.testing.allocator, &.{path}, &out));
}

test "with no folder the root holds just the apps" {
    const bytes = sample();
    const root: card_apps.Root = .{ .base = null, .apps = &.{.{ .name = "hello.ra8app", .bytes = &bytes }} };
    const entries = try root.list(std.testing.allocator);
    defer card_apps.Root.free(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("hello.ra8app", entries[0].name);
    try std.testing.expectEqual(@as(u64, image_len), try root.size("hello.ra8app"));
    const read = try root.read(std.testing.allocator, "hello.ra8app");
    defer std.testing.allocator.free(read);
    try std.testing.expectEqualSlices(u8, &bytes, read);
    try std.testing.expectError(error.FileNotFound, root.size("other.bin"));
}

test "apps join the folder's files and a name clash is refused" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "notes.txt", .data = "hi" });
    const bytes = sample();
    const folder = ra8_host.folder.Folder.of(test_io, tmp.dir);
    const root: card_apps.Root = .{ .base = folder, .apps = &.{.{ .name = "hello.ra8app", .bytes = &bytes }} };
    const entries = try root.list(std.testing.allocator);
    defer card_apps.Root.free(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(@as(u64, 2), try root.size("notes.txt"));
    const clash: card_apps.Root = .{ .base = folder, .apps = &.{.{ .name = "notes.txt", .bytes = &bytes }} };
    try std.testing.expectError(error.AppNameTaken, clash.list(std.testing.allocator));
}

test "two apps with one file name are refused" {
    const bytes = sample();
    const app: card_apps.Staged = .{ .name = "hello.ra8app", .bytes = &bytes };
    const root: card_apps.Root = .{ .base = null, .apps = &.{ app, app } };
    try std.testing.expectError(error.AppNameTaken, root.list(std.testing.allocator));
}

test "an --app value splits into the app and its module ELF" {
    const got_paired = card_apps.split("out/hello.ra8app=out/hello.elf");
    try std.testing.expectEqualStrings("out/hello.ra8app", got_paired.app);
    try std.testing.expectEqualStrings("out/hello.elf", got_paired.elf.?);
    const alone = card_apps.split("out/hello.ra8app");
    try std.testing.expectEqualStrings("out/hello.ra8app", alone.app);
    try std.testing.expectEqual(@as(?[]const u8, null), alone.elf);
}

test "a paired app keeps its module ELF under the app file's stem" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = sample();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "hello.ra8app", .data = &bytes });
    try tmp.dir.writeFile(test_io, .{ .sub_path = "hello.elf", .data = "module elf" });
    const app = try pathIn(tmp, "hello.ra8app");
    defer std.testing.allocator.free(app);
    const value = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}=.zig-cache/tmp/{s}/hello.elf",
        .{ app, tmp.sub_path },
    );
    defer std.testing.allocator.free(value);
    var out: [card_apps.max_apps]card_apps.Staged = undefined;
    const apps = try card_apps.load(test_io, std.testing.allocator, &.{value}, &out);
    defer card_apps.unload(std.testing.allocator, apps);
    try std.testing.expectEqualStrings("hello.ra8app", apps[0].name);
    try std.testing.expectEqualStrings("hello", apps[0].label);
    try std.testing.expectEqualStrings("module elf", apps[0].elf.?);
}

test "only paired values are read for a debugger" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = sample();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "hello.ra8app", .data = &bytes });
    try tmp.dir.writeFile(test_io, .{ .sub_path = "hello.elf", .data = "module elf" });
    const app = try pathIn(tmp, "hello.ra8app");
    defer std.testing.allocator.free(app);
    const value = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}=.zig-cache/tmp/{s}/hello.elf",
        .{ app, tmp.sub_path },
    );
    defer std.testing.allocator.free(value);
    var out: [card_apps.max_apps]card_apps.Staged = undefined;
    const apps = try card_apps.paired(test_io, std.testing.allocator, &.{ app, value }, &out);
    defer card_apps.unload(std.testing.allocator, apps);
    try std.testing.expectEqual(@as(usize, 1), apps.len);
    try std.testing.expectEqualStrings("hello", apps[0].label);
    try std.testing.expectEqualStrings("module elf", apps[0].elf.?);
}
