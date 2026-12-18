//! Verify complete pinned archive bytes before parsing or materializing files.
const std = @import("std");

const artifacts = @import("artifact.zig");
const digest = @import("digest.zig");
const ownership = @import("ownership.zig");
const tree_mod = @import("tree.zig");

const Tree = tree_mod.Tree;

pub fn verify(io: std.Io, file: std.Io.File, artifact: artifacts.Artifact) !void {
    if ((try file.stat(io)).size != artifact.archive_bytes) return error.ArchiveSizeMismatch;
    if (!std.mem.eql(u8, &try digest.file(io, file, artifact.archive_bytes), artifact.sha256)) {
        return error.ArchiveHashMismatch;
    }
}

pub fn walk(file: std.Io.File, artifact: artifacts.Artifact, tree: *Tree) !void {
    try verify(tree.io, file, artifact);
    var buffer: [65536]u8 = undefined;
    var reader = file.reader(tree.io, &buffer);
    if (std.mem.endsWith(u8, artifact.url, ".zip")) {
        var cd_buffer: [65536]u8 = undefined;
        var cd = file.reader(tree.io, &cd_buffer);
        try zip(&cd, &reader, tree);
    } else {
        var xz_buffer: [65536]u8 = undefined;
        var decompress = try std.compress.xz.Decompress.init(&reader.interface, tree.allocator, &xz_buffer);
        defer decompress.deinit();
        try tar(&decompress.reader, tree);
        var tail: [4096]u8 = undefined;
        while (try decompress.reader.readSliceShort(&tail) != 0) {}
    }
    try tree.finish();
}

const TarSource = struct {
    iterator: *std.tar.Iterator,
    file: std.tar.Iterator.File,

    pub fn writeTo(self: TarSource, writer: *std.Io.Writer) !void {
        try self.iterator.streamRemaining(self.file, writer);
    }
};

fn tar(reader: *std.Io.Reader, tree: *Tree) !void {
    var names: [4096]u8 = undefined;
    var links: [4096]u8 = undefined;
    var iterator = std.tar.Iterator.init(reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    while (try iterator.next()) |entry| {
        if (entry.kind == .sym_link) return error.ArchiveLinkRefused;
        try tree.accept(.{
            .name = entry.name,
            .size = entry.size,
            .mode = entry.mode,
            .kind = if (entry.kind == .file) .file else .directory,
        }, TarSource{ .iterator = &iterator, .file = entry });
    }
}

const ZipSource = struct {
    reader: *std.Io.File.Reader,
    entry: std.zip.Iterator.Entry,

    pub fn writeTo(self: ZipSource, writer: *std.Io.Writer) !void {
        try self.entry.extractTo(self.reader, writer);
    }
};

fn zip(cd: *std.Io.File.Reader, data: *std.Io.File.Reader, tree: *Tree) !void {
    var iterator = try std.zip.Iterator.init(cd);
    var names: [4096]u8 = undefined;
    while (try iterator.next()) |entry| {
        try cd.seekTo(entry.header_zip_offset);
        const header = try cd.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const mode = header.external_file_attributes >> 16;
        const kind = mode & 0o170000;
        if (kind != 0 and kind != 0o100000 and kind != 0o040000) return error.ArchiveLinkRefused;
        if (header.external_file_attributes & 0x400 != 0) return error.ArchiveLinkRefused;
        const name = try entry.getFilename(cd, &names, .{});
        const directory = std.mem.endsWith(u8, name, "/");
        if ((kind == 0o040000 and !directory) or (kind == 0o100000 and directory)) return error.BadArchiveDirectory;
        try tree.accept(.{
            .name = name,
            .size = entry.uncompressed_size,
            .mode = if (mode == 0) 0o644 else mode & 0o777,
            .kind = if (directory) .directory else .file,
        }, ZipSource{ .reader = data, .entry = entry });
    }
}

/// Setup is the only caller. No resolve/build path ever performs HTTP.
pub const download_retry_delays_ms = [_]u32{ 1000, 2000 };

pub const DownloadPolicy = struct {
    mirror_url: ?[]const u8 = null,
    mirror_timeout_seconds: i64 = 90,
    upstream_timeout_seconds: i64 = 180,
    retry_delays_ms: []const u32 = &download_retry_delays_ms,
};

pub fn download(gpa: std.mem.Allocator, io: std.Io, artifact: artifacts.Artifact, destination: std.Io.File) !void {
    return downloadWithPolicy(gpa, io, artifact, destination, .{
        .mirror_url = artifacts.mirrorUrl(artifact.host),
    });
}

fn downloadWithPolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    artifact: artifacts.Artifact,
    destination: std.Io.File,
    policy: DownloadPolicy,
) !void {
    if (policy.mirror_url) |mirror_url| {
        downloadUrlWithRetry(
            gpa,
            io,
            artifact,
            mirror_url,
            destination,
            policy.mirror_timeout_seconds,
            policy.retry_delays_ms,
        ) catch |err| {
            std.log.warn("toolchain mirror download failed ({s}): {s}; falling back to upstream", .{
                mirror_url,
                @errorName(err),
            });
            return downloadUrlWithRetry(
                gpa,
                io,
                artifact,
                artifact.url,
                destination,
                policy.upstream_timeout_seconds,
                policy.retry_delays_ms,
            );
        };
        return;
    }
    return downloadUrlWithRetry(
        gpa,
        io,
        artifact,
        artifact.url,
        destination,
        policy.upstream_timeout_seconds,
        policy.retry_delays_ms,
    );
}

