//! Bearer token resolution for `ra8_emulator serve` (RA8EMU-1503):
//! prefers `--auth-token-file` (0600 / owner-only DACL), falls back to
//! `RA8_AUTH_TOKEN`, and warns when secrets are passed via `--auth-token` argv.
const builtin = @import("builtin");
const std = @import("std");

const host = @import("ra8_host");

pub const ResolvedAuth = struct {
    token: ?[]const u8 = null,
    owned: ?[]u8 = null,
    allocator: ?std.mem.Allocator = null,
    used_argv_token: bool = false,

    pub fn deinit(self: *ResolvedAuth) void {
        if (self.owned) |buf| {
            std.crypto.secureZero(u8, buf);
            if (self.allocator) |gpa| gpa.free(buf);
        }
        self.owned = null;
        self.token = null;
    }
};

pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv_token: ?[]const u8,
    token_file: ?[]const u8,
) !ResolvedAuth {
    if (token_file) |path| {
        const owned = try host.secret_file.readOwnerOnlyToken(io, allocator, path);
        return .{ .token = owned, .owned = owned, .allocator = allocator };
    }
    if (argv_token) |tok| {
        return .{ .token = tok, .used_argv_token = true };
    }
    if (env.get("RA8_AUTH_TOKEN")) |env_tok| {
        const trimmed = std.mem.trim(u8, env_tok, " \t\r\n");
        if (trimmed.len > 0) return .{ .token = trimmed };
    }
    return .{};
}

test "auth_resolve resolves RA8_AUTH_TOKEN env var and marks argv token deprecated" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("RA8_AUTH_TOKEN", "env-secret-123");

    var from_env = try resolve(std.testing.allocator, std.testing.io, &env, null, null);
    defer from_env.deinit();
    try std.testing.expectEqualStrings("env-secret-123", from_env.token.?);
    try std.testing.expect(!from_env.used_argv_token);

    var from_argv = try resolve(std.testing.allocator, std.testing.io, &env, "cli-secret", null);
    defer from_argv.deinit();
    try std.testing.expectEqualStrings("cli-secret", from_argv.token.?);
    try std.testing.expect(from_argv.used_argv_token);
}

test "auth_resolve loads 0600 --auth-token-file and rejects loose file permissions" {
    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var f = try tmp.dir.createFile(io, "tok", .{ .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "file-secret-xyz\n");
    }
    const good_path = try tmp.dir.realPathFileAlloc(io, "tok", std.testing.allocator);
    defer std.testing.allocator.free(good_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var resolved = try resolve(std.testing.allocator, io, &env, null, good_path);
    defer resolved.deinit();
    try std.testing.expectEqualStrings("file-secret-xyz", resolved.token.?);
    try std.testing.expect(!resolved.used_argv_token);

    {
        var bad = try tmp.dir.createFile(io, "bad", .{ .permissions = .fromMode(0o644) });
        defer bad.close(io);
        try bad.setPermissions(io, .fromMode(0o644));
        try bad.writeStreamingAll(io, "secret\n");
    }
    const bad_path = try tmp.dir.realPathFileAlloc(io, "bad", std.testing.allocator);
    defer std.testing.allocator.free(bad_path);
    try std.testing.expectError(
        error.InsecurePermissions,
        resolve(std.testing.allocator, io, &env, null, bad_path),
    );
}
