//! Mode 3 Hosted Streamable HTTP OAuth 2.1 / JWKS / policy authentication
//! and RFC 9728 Protected Resource Metadata (`RA8EMU-1509`).
const http_jwt = @import("http_jwt.zig");
const policy = @import("policy.zig");
const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const well_known_path: []const u8 = "/.well-known/oauth-protected-resource";
pub const max_jwks_bytes: usize = 256 * 1024;
const jwks_refresh_cooldown_sec: i64 = 30;

pub const ResourceMetadata = struct {
    resource: []const u8,
    authorization_servers: []const []const u8,
    scopes_supported: []const []const u8 = &.{ "ra8:mcp:read", "ra8:mcp:analyst", "ra8:mcp:debug" },
    bearer_methods_supported: []const []const u8 = &.{"header"},
    jwks_uri: ?[]const u8 = null,
};

pub const AuthConfig = struct {
    static_token: ?[]const u8 = null,
    auth_policy_path: ?[]const u8 = null,
    jwks_file: ?[]const u8 = null,
    jwks_url: ?[]const u8 = null,
    issuer: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    public_url: ?[]const u8 = null,
    read_only: bool = false,
    default_caps: policy.Cap = policy.presets.mcp_analyst,

    pub fn isAuthConfigured(self: AuthConfig) bool {
        return (self.static_token != null and self.static_token.?.len > 0) or
            self.auth_policy_path != null or
            self.jwks_file != null or
            self.jwks_url != null;
    }
};

pub const AuthenticatedPrincipal = struct {
    sub: []u8,
    caps: policy.Cap,

    pub fn deinit(self: *AuthenticatedPrincipal, gpa: std.mem.Allocator) void {
        gpa.free(self.sub);
    }
};

pub const AuthOutcome = union(enum) {
    ok: AuthenticatedPrincipal,
    unauthorized: []const u8,
    forbidden: []const u8,
};

const PolicyToken = struct {
    principal: []u8,
    sha256: [32]u8,
    caps: policy.Cap,
};