fn mapDownloadError(err: anyerror) anyerror {
    return if (err == error.ArchiveDownloadTransient) error.ArchiveDownloadRefused else err;
}

fn downloadUrlWithRetry(
    gpa: std.mem.Allocator,
    io: std.Io,
    artifact: artifacts.Artifact,
    url: []const u8,
    destination: std.Io.File,
    timeout_seconds: i64,
    retry_delays_ms: []const u32,
) !void {
    for (retry_delays_ms, 0..) |delay_ms, attempt| {
        try destination.setLength(io, 0);
        downloadUrl(gpa, io, artifact, url, destination, timeout_seconds) catch |err| {
            if (!isTransientDownloadError(err)) return mapDownloadError(err);
            std.log.warn("toolchain download attempt {d}/{d} failed ({s}): {s}", .{
                attempt + 1,
                retry_delays_ms.len + 1,
                url,
                @errorName(err),
            });
            try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(delay_ms)), .awake);
            continue;
        };
        return;
    }
    try destination.setLength(io, 0);
    downloadUrl(gpa, io, artifact, url, destination, timeout_seconds) catch |err| {
        return mapDownloadError(err);
    };
}

fn isTransientStatus(status: std.http.Status) bool {
    const code = @backingInt(status);
    return status == .request_timeout or status == .too_many_requests or (code >= 500 and code <= 599);
}

fn isTransientDownloadError(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory,
        error.Canceled,
        error.ArchiveHashMismatch,
        error.ArchiveDownloadRefused,
        error.UriMissingScheme,
        error.InvalidFormat,
        => false,
        else => true,
    };
}

fn downloadUrl(
    gpa: std.mem.Allocator,
    io: std.Io,
    artifact: artifacts.Artifact,
    url: []const u8,
    destination: std.Io.File,
    timeout_seconds: i64,
) !void {
    const Completion = union(enum) { received: anyerror!void, timeout: std.Io.Cancelable!void };
    var results: [2]Completion = undefined;
    var select = std.Io.Select(Completion).init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.received, receive, .{ gpa, io, artifact, url, destination });
    try select.concurrent(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromSeconds(timeout_seconds), .awake });
    switch (try select.await()) {
        .received => |result| try result,
        .timeout => return error.ArchiveDownloadTimeout,
    }
}

fn receive(
    gpa: std.mem.Allocator,
    io: std.Io,
    artifact: artifacts.Artifact,
    url: []const u8,
    destination: std.Io.File,
) !void {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var req = try client.request(.GET, try std.Uri.parse(url), .{ .redirect_behavior = .init(8) });
    defer req.deinit();
    try req.sendBodiless();
    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    if (response.head.status != .ok) {
        return if (isTransientStatus(response.head.status))
            error.ArchiveDownloadTransient
        else
            error.ArchiveDownloadRefused;
    }
    if (response.head.content_length) |expected| {
        if (expected != artifact.archive_bytes) return error.ArchiveSizeMismatch;
    }
    try streamVerifiedBody(gpa, io, &response, artifact, destination);
}

