//! Verify complete pinned archive bytes before parsing or materializing files.
const std = @import("std");

const artifacts = @import("artifact.zig");
const digest = @import("digest.zig");
const Tree = @import("tree.zig").Tree;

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

pub fn downloadWithPolicy(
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