pub const Authenticator = struct {
    gpa: std.mem.Allocator,
    config: AuthConfig,
    mutex: std.Io.Mutex = .init,
    jwks: http_jwt.JwksCache = .{},
    last_refresh_sec: ?i64 = null,
    refreshing: bool = false,
    policy_tokens: std.ArrayList(PolicyToken) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: AuthConfig) !Authenticator {
        var self: Authenticator = .{ .gpa = gpa, .config = config };
        errdefer self.deinit();

        if (config.auth_policy_path) |path| try self.loadPolicyFile(io, path);
        const now_sec = currentEpochSec(io);
        if (config.jwks_file) |path| try self.loadJwksFile(io, path, now_sec) else if (config.jwks_url) |url| {
            self.fetchJwksUrl(io, url, now_sec) catch |err| {
                std.log.warn("mcp-http: initial JWKS fetch deferred ({s})", .{@errorName(err)});
            };
        }
        return self;
    }

    pub fn deinit(self: *Authenticator) void {
        for (self.policy_tokens.items) |pt| {
            self.gpa.free(pt.principal);
        }
        self.policy_tokens.deinit(self.gpa);
    }
    pub fn isAuthConfigured(self: *const Authenticator) bool {
        return self.config.isAuthConfigured();
    }

    pub fn authenticate(self: *Authenticator, gpa: std.mem.Allocator, io: std.Io, auth_hdr: ?[]const u8) !AuthOutcome {
        if (!self.config.isAuthConfigured()) {
            const caps = attenuateCaps(self.config.default_caps, self.config.read_only);
            return .{ .ok = .{ .sub = try gpa.dupe(u8, "loopback-local"), .caps = caps } };
        }
        const bearer = extractBearer(auth_hdr) orelse {
            return .{ .unauthorized = "missing or malformed Authorization Bearer token" };
        };
        if (self.checkStaticToken(bearer)) |ok_sub| {
            const caps = attenuateCaps(self.config.default_caps, self.config.read_only);
            return .{ .ok = .{ .sub = try gpa.dupe(u8, ok_sub), .caps = caps } };
        }
        if (self.checkPolicyTokens(bearer)) |matched| {
            const caps = attenuateCaps(matched.caps, self.config.read_only);
            return .{ .ok = .{ .sub = try gpa.dupe(u8, matched.principal), .caps = caps } };
        }
        return try self.authenticateJwt(gpa, io, bearer);
    }

    fn checkStaticToken(self: *const Authenticator, bearer: []const u8) ?[]const u8 {
        const expected = self.config.static_token orelse return null;
        return if (expected.len > 0 and http_jwt.ctSliceEql(bearer, expected)) "static-token" else null;
    }
    fn checkPolicyTokens(self: *const Authenticator, bearer: []const u8) ?*const PolicyToken {
        if (self.policy_tokens.items.len == 0) return null;
        var digest: [32]u8 = undefined;
        Sha256.hash(bearer, &digest, .{});
        for (self.policy_tokens.items) |*pt| {
            if (http_jwt.ctSliceEql(&digest, &pt.sha256)) return pt;
        }
        return null;
    }

    fn authenticateJwt(self: *Authenticator, gpa: std.mem.Allocator, io: std.Io, bearer: []const u8) !AuthOutcome {
        if (self.config.jwks_file == null and self.config.jwks_url == null) {
            return .{ .unauthorized = "invalid bearer token" };
        }
        const now_sec = currentEpochSec(io);
        const expired = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            break :blk self.jwks.isExpired(now_sec);
        };
        if (expired) _ = self.refreshJwksUnlocked(io, now_sec, true);
        var claims = self.verifyWithLock(gpa, io, bearer, now_sec) catch |err| {
            if (err == error.UnknownKid and self.config.jwks_url != null and
                self.refreshJwksUnlocked(io, now_sec, false))
            {
                var retry = self.verifyWithLock(gpa, io, bearer, now_sec) catch {
                    return .{ .unauthorized = "invalid or expired JWT" };
                };
                defer retry.deinit(gpa);
                return try claimsToOutcome(gpa, &retry, self.config);
            }
            return .{ .unauthorized = "invalid or expired JWT" };
        };
        defer claims.deinit(gpa);
        return try claimsToOutcome(gpa, &claims, self.config);
    }

    fn verifyWithLock(
        self: *Authenticator,
        gpa: std.mem.Allocator,
        io: std.Io,
        bearer: []const u8,
        now: i64,
    ) !http_jwt.VerifiedClaims {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const pol: http_jwt.JwtPolicy = .{ .issuer = self.config.issuer, .audience = self.config.audience };
        return http_jwt.verifyJwt(gpa, bearer, &self.jwks, pol, now);
    }

    fn beginRefresh(self: *Authenticator, io: std.Io, now_sec: i64, force: bool) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.refreshing) return false;
        if (!force) if (self.last_refresh_sec) |last| {
            if (@as(i128, now_sec) - @as(i128, last) < jwks_refresh_cooldown_sec) return false;
        };
        self.refreshing = true;
        self.last_refresh_sec = now_sec;
        return true;
    }

    fn refreshJwksUnlocked(self: *Authenticator, io: std.Io, now_sec: i64, force: bool) bool {
        if (!self.beginRefresh(io, now_sec, force)) return false;
        defer {
            self.mutex.lockUncancelable(io);
            self.refreshing = false;
            self.mutex.unlock(io);
        }
        const res = if (self.config.jwks_file) |path|
            self.loadJwksFile(io, path, now_sec)
        else if (self.config.jwks_url) |url|
            self.fetchJwksUrl(io, url, now_sec)
        else
            return false;
        res catch |err| {
            std.log.warn("mcp-http: jwks refresh failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    fn installJwks(self: *Authenticator, io: std.Io, fresh: http_jwt.JwksCache) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var next = fresh;
        next.rotations = self.jwks.rotations + 1;
        self.jwks = next;
    }

    fn loadJwksFile(self: *Authenticator, io: std.Io, path: []const u8, now_sec: i64) !void {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(max_jwks_bytes));
        defer self.gpa.free(raw);
        var fresh: http_jwt.JwksCache = .{};
        try fresh.loadJson(self.gpa, raw, now_sec);
        self.installJwks(io, fresh);
    }

    fn fetchJwksUrl(self: *Authenticator, io: std.Io, url: []const u8, now_sec: i64) !void {
        var client: std.http.Client = .{ .allocator = self.gpa, .io = io };
        defer client.deinit();
        const buf = try self.gpa.alloc(u8, max_jwks_bytes + 1);
        defer self.gpa.free(buf);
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
        var fresh: http_jwt.JwksCache = .{};
        try fresh.loadJson(self.gpa, written, now_sec);
        self.installJwks(io, fresh);
    }

    fn loadPolicyFile(self: *Authenticator, io: std.Io, path: []const u8) !void {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(256 * 1024));
        defer self.gpa.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidAuthPolicy;
        const tokens_val = parsed.value.object.get("tokens") orelse return error.InvalidAuthPolicy;
        if (tokens_val != .array) return error.InvalidAuthPolicy;
        for (tokens_val.array.items) |item| {
            try self.appendPolicyItem(item);
        }
        if (self.policy_tokens.items.len == 0) return error.EmptyAuthPolicy;
    }

    fn appendPolicyItem(self: *Authenticator, item: std.json.Value) !void {
        if (item != .object) return error.InvalidAuthPolicy;
        const obj = item.object;
        const principal_v = obj.get("principal") orelse return error.InvalidAuthPolicy;
        const hash_v = obj.get("sha256") orelse return error.InvalidAuthPolicy;
        if (principal_v != .string or hash_v != .string or hash_v.string.len != 64) return error.InvalidAuthPolicy;
        var digest: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, hash_v.string) catch return error.InvalidAuthPolicy;
        const role = if (obj.get("role")) |rv| (if (rv == .string) rv.string else "mcp_analyst") else "mcp_analyst";
        const caps = capsFromRoleOrScope(role, self.config.default_caps, self.config.read_only);
        try self.policy_tokens.append(self.gpa, .{
            .principal = try self.gpa.dupe(u8, principal_v.string),
            .sha256 = digest,
            .caps = caps,
        });
    }

    pub fn buildMetadataJson(self: *const Authenticator, gpa: std.mem.Allocator, host: []const u8) ![]u8 {
        const res = if (self.config.public_url) |u|
            try gpa.dupe(u8, u)
        else
            try std.fmt.allocPrint(gpa, "http://{s}/mcp", .{host});
        defer gpa.free(res);
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try writeProtectedResourceJson(.{
            .resource = res,
            .authorization_servers = if (self.config.issuer) |iss| &.{iss} else &.{},
            .jwks_uri = self.config.jwks_url,
        }, &out.writer);
        return try out.toOwnedSlice();
    }

    pub fn formatWwwAuth(self: *const Authenticator, buf: []u8, fallback_host: []const u8) ![]const u8 {
        var meta_buf: [512]u8 = undefined;
        const meta_url = try buildMetadataUrl(&meta_buf, self.config.public_url, fallback_host);
        return std.fmt.bufPrint(buf, "Bearer realm=\"ra8-mcp\", resource_metadata=\"{s}\"", .{meta_url});
    }
};