fn streamVerifiedBody(
    gpa: std.mem.Allocator,
    io: std.Io,
    response: *std.http.Client.Response,
    artifact: artifacts.Artifact,
    destination: std.Io.File,
) !void {
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buffer.len != 0) gpa.free(decompress_buffer);
    var transfer_buffer: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    var hasher = digest.Sha.init(.{});
    var chunk: [65536]u8 = undefined;
    var written: u64 = 0;
    while (true) {
        const count = reader.readSliceShort(&chunk) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr().?,
        };
        if (count == 0) break;
        if (written + count > artifact.archive_bytes) return error.ArchiveSizeMismatch;
        const part = chunk[0..count];
        try destination.writePositionalAll(io, part, written);
        hasher.update(part);
        written += count;
    }
    if (written != artifact.archive_bytes) return error.ArchiveSizeMismatch;
    var actual: [32]u8 = undefined;
    hasher.final(&actual);
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(actual, .lower), artifact.sha256)) {
        return error.ArchiveHashMismatch;
    }
    try destination.sync(io);
}

// --- tests ---

const archive = @This();
const test_artifact = artifacts;

const ZipEntry = struct {
    name: []const u8,
    data: []const u8,
    attrs: u32 = 0o100644 << 16,
};

fn writeInt(list: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try list.appendSlice(allocator, &bytes);
}

fn buildZip(allocator: std.mem.Allocator, items: []const ZipEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cd: std.ArrayList(u8) = .empty;
    defer cd.deinit(allocator);
    for (items) |item| {
        const offset: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(item.data);
        const size: u32 = @intCast(item.data.len);
        const name_len: u16 = @intCast(item.name.len);
        try out.appendSlice(allocator, &.{ 'P', 'K', 3, 4 });
        for ([_]u16{ 20, 0, 0, 0, 0 }) |field| {
            try writeInt(&out, allocator, u16, field);
        }
        for ([_]u32{ crc, size, size }) |field| {
            try writeInt(&out, allocator, u32, field);
        }
        try writeInt(&out, allocator, u16, name_len);
        try writeInt(&out, allocator, u16, 0);
        try out.appendSlice(allocator, item.name);
        try out.appendSlice(allocator, item.data);
        try cd.appendSlice(allocator, &.{ 'P', 'K', 1, 2 });
        for ([_]u16{ 0x031e, 20, 0, 0, 0, 0 }) |field| {
            try writeInt(&cd, allocator, u16, field);
        }
        for ([_]u32{ crc, size, size }) |field| {
            try writeInt(&cd, allocator, u32, field);
        }
        for ([_]u16{ name_len, 0, 0, 0, 0 }) |field| {
            try writeInt(&cd, allocator, u16, field);
        }
        try writeInt(&cd, allocator, u32, item.attrs);
        try writeInt(&cd, allocator, u32, offset);
        try cd.appendSlice(allocator, item.name);
    }
    const cd_offset: u32 = @intCast(out.items.len);
    const cd_size: u32 = @intCast(cd.items.len);
    try out.appendSlice(allocator, cd.items);
    try out.appendSlice(allocator, &.{ 'P', 'K', 5, 6 });
    for ([_]u16{ 0, 0, @intCast(items.len), @intCast(items.len) }) |field| {
        try writeInt(&out, allocator, u16, field);
    }
    try writeInt(&out, allocator, u32, cd_size);
    try writeInt(&out, allocator, u32, cd_offset);
    try writeInt(&out, allocator, u16, 0);
    return out.toOwnedSlice(allocator);
}

test "zip walk handles stored entries past reader buffer boundaries and admits installed tree" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const large = try allocator.alloc(u8, 70_000);
    defer allocator.free(large);
    @memset(large, 'Z');
    const small = "stored entry past 64KiB buffer boundary so streamMode uses positional_simple\n";
    const bytes = try buildZip(allocator, &.{
        .{ .name = "zig-test/large.bin", .data = large },
        .{ .name = "zig-test/sub/", .data = "", .attrs = 0o040755 << 16 },
        .{ .name = "zig-test/sub/small.bin", .data = small },
        .{ .name = "zig-test/sibling.txt", .data = "back to parent\n" },
    });
    defer allocator.free(bytes);
    const hash = digest.bytes(bytes);
    const target_artifact: test_artifact.Artifact = .{
        .host = "x86_64-windows",
        .url = "https://example.invalid/zig-test.zip",
        .sha256 = &hash,
        .archive_bytes = bytes.len,
        .executable = "zig-test/zig.exe",
    };

    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try ownership.makePrivate(io, temp.dir);
    try temp.dir.writeFile(io, .{ .sub_path = ".archive", .data = bytes });
    const file = try temp.dir.openFile(io, ".archive", .{ .follow_symlinks = false });
    defer file.close(io);

    var install_tree = tree_mod.Tree.init(allocator, io, temp.dir, true, "zig-test");
    defer install_tree.deinit();
    try archive.walk(file, target_artifact, &install_tree);
    var verify_tree = tree_mod.Tree.init(allocator, io, temp.dir, false, "zig-test");
    defer verify_tree.deinit();
    try archive.walk(file, target_artifact, &verify_tree);
    try std.testing.expectEqualStrings(install_tree.manifest.items, verify_tree.manifest.items);
}

