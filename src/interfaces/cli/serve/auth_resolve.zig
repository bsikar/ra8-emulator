//! Bearer token, static `--auth-policy`, and file-backed `--audit-log` resolution
//! for `ra8_emulator serve` (RA8EMU-1503, RA8EMU-1504).
const builtin = @import("builtin");
const std = @import("std");

const host = @import("ra8_host");
const rpc = @import("ra8_rpc");

pub const ResolvedAuth = struct {
    token: ?[]const u8 = null,
    owned: ?[]u8 = null,
    allocator: ?std.mem.Allocator = null,
    policy: ?rpc.auth_policy.PolicyFile = null,
    used_argv_token: bool = false,

    pub fn hasAuth(self: *const ResolvedAuth) bool {
        if (self.policy != null) return true;
        if (self.token) |tok| return tok.len > 0;
        return false;
    }

    pub fn deinit(self: *ResolvedAuth) void {
        if (self.owned) |buf| {
            std.crypto.secureZero(u8, buf);
            if (self.allocator) |gpa| gpa.free(buf);
        }
        self.owned = null;
        self.token = null;
        self.policy = null;
    }
};

pub const ServeAuthInput = struct {
    argv_token: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    policy_file: ?[]const u8 = null,
    needs_auth: bool = false,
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

/// Resolve bearer token or static `--auth-policy` and enforce non-loopback auth.
pub fn resolveForServe(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    input: ServeAuthInput,
) ?ResolvedAuth {
    var out = resolveAny(allocator, io, env, input) catch |err| {
        std.debug.print("serve: cannot load auth config: {s}\n", .{@errorName(err)});
        return null;
    };
    if (out.used_argv_token) {
        std.debug.print("serve: warn: --token leaks in argv; use --auth-token-file or RA8_AUTH_TOKEN\n", .{});
    }
    if (input.needs_auth and !out.hasAuth()) {
        std.debug.print(
            "serve: non-loopback --listen needs --auth-policy, --auth-token-file, or RA8_AUTH_TOKEN\n",
            .{},
        );
        out.deinit();
        return null;
    }
    return out;
}

fn resolveAny(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    input: ServeAuthInput,
) !ResolvedAuth {
    if (input.policy_file) |path| {
        if (input.argv_token != null or input.token_file != null) return error.ConflictingAuthOptions;
        const policy = try rpc.auth_policy.PolicyFile.loadFile(io, allocator, path);
        if (policy.count == 0) return error.EmptyAuthPolicy;
        return .{ .policy = policy };
    }
    return resolve(allocator, io, env, input.argv_token, input.token_file);
}

/// File-backed SHA-256 hash-chained JSONL audit log attached to `served.Context`.
pub const FileAudit = struct {
    io: std.Io,
    file: ?std.Io.File = null,
    log: rpc.audit.Log = .{},

    pub fn open(io: std.Io, path: ?[]const u8, strict: bool) !FileAudit {
        var self: FileAudit = .{ .io = io, .log = .{ .strict = strict } };
        if (path) |p| {
            self.file = try std.Io.Dir.cwd().createFile(io, p, .{ .truncate = false });
        }
        return self;
    }

    pub fn openOrLog(io: std.Io, path: ?[]const u8, strict: bool) ?FileAudit {
        return open(io, path, strict) catch |err| {
            std.debug.print("serve: cannot open audit log: {s}\n", .{@errorName(err)});
            return null;
        };
    }

    pub fn attach(self: *FileAudit, ctx: *rpc.session.server.Context) void {
        if (self.file != null) {
            self.log.sink = .{ .context = self, .writeFn = writeLine };
        }
        if (self.file != null or self.log.strict) {
            ctx.audit_log = &self.log;
        }
    }

    pub fn close(self: *FileAudit) void {
        if (self.file) |*f| {
            f.close(self.io);
            self.file = null;
        }
    }

    fn writeLine(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *FileAudit = @ptrCast(@alignCast(ctx));
        const f = self.file orelse return error.AuditSinkFailed;
        const stat = try f.stat(self.io);
        try f.writePositionalAll(self.io, line, stat.size);
    }
};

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

test "FileAudit attaches file-backed strict audit log to served.Context and verifies chain" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const log_path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, "audit.jsonl" });
    defer std.testing.allocator.free(log_path);

    var fa = try FileAudit.open(io, log_path, true);
    defer fa.close();
    var scratch: [32]u8 = undefined;
    var ctx: rpc.session.server.Context = .{ .scratch = &scratch };
    fa.attach(&ctx);
    try std.testing.expect(ctx.audit_log != null);
    try std.testing.expect(ctx.audit_log.?.strict);
    try ctx.audit_log.?.record(.{
        .ts_ns = 42,
        .principal = "ci",
        .kind = .ci_runner,
        .event = .rpc_ok,
        .method = 0x0106,
        .outcome = "ok",
        .args_bytes = "r0=1",
    });
    fa.close();

    const disk = try tmp.dir.readFileAlloc(io, "audit.jsonl", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(disk);
    try std.testing.expectEqual(@as(usize, 1), try rpc.audit.verifyChain(disk));
}