fn buildMetadataUrl(buf: []u8, public_url: ?[]const u8, fallback_host: []const u8) ![]const u8 {
    if (public_url) |u| {
        const trimmed = std.mem.trimEnd(u8, u, "/");
        if (std.mem.endsWith(u8, trimmed, "/mcp")) {
            return std.fmt.bufPrint(buf, "{s}{s}", .{ trimmed[0 .. trimmed.len - 4], well_known_path });
        }
        return std.fmt.bufPrint(buf, "{s}{s}", .{ trimmed, well_known_path });
    }
    return std.fmt.bufPrint(buf, "http://{s}{s}", .{ fallback_host, well_known_path });
}

fn claimsToOutcome(gpa: std.mem.Allocator, claims: *const http_jwt.VerifiedClaims, config: AuthConfig) !AuthOutcome {
    const caps = capsFromRoleOrScope(claims.scope, config.default_caps, config.read_only);
    if (caps.bits() == 0) return .{ .forbidden = "JWT lacks required ra8:mcp scope" };
    return .{ .ok = .{ .sub = try gpa.dupe(u8, claims.sub), .caps = caps } };
}

pub fn capsFromRoleOrScope(text: []const u8, fallback: policy.Cap, read_only: bool) policy.Cap {
    const trimmed = std.mem.trim(u8, text, " ,\t");
    if (trimmed.len == 0) return attenuateCaps(fallback, read_only);
    var accum: u64 = 0;
    var it = std.mem.tokenizeAny(u8, trimmed, " ,\t");
    while (it.next()) |tok| {
        if (tokenToCap(tok)) |c| accum |= @as(u64, @bitCast(c));
    }
    return attenuateCaps(@bitCast(accum), read_only);
}

