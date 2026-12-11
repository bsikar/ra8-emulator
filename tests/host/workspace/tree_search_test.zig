const std = @import("std");

const workspace = @import("ra8").host.workspace;

const io = std.testing.io;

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
    try outside.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "secret" });

    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.createDir(io, "src/nested", .default_dir);
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: dev\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "readme\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/nested/deep.zig", .data = "const d = 1;\n" });

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = out_buf[0..try outside.dir.realPath(io, &out_buf)];
    tmp.dir.symLink(io, out_path, "outside_link", .{ .is_directory = true }) catch |err| {
        if (@import("builtin").os.tag != .windows or err != error.PermissionDenied) return err;
    };

    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var json_buf: [32_768]u8 = undefined;

    const full = try ws.tree(std.testing.allocator, .{
        .flags = workspace.tree_mod.flag_skip_ignored,
    }, &json_buf);
    try std.testing.expect(!full.truncated);
    try std.testing.expect(std.mem.indexOf(u8, full.json, ".git") == null);
    try std.testing.expect(std.mem.indexOf(u8, full.json, "secret.txt") == null);

    const parsed = try std.json.parseFromSlice([]TreeEntryJson, std.testing.allocator, full.json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, full.count), parsed.value.len);
    try std.testing.expectEqualStrings("src", parsed.value[0].path);
    try std.testing.expectEqualStrings("src/nested", parsed.value[1].path);

    const shallow = try ws.tree(std.testing.allocator, .{
        .max_depth = 1,
        .flags = workspace.tree_mod.flag_skip_ignored,
    }, &json_buf);
    try std.testing.expect(std.mem.indexOf(u8, shallow.json, "src/main.zig") == null);

    const capped = try ws.tree(std.testing.allocator, .{
        .max_entries = 2,
        .flags = workspace.tree_mod.flag_skip_ignored,
    }, &json_buf);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqual(@as(u32, 2), capped.count);
}

test "workspace search supports regex, literal, case folding, ignore dirs, binary skip, and caps" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "outside.zig", .data = "const needle_token = 1;\n" });

    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.createDir(io, "node_modules", .default_dir);
    try tmp.dir.createDir(io, "zig-out", .default_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data = "const needle_01 = 1;\nconst other = 2;\nconst NEEDLE_02 = needle_03;\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/binary.elf", .data = "\x7fELF\x00needle_01" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/pkg.js", .data = "needle_01" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-out/out.txt", .data = "needle_01" });

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = out_buf[0..try outside.dir.realPath(io, &out_buf)];
    tmp.dir.symLink(io, out_path, "ext", .{ .is_directory = true }) catch |err| {
        if (@import("builtin").os.tag != .windows or err != error.PermissionDenied) return err;
    };

    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var json_buf: [32_768]u8 = undefined;

    const rx_res = try ws.search(std.testing.allocator, .{
        .query = "needle_\\d+",
        .flags = workspace.search_mod.flag_regex | workspace.search_mod.flag_case_insensitive,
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
        .flags = workspace.search_mod.flag_include_ignored,
    }, &json_buf);
    try std.testing.expectEqual(@as(u32, 3), lit_res.file_count);

    const capped = try ws.search(std.testing.allocator, .{
        .query = "needle",
        .flags = workspace.search_mod.flag_case_insensitive,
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
        ws.search(std.testing.allocator, .{ .query = "(bad", .flags = workspace.search_mod.flag_regex }, &json_buf),
    );
    try std.testing.expectError(
        error.InvalidPath,
        ws.search(std.testing.allocator, .{ .path = "../outside", .query = "needle" }, &json_buf),
    );
}