test "archive verify and walk reject tampered bytes symlinks reparse attributes and mismatched directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const clean = try buildZip(allocator, &.{.{ .name = "zig-test/file.txt", .data = "ok" }});
    defer allocator.free(clean);
    const clean_hash = digest.bytes(clean);
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try ownership.makePrivate(io, temp.dir);
    try temp.dir.writeFile(io, .{ .sub_path = ".archive", .data = clean });
    const file = try temp.dir.openFile(io, ".archive", .{ .follow_symlinks = false });
    defer file.close(io);
    try std.testing.expectError(error.ArchiveSizeMismatch, archive.verify(io, file, .{
        .host = "x86_64-windows",
        .url = "https://example.invalid/zig-test.zip",
        .sha256 = &clean_hash,
        .archive_bytes = clean.len + 1,
        .executable = "zig-test/zig.exe",
    }));
    const bad_hash: [64]u8 = @splat('0');
    try std.testing.expectError(error.ArchiveHashMismatch, archive.verify(io, file, .{
        .host = "x86_64-windows",
        .url = "https://example.invalid/zig-test.zip",
        .sha256 = &bad_hash,
        .archive_bytes = clean.len,
        .executable = "zig-test/zig.exe",
    }));

    for ([_]struct { name: []const u8, attrs: u32, err: anyerror }{
        .{ .name = "zig-test/link", .attrs = 0o120777 << 16, .err = error.ArchiveLinkRefused },
        .{ .name = "zig-test/reparse", .attrs = (0o100644 << 16) | 0x400, .err = error.ArchiveLinkRefused },
        .{ .name = "zig-test/bad-dir/", .attrs = 0o100644 << 16, .err = error.BadArchiveDirectory },
        .{ .name = "zig-test/bad-file", .attrs = 0o040755 << 16, .err = error.BadArchiveDirectory },
    }, 0..) |case, idx| {
        const bad = try buildZip(allocator, &.{.{ .name = case.name, .data = "", .attrs = case.attrs }});
        defer allocator.free(bad);
        const bad_digest = digest.bytes(bad);
        var name_buf: [16]u8 = undefined;
        const zip_name = try std.fmt.bufPrint(&name_buf, "bad-{d}.zip", .{idx});
        try temp.dir.writeFile(io, .{ .sub_path = zip_name, .data = bad });
        const bad_file = try temp.dir.openFile(io, zip_name, .{ .follow_symlinks = false });
        defer bad_file.close(io);
        var tree = tree_mod.Tree.init(allocator, io, temp.dir, false, "zig-test");
        defer tree.deinit();
        try std.testing.expectError(case.err, archive.walk(bad_file, .{
            .host = "x86_64-windows",
            .url = "https://example.invalid/zig-test.zip",
            .sha256 = &bad_digest,
            .archive_bytes = bad.len,
            .executable = "zig-test/zig.exe",
        }, &tree));
    }
}

const MockServer = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    responses: []const []const u8,
    served: std.atomic.Value(usize) = .init(0),
    thread: ?std.Thread = null,

    fn start(io: std.Io, responses: []const []const u8) !MockServer {
        const listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
        return .{ .io = io, .listener = listener, .responses = responses };
    }

    fn spawn(self: *MockServer) !void {
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    fn deinit(self: *MockServer) void {
        if (self.thread) |t| t.join();
        self.listener.deinit(self.io);
    }

    fn url(self: *const MockServer, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{
            self.listener.socket.address.getPort(),
            path,
        });
    }

    fn serveLoop(self: *MockServer) void {
        for (self.responses) |raw| {
            var stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            var in_buf: [2048]u8 = undefined;
            var out_buf: [2048]u8 = undefined;
            var r = stream.reader(self.io, &in_buf);
            var w = stream.writer(self.io, &out_buf);
            var http_srv = std.http.Server.init(&r.interface, &w.interface);
            _ = http_srv.receiveHead() catch |err| {
                std.log.debug("mock server head: {s}", .{@errorName(err)});
                return;
            };
            w.interface.writeAll(raw) catch return;
            w.interface.flush() catch return;
            _ = self.served.fetchAdd(1, .seq_cst);
        }
    }
};

fn buildHttpResponse(
    allocator: std.mem.Allocator,
    status_line: []const u8,
    headers: []const u8,
    body: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n{s}\r\n{s}", .{
        status_line,
        body.len,
        headers,
        body,
    });
}