fn tokenToCap(tok: []const u8) ?policy.Cap {
    const eql = std.mem.eql;
    if (eql(u8, tok, "ra8:mcp:read") or eql(u8, tok, "mcp_observer")) return policy.presets.mcp_observer;
    if (eql(u8, tok, "ra8:mcp:analyst") or eql(u8, tok, "mcp_analyst")) return policy.presets.mcp_analyst;
    if (eql(u8, tok, "ra8:mcp:debug") or eql(u8, tok, "ra8:mcp:sandbox") or
        eql(u8, tok, "mcp_sandbox")) return policy.presets.mcp_sandbox;
    return null;
}

pub fn attenuateCaps(caps: policy.Cap, read_only: bool) policy.Cap {
    var effective = policy.Cap.intersect(caps, policy.mcp_hard_ceiling);
    if (read_only) effective = policy.Cap.intersect(effective, policy.presets.mcp_observer);
    return effective;
}

pub fn extractBearer(header: ?[]const u8) ?[]const u8 {
    const h = header orelse return null;
    if (h.len <= 7) return null;
    if (!std.ascii.eqlIgnoreCase(h[0..7], "Bearer ")) return null;
    const tok = std.mem.trim(u8, h[7..], " \t");
    return if (tok.len > 0) tok else null;
}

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

pub fn currentEpochSec(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

test "capsFromRoleOrScope enforces mcp_hard_ceiling and read_only attenuation" {
    const analyst = capsFromRoleOrScope("ra8:mcp:analyst", policy.presets.mcp_observer, false);
    try std.testing.expect(analyst.emu_read_core and analyst.emu_speculative_fork);
    try std.testing.expect(!analyst.emu_state_mutate and !analyst.host_shell);

    const ro = capsFromRoleOrScope("ra8:mcp:debug", policy.presets.mcp_sandbox, true);
    try std.testing.expect(ro.emu_read_core and !ro.emu_exec_control and !ro.emu_state_mutate);
}

test "writeProtectedResourceJson formats RFC 9728 metadata" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeProtectedResourceJson(.{
        .resource = "https://mcp.example.com/mcp",
        .authorization_servers = &.{"https://auth.example.com/application/o/ra8-mcp/"},
        .jwks_uri = "https://auth.example.com/application/o/ra8-mcp/jwks/",
    }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"resource\":\"https://mcp.example.com/mcp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"bearer_methods_supported\":[\"header\"]") != null);
}

