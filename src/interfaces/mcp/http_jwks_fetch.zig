//! Bounded-timeout JWKS HTTP/file fetcher used by `http_auth.zig` (`RA8EMU-1618`).
const std = @import("std");

const http_jwt = @import("http_jwt.zig");

pub const max_jwks_bytes: usize = 256 * 1024;
pub const default_fetch_timeout_ms: u32 = 5_000;

pub fn loadFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    now_sec: i64,
    out: *http_jwt.JwksCache,
) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_jwks_bytes));
    defer gpa.free(raw);
    try out.loadJson(gpa, raw, now_sec);
}

pub fn fetchUrl(
    gpa: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    now_sec: i64,
    timeout_ms: u32,
    out: *http_jwt.JwksCache,
) !void {
    const effective_ms = if (timeout_ms == 0) default_fetch_timeout_ms else timeout_ms;
    const Outcome = union(enum) {
        fetch: anyerror![]u8,
        timeout: void,
    };
    var results: [2]Outcome = undefined;
    var sel: std.Io.Select(Outcome) = .init(io, &results);
    defer _ = sel.cancel();

    try sel.concurrent(.fetch, fetchRawTask, .{ gpa, io, url });
    try sel.concurrent(.timeout, sleepTask, .{ io, effective_ms });

    const first = try sel.await();
    switch (first) {
        .timeout => return error.JwksFetchTimeout,
        .fetch => |res| {
            const raw = try res;
            defer gpa.free(raw);
            try out.loadJson(gpa, raw, now_sec);
        },
    }
}

fn sleepTask(io: std.Io, ms: u32) void {
    std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch return;
}

fn fetchRawTask(gpa: std.mem.Allocator, io: std.Io, url: []const u8) anyerror![]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const buf = try gpa.alloc(u8, max_jwks_bytes + 1);
    defer gpa.free(buf);
    var body: std.Io.Writer = .fixed(buf);
    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &body,
    }) catch |err| {
        if (err == error.WriteFailed) return error.JwksTooLarge;
        return err;
    };
    if (res.status != .ok) return error.JwksFetchFailed;
    const written = body.buffered();
    if (written.len > max_jwks_bytes) return error.JwksTooLarge;
    return try gpa.dupe(u8, written);
}

pub const ResourceMetadata = struct {
    resource: []const u8,
    authorization_servers: []const []const u8,
    scopes_supported: []const []const u8 = &.{ "ra8:mcp:read", "ra8:mcp:analyst", "ra8:mcp:debug" },
    bearer_methods_supported: []const []const u8 = &.{"header"},
    jwks_uri: ?[]const u8 = null,
};

pub fn writeProtectedResourceJson(meta: ResourceMetadata, writer: *std.Io.Writer) !void {
    try writer.writeAll("{\"resource\":");
    try writeJsonStr(writer, meta.resource);
    try writer.writeAll(",\"authorization_servers\":");
    try writeJsonStrArr(writer, meta.authorization_servers);
    try writer.writeAll(",\"bearer_methods_supported\":");
    try writeJsonStrArr(writer, meta.bearer_methods_supported);
    if (meta.scopes_supported.len > 0) {
        try writer.writeAll(",\"scopes_supported\":");
        try writeJsonStrArr(writer, meta.scopes_supported);
    }
    if (meta.jwks_uri) |uri| {
        try writer.writeAll(",\"jwks_uri\":");
        try writeJsonStr(writer, uri);
    }
    try writer.writeByte('}');
}

fn writeJsonStrArr(writer: *std.Io.Writer, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeByte(',');
        try writeJsonStr(writer, item);
    }
    try writer.writeByte(']');
}

fn writeJsonStr(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}