test "archive download retries transient 503 and follows redirects with streaming verification" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const payload = try buildZip(allocator, &.{.{ .name = "zig-test/ok.txt", .data = "verified-download" }});
    defer allocator.free(payload);
    const hash = digest.bytes(payload);

    const r503 = try buildHttpResponse(allocator, "503 Service Unavailable", "", "busy");
    defer allocator.free(r503);
    const r302 = try buildHttpResponse(allocator, "302 Found", "Location: /final.zip\r\n", "");
    defer allocator.free(r302);
    const r200 = try buildHttpResponse(allocator, "200 OK", "", payload);
    defer allocator.free(r200);

    var server = try MockServer.start(io, &.{ r503, r302, r200 });
    try server.spawn();
    defer server.deinit();

    const url = try server.url(allocator, "/start.zip");
    defer allocator.free(url);
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const out = try temp.dir.createFile(io, ".archive", .{ .read = true, .truncate = true });
    defer out.close(io);

    const target_artifact: test_artifact.Artifact = .{
        .host = "x86_64-windows",
        .url = url,
        .sha256 = &hash,
        .archive_bytes = payload.len,
        .executable = "zig-test/zig.exe",
    };
    try archive.downloadWithPolicy(allocator, io, target_artifact, out, .{
        .retry_delays_ms = &.{ 5, 5 },
    });
    try archive.verify(io, out, target_artifact);
    try std.testing.expectEqual(@as(usize, 3), server.served.load(.seq_cst));
}

test "archive download falls back from failing mirror to upstream and rejects 404 or bad hash" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const payload = try buildZip(allocator, &.{.{ .name = "zig-test/ok.txt", .data = "upstream-ok" }});
    defer allocator.free(payload);
    const hash = digest.bytes(payload);

    const r404 = try buildHttpResponse(allocator, "404 Not Found", "", "missing");
    defer allocator.free(r404);
    const r200 = try buildHttpResponse(allocator, "200 OK", "", payload);
    defer allocator.free(r200);

    var mirror = try MockServer.start(io, &.{r404});
    try mirror.spawn();
    defer mirror.deinit();
    var upstream = try MockServer.start(io, &.{r200});
    try upstream.spawn();
    defer upstream.deinit();

    const mirror_url = try mirror.url(allocator, "/mirror.zip");
    defer allocator.free(mirror_url);
    const upstream_url = try upstream.url(allocator, "/upstream.zip");
    defer allocator.free(upstream_url);

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const out = try temp.dir.createFile(io, ".archive", .{ .read = true, .truncate = true });
    defer out.close(io);

    const target_artifact: test_artifact.Artifact = .{
        .host = "x86_64-windows",
        .url = upstream_url,
        .sha256 = &hash,
        .archive_bytes = payload.len,
        .executable = "zig-test/zig.exe",
    };
    try archive.downloadWithPolicy(allocator, io, target_artifact, out, .{
        .mirror_url = mirror_url,
        .retry_delays_ms = &.{ 5, 5 },
    });
    try archive.verify(io, out, target_artifact);
    try std.testing.expectEqual(@as(usize, 1), mirror.served.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), upstream.served.load(.seq_cst));

    const bad_body = try allocator.dupe(u8, payload);
    defer allocator.free(bad_body);
    bad_body[0] ^= 0xff;
    const r200_bad = try buildHttpResponse(allocator, "200 OK", "", bad_body);
    defer allocator.free(r200_bad);

    var bad_server = try MockServer.start(io, &.{ r404, r200_bad });
    try bad_server.spawn();
    defer bad_server.deinit();
    const bad_url = try bad_server.url(allocator, "/bad.zip");
    defer allocator.free(bad_url);
    const bad_artifact: test_artifact.Artifact = .{
        .host = "x86_64-windows",
        .url = bad_url,
        .sha256 = &hash,
        .archive_bytes = payload.len,
        .executable = "zig-test/zig.exe",
    };
    try std.testing.expectError(
        error.ArchiveDownloadRefused,
        archive.downloadWithPolicy(allocator, io, bad_artifact, out, .{
            .retry_delays_ms = &.{ 5, 5 },
        }),
    );
    try std.testing.expectError(
        error.ArchiveHashMismatch,
        archive.downloadWithPolicy(allocator, io, bad_artifact, out, .{
            .retry_delays_ms = &.{ 5, 5 },
        }),
    );
    try std.testing.expectEqual(@as(usize, 2), bad_server.served.load(.seq_cst));
}