test "AuthConfig.isAuthConfigured requires real token or JWKS key source" {
    try std.testing.expect(!(AuthConfig{}).isAuthConfigured());
    try std.testing.expect(!(AuthConfig{ .static_token = "" }).isAuthConfigured());
    try std.testing.expect(!(AuthConfig{ .issuer = "https://idp.example" }).isAuthConfigured());
    try std.testing.expect(!(AuthConfig{ .audience = "ra8-mcp" }).isAuthConfigured());
    try std.testing.expect(!(AuthConfig{
        .issuer = "https://idp.example",
        .audience = "ra8-mcp",
    }).isAuthConfigured());

    try std.testing.expect((AuthConfig{ .static_token = "secret" }).isAuthConfigured());
    try std.testing.expect((AuthConfig{ .auth_policy_path = "/tmp/policy.json" }).isAuthConfigured());
    try std.testing.expect((AuthConfig{ .jwks_file = "/tmp/jwks.json" }).isAuthConfigured());
    try std.testing.expect((AuthConfig{ .jwks_url = "https://idp.example/jwks" }).isAuthConfigured());
}

test "fetchJwksUrl enforces 256 KiB cap on remote JWKS responses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const OversizeServer = struct {
        fn run(srv: *std.Io.net.Server, thread_io: std.Io) void {
            const conn = srv.accept(thread_io) catch return;
            defer conn.close(thread_io);
            var rbuf: [1024]u8 = undefined;
            var r = conn.reader(thread_io, &rbuf);
            _ = r.interface.takeDelimiterExclusive('\n') catch {};

            var wbuf: [4096]u8 = undefined;
            var w = conn.writer(thread_io, &wbuf);
            const total = max_jwks_bytes + 64;
            w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{total},
            ) catch return;
            const chunk: [1024]u8 = @splat(' ');
            var rem = total;
            while (rem > 0) {
                const n = @min(rem, chunk.len);
                w.interface.writeAll(chunk[0..n]) catch return;
                rem -= n;
            }
            w.interface.flush() catch return;
        }
    };
    const th = try std.Thread.spawn(.{}, OversizeServer.run, .{ &listener, io });
    defer th.join();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/jwks.json", .{port});
    var auth: Authenticator = .{ .gpa = gpa, .config = .{ .jwks_url = url } };
    defer auth.deinit();
    try std.testing.expectError(error.JwksTooLarge, auth.fetchJwksUrl(io, url, 100));
}

test "capsFromRoleOrScope denies unrelated scopes instead of falling back to mcp_analyst" {
    const unrelated = capsFromRoleOrScope("openid profile email", policy.presets.mcp_analyst, false);
    try std.testing.expectEqual(@as(u64, 0), unrelated.bits());
    const empty = capsFromRoleOrScope("", policy.presets.mcp_analyst, false);
    try std.testing.expect(empty.emu_read_core and empty.emu_speculative_fork);
}

