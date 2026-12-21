//! Provenance for frozen roots. Hash actual source bytes, including dirty
//! edits, rather than assigning an independent model version number.
const builtin = @import("builtin");

const std = @import("std");

pub fn options(b: *std.Build) *std.Build.Step.Options {
    // Git refs and dirty sources can change without a build-script change.
    b.graph.poisonCache();
    const opts = b.addOptions();
    var commit: [20]u8 = @splat(0);
    switch (b.runFallible(
        &.{
            "git",                                                   "-C",
            b.root.joinString(b.allocator, ".") catch @panic("OOM"), "rev-parse",
            "HEAD",
        },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |out| {
            const text = std.mem.trim(u8, out, "\r\n ");
            if (text.len == 40) _ = std.fmt.hexToBytes(&commit, text) catch @panic("invalid git commit");
        },
        else => {},
    }
    opts.addOption([20]u8, "commit", commit);
    opts.addOption([]const u8, "model", fingerprint(b) catch @panic("cannot fingerprint history model"));
    return opts;
}

fn fingerprint(b: *std.Build) ![]const u8 {
    const io = b.graph.io;
    const gpa = b.allocator;
    const dir = try b.root.openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (isIgnored(entry.path)) continue;
        const path = try tmp.dupe(u8, entry.path);
        // Normalize before sorting too: separators otherwise change the
        // relative order of a directory and a similarly named file.
        for (path) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        try names.append(tmp, path);
    }
    std.mem.sort([]const u8, names.items, {}, less);
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(builtin.zig_version_string);
    const read_limit: std.Io.Limit = .limited(64 * 1024 * 1024);
    for (names.items) |path| {
        var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer file_arena.deinit();
        const bytes = try dir.readFileAlloc(io, path, file_arena.allocator(), read_limit);
        hash.update(path);
        hash.update(&.{0});
        hash.update(bytes);
        hash.update(&.{0});
    }
    const root_files = [_][]const u8{
        "build.zig",
        "build_tests.zig",
        "build.zig.zon",
        "tools/history_build.zig",
        "tools/modules_build.zig",
    };
    for (root_files) |path| {
        var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer file_arena.deinit();
        const joined = try b.root.joinString(tmp, path);
        hash.update(try std.Io.Dir.cwd().readFileAlloc(io, joined, file_arena.allocator(), read_limit));
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return gpa.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn isIgnored(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "node_modules") or
            std.mem.eql(u8, part, ".angular") or
            std.mem.eql(u8, part, "dist") or
            std.mem.eql(u8, part, "zig-out") or
            std.mem.eql(u8, part, "zig-pkg")) return true;
    }
    return false;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
