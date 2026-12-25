//! Host filesystem I/O for `ra8_emulator fuzz` (ADR 0004 D20).
//!
//! Reads seed corpora and optional dictionary/ELF files, and persists newly
//! discovered corpus inputs plus deduplicated crash payloads and `.ra8trace`
//! reproducer artifacts. All host I/O stays confined to `src/interfaces/cli/`.
const builtin = @import("builtin");
const std = @import("std");

const fuzz = @import("ra8_session").fuzz;

pub const max_seed_bytes: usize = 64 * 1024;
pub const max_corpus_files: usize = 4096;
pub const max_dict_bytes: usize = 1024 * 1024;
pub const max_elf_bytes: usize = 64 * 1024 * 1024;

pub const SeedList = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn deinit(self: *SeedList) void {
        for (self.items.items) |buf| {
            self.allocator.free(buf);
        }
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn slices(self: *const SeedList, allocator: std.mem.Allocator) ![]const []const u8 {
        const out = try allocator.alloc([]const u8, self.items.items.len);
        for (self.items.items, 0..) |buf, i| {
            out[i] = buf;
        }
        return out;
    }
};

/// Load all regular files in `dir_path` (creating the directory if missing).
pub fn loadCorpusDir(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) !SeedList {
    var list: SeedList = .{ .allocator = allocator };
    errdefer list.deinit();

    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (list.items.items.len >= max_corpus_files) break;
        if (entry.kind != .file) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const data = readRegularFileBounded(allocator, io, dir, entry.name, max_seed_bytes) catch continue;
        if (data.len == 0) {
            allocator.free(data);
            continue;
        }
        try list.items.append(allocator, data);
    }
    return list;
}

/// Write a newly discovered corpus item to `<dir_path>/id_<seq>.bin`.
pub fn saveCorpusEntry(io: std.Io, dir_path: []const u8, seq: u64, data: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    var name_buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "id_{d:0>6}.bin", .{seq}) catch return;
    try writeFileBytes(io, dir, name, data);
}

/// Write a deduplicated crash input and its `.ra8trace` reproducer into `dir_path`.
pub fn saveCrashArtifact(io: std.Io, dir_path: []const u8, crash: *const fuzz.engine.CrashArtifact) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    var bin_name_buf: [80]u8 = undefined;
    const bin_name = std.fmt.bufPrint(
        &bin_name_buf,
        "crash_{x:0>16}.bin",
        .{crash.signature},
    ) catch return;
    try writeFileBytes(io, dir, bin_name, crash.minimized_input);

    var trace_name_buf: [80]u8 = undefined;
    const trace_name = std.fmt.bufPrint(
        &trace_name_buf,
        "crash_{x:0>16}.ra8trace",
        .{crash.signature},
    ) catch return;
    try writeFileBytes(io, dir, trace_name, crash.trace_bytes);
}

pub fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(limit));
}

fn readRegularFileBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    limit: usize,
) ![]u8 {
    var file = try dir.openFile(io, name, .{ .mode = .read_only, .follow_symlinks = false });
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file or st.size > limit) return error.FileTooBig;
    const out = try allocator.alloc(u8, @intCast(st.size));
    errdefer allocator.free(out);
    var offset: usize = 0;
    while (offset < out.len) {
        const n = try file.readPositional(io, &.{out[offset..]}, offset);
        if (n == 0) return error.UnexpectedEof;
        offset += n;
    }
    return out;
}

fn writeFileBytes(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    const file = try dir.createFile(io, name, .{ .truncate = true });
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    try w.interface.writeAll(data);
    try w.interface.flush();
}

test "io_store saves and reloads corpus and crash .ra8trace files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [256]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/fuzz_io_test", .{tmp.sub_path});
    try saveCorpusEntry(io, dir_path, 1, "seed-one");

    var seeds = try loadCorpusDir(allocator, io, dir_path);
    defer seeds.deinit();
    try std.testing.expectEqual(@as(usize, 1), seeds.items.items.len);
    try std.testing.expectEqualStrings("seed-one", seeds.items.items[0]);

    const trace_bytes = try fuzz.trace.encode(allocator, .{
        .signature = 0xCAFE_BABE,
        .input = "RA8!",
    });
    defer allocator.free(trace_bytes);

    try saveCrashArtifact(io, dir_path, &.{
        .info = .{ .kind = .hard_fault, .pc = 0x100, .lr = 0x80, .sp = 0x2200_1000 },
        .signature = 0xCAFE_BABE,
        .minimized_input = "RA8!",
        .trace_bytes = trace_bytes,
    });

    var trace_path_buf: [320]u8 = undefined;
    const trace_path = try std.fmt.bufPrint(&trace_path_buf, "{s}/crash_00000000cafebabe.ra8trace", .{dir_path});
    const read_back = try readFile(allocator, io, trace_path, 4096);
    defer allocator.free(read_back);
    var dec = try fuzz.trace.decode(allocator, read_back);
    defer dec.deinit();
    try std.testing.expectEqualStrings("RA8!", dec.repro.input);
}

test "loadCorpusDir skips symlinks without following them" {
    if (builtin.os.tag == .windows) return;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "outside.bin", .data = "secret-outside" });
    try tmp.dir.createDir(io, "corpus", .default_dir);
    var cdir = try tmp.dir.openDir(io, "corpus", .{});
    defer cdir.close(io);
    try cdir.writeFile(io, .{ .sub_path = "good.bin", .data = "ok-seed" });
    try cdir.symLink(io, "../outside.bin", "evil.bin", .{});

    const corpus_path = try tmp.dir.realPathFileAlloc(io, "corpus", allocator);
    defer allocator.free(corpus_path);
    var seeds = try loadCorpusDir(allocator, io, corpus_path);
    defer seeds.deinit();
    try std.testing.expectEqual(@as(usize, 1), seeds.items.items.len);
    try std.testing.expectEqualStrings("ok-seed", seeds.items.items[0]);
}