test "authenticateJwt releases mutex before JWKS fetch and rate-limits UnknownKid refreshes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Ed25519 = std.crypto.sign.Ed25519;
    const b64url = std.base64.url_safe_no_pad;

    const kp = Ed25519.KeyPair.generateDeterministic(@splat(0x55)) catch unreachable;
    var x_b64: [64]u8 = undefined;
    const jwks_json = try std.fmt.allocPrint(
        gpa,
        "{{\"keys\":[{{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"use\":\"sig\",\"alg\":\"EdDSA\",\"kid\":\"known\",\"x\":\"{s}\"}}]}}",
        .{b64url.Encoder.encode(&x_b64, &kp.public_key.bytes)},
    );
    defer gpa.free(jwks_json);

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var hits = std.atomic.Value(u32).init(0);
    var release_gate = std.atomic.Value(bool).init(false);

    const SlowJwks = struct {
        fn run(srv: *std.Io.net.Server, thread_io: std.Io, body: []const u8, counter: *std.atomic.Value(u32), gate: *std.atomic.Value(bool)) void {
            const conn = srv.accept(thread_io) catch return;
            defer conn.close(thread_io);
            _ = counter.fetchAdd(1, .acq_rel);
            var rbuf: [1024]u8 = undefined;
            var r = conn.reader(thread_io, &rbuf);
            _ = r.interface.takeDelimiterExclusive('\n') catch {};
            while (!gate.load(.acquire)) {
                thread_io.sleep(.fromMilliseconds(5), .awake) catch break;
            }
            var wbuf: [1024]u8 = undefined;
            var w = conn.writer(thread_io, &wbuf);
            w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ body.len, body },
            ) catch return;
            w.interface.flush() catch return;
        }
    };
    const srv_th = try std.Thread.spawn(.{}, SlowJwks.run, .{ &listener, io, jwks_json, &hits, &release_gate });
    defer {
        release_gate.store(true, .release);
        srv_th.join();
    }

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/jwks.json", .{port});
    var auth: Authenticator = .{ .gpa = gpa, .config = .{ .jwks_url = url } };
    defer auth.deinit();
    const now = currentEpochSec(io);
    try auth.jwks.loadJson(gpa, jwks_json, now);

    // Build one valid token ("known") and one unknown-kid token ("bogus").
    const buildTok = struct {
        fn make(alloc: std.mem.Allocator, keypair: Ed25519.KeyPair, kid: []const u8, exp: i64) ![]u8 {
            var h_buf: [128]u8 = undefined;
            var p_buf: [256]u8 = undefined;
            var s_buf: [128]u8 = undefined;
            const hdr = try std.fmt.allocPrint(alloc, "{{\"alg\":\"EdDSA\",\"kid\":\"{s}\"}}", .{kid});
            defer alloc.free(hdr);
            const pay = try std.fmt.allocPrint(alloc, "{{\"sub\":\"u1\",\"scope\":\"ra8:mcp:read\",\"exp\":{d}}}", .{exp});
            defer alloc.free(pay);
            const input = try std.fmt.allocPrint(alloc, "{s}.{s}", .{
                b64url.Encoder.encode(&h_buf, hdr),
                b64url.Encoder.encode(&p_buf, pay),
            });
            defer alloc.free(input);
            const sig = try keypair.sign(input, null);
            return std.fmt.allocPrint(alloc, "Bearer {s}.{s}", .{ input, b64url.Encoder.encode(&s_buf, &sig.toBytes()) });
        }
    }.make;

    const bogus_hdr = try buildTok(gpa, kp, "bogus", now + 600);
    defer gpa.free(bogus_hdr);
    const good_hdr = try buildTok(gpa, kp, "known", now + 600);
    defer gpa.free(good_hdr);

    // Launch unknown-kid request that stalls on the slow JWKS server.
    const UnknownRunner = struct {
        fn run(a: *Authenticator, alloc: std.mem.Allocator, thread_io: std.Io, hdr: []const u8) void {
            _ = a.authenticate(alloc, thread_io, hdr) catch {};
        }
    };
    const u_th = try std.Thread.spawn(.{}, UnknownRunner.run, .{ &auth, gpa, io, bogus_hdr });
    defer u_th.join();

    for (0..100) |_| {
        if (hits.load(.acquire) > 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(@as(u32, 1), hits.load(.acquire));

    // While slow JWKS fetch is in flight, authenticating a valid cached JWT must succeed without blocking!
    var ok_out = try auth.authenticate(gpa, io, good_hdr);
    switch (ok_out) {
        .ok => |*p_ok| p_ok.deinit(gpa),
        else => return error.TestUnexpectedResult,
    }
    // Second unknown-kid request must be suppressed by in-flight / cooldown without triggering another fetch.
    const out2 = try auth.authenticate(gpa, io, bogus_hdr);
    try std.testing.expect(out2 == .unauthorized);
    release_gate.store(true, .release);
}
