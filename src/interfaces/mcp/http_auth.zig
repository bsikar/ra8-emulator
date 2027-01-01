//! Mode 3 Hosted Streamable HTTP OAuth 2.1 / JWKS / policy authentication
//! and RFC 9728 Protected Resource Metadata (`RA8EMU-1509`).
const http_jwks_fetch = @import("http_jwks_fetch.zig");
const http_jwt = @import("http_jwt.zig");
const policy = @import("policy.zig");
const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const well_known_path: []const u8 = "/.well-known/oauth-protected-resource";
pub const max_jwks_bytes: usize = http_jwks_fetch.max_jwks_bytes;
pub const default_jwks_cooldown_sec: i64 = 30;
pub const default_jwks_timeout_ms: u32 = http_jwks_fetch.default_fetch_timeout_ms;

pub const ResourceMetadata = http_jwks_fetch.ResourceMetadata;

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
    jwks_refresh_cooldown_sec: i64 = default_jwks_cooldown_sec,
    jwks_fetch_timeout_ms: u32 = default_jwks_timeout_ms,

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
    last_jwks_refresh_sec: i64 = 0,
    jwks_refresh_in_flight: bool = false,
    policy_tokens: std.ArrayList(PolicyToken) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: AuthConfig) !Authenticator {
        if (config.jwks_file != null or config.jwks_url != null) {
            const has_iss = config.issuer != null and config.issuer.?.len > 0;
            const has_aud = config.audience != null and config.audience.?.len > 0;
            if (!has_iss or !has_aud) return error.JwtIssuerAudienceRequired;
        }
        var self: Authenticator = .{ .gpa = gpa, .config = config };
        errdefer self.deinit();

        if (config.auth_policy_path) |path| {
            try self.loadPolicyFile(io, path);
        }
        const now_sec = currentEpochSec(io);
        if (config.jwks_file) |path| {
            try self.loadJwksFile(io, path, now_sec);
            self.last_jwks_refresh_sec = now_sec;
        } else if (config.jwks_url) |url| {
            self.last_jwks_refresh_sec = now_sec;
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

    pub fn authenticate(
        self: *Authenticator,
        gpa: std.mem.Allocator,
        io: std.Io,
        authorization_header: ?[]const u8,
    ) !AuthOutcome {
        if (!self.config.isAuthConfigured()) {
            const caps = attenuateCaps(self.config.default_caps, self.config.read_only);
            return .{ .ok = .{ .sub = try gpa.dupe(u8, "loopback-local"), .caps = caps } };
        }
        const bearer = extractBearer(authorization_header) orelse {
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
        if (expected.len == 0) return null;
        return if (http_jwt.ctSliceEql(bearer, expected)) "static-token" else null;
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

    fn authenticateJwt(
        self: *Authenticator,
        gpa: std.mem.Allocator,
        io: std.Io,
        bearer: []const u8,
    ) !AuthOutcome {
        if (self.config.jwks_file == null and self.config.jwks_url == null) {
            return .{ .unauthorized = "invalid bearer token" };
        }
        const now_sec = currentEpochSec(io);
        const jwt_pol: http_jwt.JwtPolicy = .{ .issuer = self.config.issuer, .audience = self.config.audience };
        var snapshot = self.snapshotJwks(io);
        if (snapshot.isExpired(now_sec) and self.refreshJwksSingleFlight(io, now_sec)) {
            snapshot = self.snapshotJwks(io);
        }
        var claims = http_jwt.verifyJwt(gpa, bearer, &snapshot, jwt_pol, now_sec) catch |err| {
            if (err == error.UnknownKid and self.config.jwks_url != null and
                self.refreshJwksSingleFlight(io, now_sec))
            {
                const updated = self.snapshotJwks(io);
                var retry = http_jwt.verifyJwt(gpa, bearer, &updated, jwt_pol, now_sec) catch {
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

    fn snapshotJwks(self: *Authenticator, io: std.Io) http_jwt.JwksCache {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.jwks;
    }

    /// Single-flight, cooldown-gated JWKS refresh executed outside `self.mutex`.
    fn refreshJwksSingleFlight(self: *Authenticator, io: std.Io, now_sec: i64) bool {
        if (!self.beginJwksRefresh(io, now_sec)) return false;
        var fresh: http_jwt.JwksCache = .{};
        const fetched = self.fetchIntoCache(io, now_sec, &fresh);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.jwks_refresh_in_flight = false;
        if (!fetched) return false;
        fresh.rotations = self.jwks.rotations + 1;
        self.jwks = fresh;
        return true;
    }

    fn beginJwksRefresh(self: *Authenticator, io: std.Io, now_sec: i64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.jwks_refresh_in_flight) return false;
        const cooldown = @max(self.config.jwks_refresh_cooldown_sec, 0);
        if (self.last_jwks_refresh_sec != 0 and now_sec - self.last_jwks_refresh_sec < cooldown) {
            return false;
        }
        self.jwks_refresh_in_flight = true;
        self.last_jwks_refresh_sec = now_sec;
        return true;
    }

    fn fetchIntoCache(self: *Authenticator, io: std.Io, now_sec: i64, out: *http_jwt.JwksCache) bool {
        if (self.config.jwks_file) |path| {
            http_jwks_fetch.loadFile(self.gpa, io, path, now_sec, out) catch |err| {
                std.log.warn("mcp-http: jwks file reload failed: {s}", .{@errorName(err)});
                return false;
            };
            return true;
        }
        const url = self.config.jwks_url orelse return false;
        http_jwks_fetch.fetchUrl(self.gpa, io, url, now_sec, self.config.jwks_fetch_timeout_ms, out) catch |err| {
            std.log.warn("mcp-http: jwks url refresh failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    fn loadJwksFile(self: *Authenticator, io: std.Io, path: []const u8, now_sec: i64) !void {
        return http_jwks_fetch.loadFile(self.gpa, io, path, now_sec, &self.jwks);
    }

    fn fetchJwksUrl(self: *Authenticator, io: std.Io, url: []const u8, now_sec: i64) !void {
        return http_jwks_fetch.fetchUrl(self.gpa, io, url, now_sec, self.config.jwks_fetch_timeout_ms, &self.jwks);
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

    pub fn buildMetadataJson(self: *const Authenticator, gpa: std.mem.Allocator, fallback_host: []const u8) ![]u8 {
        const resource = if (self.config.public_url) |u|
            try gpa.dupe(u8, u)
        else
            try std.fmt.allocPrint(gpa, "http://{s}/mcp", .{fallback_host});
        defer gpa.free(resource);
        const auth_servers: []const []const u8 = if (self.config.issuer) |iss| &.{iss} else &.{};
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try writeProtectedResourceJson(.{
            .resource = resource,
            .authorization_servers = auth_servers,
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

fn claimsToOutcome(
    gpa: std.mem.Allocator,
    claims: *const http_jwt.VerifiedClaims,
    config: AuthConfig,
) !AuthOutcome {
    const caps = capsFromJwtScopes(claims.scope, config.read_only) orelse {
        return .{ .forbidden = "JWT missing recognized ra8:mcp:* scope" };
    };
    return .{ .ok = .{ .sub = try gpa.dupe(u8, claims.sub), .caps = caps } };
}

/// Fail-closed JWT scope parser: returns null unless a recognized `ra8:mcp:*` scope is present.
pub fn capsFromJwtScopes(text: []const u8, read_only: bool) ?policy.Cap {
    var found = false;
    var accum: u64 = 0;
    var it = std.mem.tokenizeAny(u8, text, " ,");
    while (it.next()) |tok| {
        if (!std.mem.startsWith(u8, tok, "ra8:mcp:")) continue;
        if (tokenToCap(tok)) |c| {
            accum |= @as(u64, @bitCast(c));
            found = true;
        }
    }
    return if (found) attenuateCaps(@bitCast(accum), read_only) else null;
}

pub fn capsFromRoleOrScope(text: []const u8, fallback: policy.Cap, read_only: bool) policy.Cap {
    var chosen = fallback;
    if (text.len > 0) {
        var found = false;
        var accum: u64 = 0;
        var it = std.mem.tokenizeAny(u8, text, " ,");
        while (it.next()) |tok| {
            if (tokenToCap(tok)) |c| {
                accum |= @as(u64, @bitCast(c));
                found = true;
            }
        }
        if (found) chosen = @bitCast(accum);
    }
    return attenuateCaps(chosen, read_only);
}

fn tokenToCap(tok: []const u8) ?policy.Cap {
    if (std.mem.eql(u8, tok, "ra8:mcp:read") or std.mem.eql(u8, tok, "mcp_observer")) {
        return policy.presets.mcp_observer;
    }
    if (std.mem.eql(u8, tok, "ra8:mcp:analyst") or std.mem.eql(u8, tok, "mcp_analyst")) {
        return policy.presets.mcp_analyst;
    }
    if (std.mem.eql(u8, tok, "ra8:mcp:debug") or std.mem.eql(u8, tok, "ra8:mcp:sandbox") or
        std.mem.eql(u8, tok, "mcp_sandbox"))
    {
        return policy.presets.mcp_sandbox;
    }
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

pub const writeProtectedResourceJson = http_jwks_fetch.writeProtectedResourceJson;

pub fn currentEpochSec(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

test "capsFromRoleOrScope enforces mcp_hard_ceiling and read_only attenuation" {
    const analyst = capsFromRoleOrScope("ra8:mcp:analyst", policy.presets.mcp_observer, false);
    try std.testing.expect(analyst.emu_read_core and analyst.emu_speculative_fork);
    try std.testing.expect(!analyst.emu_state_mutate and !analyst.host_shell);

    const ro = capsFromRoleOrScope("ra8:mcp:debug", policy.presets.mcp_sandbox, true);
    try std.testing.expect(ro.emu_read_core and !ro.emu_exec_control and !ro.emu_state_mutate);

    // RA8EMU-1613: JWT mode must fail closed on empty or unrecognized scopes and require issuer/audience.
    try std.testing.expectEqual(@as(?policy.Cap, null), capsFromJwtScopes("", false));
    try std.testing.expectEqual(@as(?policy.Cap, null), capsFromJwtScopes("openid profile email", false));
    try std.testing.expect(capsFromJwtScopes("openid ra8:mcp:read", false) != null);
    var empty_claims: http_jwt.VerifiedClaims = .{
        .sub = @constCast("u1"),
        .iss = @constCast("https://idp.example"),
        .kid = @constCast("k1"),
        .scope = @constCast("openid profile"),
        .alg = .eddsa,
        .exp = 9999,
    };
    const denied = try claimsToOutcome(std.testing.allocator, &empty_claims, .{});
    try std.testing.expect(denied == .forbidden);
    try std.testing.expectError(
        error.JwtIssuerAudienceRequired,
        Authenticator.init(std.testing.allocator, std.testing.io, .{ .jwks_url = "https://idp.example/jwks" }),
    );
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

test "RA8EMU-1618: UnknownKid JWT spam is rate-limited by JWKS refresh cooldown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var hits = std.atomic.Value(u32).init(0);
    var stop = std.atomic.Value(bool).init(false);
    const Ctx = struct { srv: *std.Io.net.Server, io: std.Io, hits: *std.atomic.Value(u32), stop: *std.atomic.Value(bool) };
    const Srv = struct {
        fn run(c: Ctx) void {
            while (!c.stop.load(.acquire)) {
                const conn = c.srv.accept(c.io) catch return;
                defer conn.close(c.io);
                _ = c.hits.fetchAdd(1, .acq_rel);
                var rbuf: [512]u8 = undefined;
                var r = conn.reader(c.io, &rbuf);
                _ = r.interface.takeDelimiterExclusive('\n') catch {};
                var wbuf: [256]u8 = undefined;
                var w = conn.writer(c.io, &wbuf);
                const body = "{\"keys\":[]}";
                w.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                ) catch return;
                w.interface.flush() catch return;
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Srv.run, .{Ctx{ .srv = &listener, .io = io, .hits = &hits, .stop = &stop }});
    defer {
        stop.store(true, .release);
        if (listener.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        th.join();
    }

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/jwks.json", .{port});
    var auth: Authenticator = .{
        .gpa = gpa,
        .config = .{
            .jwks_url = url,
            .issuer = "https://idp.example",
            .audience = "ra8-mcp",
            .jwks_refresh_cooldown_sec = 60,
            .jwks_fetch_timeout_ms = 2_000,
        },
    };
    defer auth.deinit();

    // Syntactically valid header with unknown kid; 5 requests should trigger only 1 fetch.
    const fake_jwt = "eyJhbGciOiJFZERTQSIsImtpZCI6InJhbmRvbS11bmtub3duIn0.eyJzdWIiOiJ4In0.AAAA";
    for (0..5) |_| {
        const res = try auth.authenticate(gpa, io, "Bearer " ++ fake_jwt);
        try std.testing.expect(res == .unauthorized);
    }
    try std.testing.expectEqual(@as(u32, 1), hits.load(.acquire));
}

test "RA8EMU-1618: fetchJwksUrl times out on stalled IdP instead of blocking forever" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var done = std.atomic.Value(bool).init(false);
    const Stalled = struct {
        fn run(srv: *std.Io.net.Server, tio: std.Io, flag: *std.atomic.Value(bool)) void {
            const conn = srv.accept(tio) catch return;
            defer conn.close(tio);
            while (!flag.load(.acquire)) {
                std.Io.sleep(tio, .fromMilliseconds(10), .awake) catch return;
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Stalled.run, .{ &listener, io, &done });
    defer {
        done.store(true, .release);
        th.join();
    }

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/jwks.json", .{port});
    var auth: Authenticator = .{
        .gpa = gpa,
        .config = .{ .jwks_url = url, .jwks_fetch_timeout_ms = 120 },
    };
    defer auth.deinit();
    try std.testing.expectError(error.JwksFetchTimeout, auth.fetchJwksUrl(io, url, 100));
}
