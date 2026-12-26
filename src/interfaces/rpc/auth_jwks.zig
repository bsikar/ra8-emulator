//! Authentik OAuth 2.1 / JWKS JWT verifier (EdDSA + RS256) and RFC 9728
//! `GET /.well-known/oauth-protected-resource` metadata generator (RA8EMU-1504).
const std = @import("std");

const caps = @import("session/capabilities.zig");

const b64url = std.base64.url_safe_no_pad;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_jwks_keys: usize = 8;
pub const max_rsa_bytes: usize = 512;

/// ASN.1 DER DigestInfo prefix for SHA-256 (RFC 8017 section 9.2).
const sha256_digest_info = [_]u8{
    0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
    0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05,
    0x00, 0x04, 0x20,
};

pub const JwksError = error{
    InvalidJwt,
    UnknownKeyId,
    UnsupportedAlgorithm,
    InvalidSignature,
    TokenExpired,
    AudienceMismatch,
    EmptyScopes,
    JwksFull,
    BufferTooSmall,
};

pub const RsaPublicKey = struct {
    n: [max_rsa_bytes]u8 = @splat(0),
    n_len: usize = 0,
    e: [8]u8 = @splat(0),
    e_len: usize = 0,
};

pub const JwkMaterial = union(enum) {
    ed25519: Ed25519.PublicKey,
    rs256: RsaPublicKey,
};

pub const JwkEntry = struct {
    active: bool = false,
    kid_buf: [64]u8 = @splat(0),
    kid_len: usize = 0,
    material: JwkMaterial = .{ .rs256 = .{} },

    pub fn kid(self: *const JwkEntry) []const u8 {
        return self.kid_buf[0..self.kid_len];
    }
};

pub const JwksCache = struct {
    entries: [max_jwks_keys]JwkEntry = @splat(.{}),

    pub fn addEd25519(self: *JwksCache, kid: []const u8, pub_key: Ed25519.PublicKey) JwksError!void {
        return self.put(kid, .{ .ed25519 = pub_key });
    }

    pub fn addRsa(self: *JwksCache, kid: []const u8, n_bytes: []const u8, e_bytes: []const u8) JwksError!void {
        if (n_bytes.len < 64 or n_bytes.len > max_rsa_bytes or e_bytes.len == 0 or e_bytes.len > 8) {
            return error.InvalidJwt;
        }
        var rsa: RsaPublicKey = .{ .n_len = n_bytes.len, .e_len = e_bytes.len };
        @memcpy(rsa.n[0..n_bytes.len], n_bytes);
        @memcpy(rsa.e[0..e_bytes.len], e_bytes);
        return self.put(kid, .{ .rs256 = rsa });
    }

    fn put(self: *JwksCache, kid: []const u8, material: JwkMaterial) JwksError!void {
        if (kid.len == 0 or kid.len > 64) return error.InvalidJwt;
        for (&self.entries) |*entry| {
            if (!entry.active) {
                entry.* = .{ .active = true, .kid_len = kid.len, .material = material };
                @memcpy(entry.kid_buf[0..kid.len], kid);
                return;
            }
        }
        return error.JwksFull;
    }

    pub fn find(self: *const JwksCache, kid: []const u8) ?JwkMaterial {
        for (self.entries) |entry| {
            if (entry.active and std.mem.eql(u8, entry.kid(), kid)) return entry.material;
        }
        return null;
    }
};

pub const VerifiedJwt = struct {
    sub_buf: [64]u8 = @splat(0),
    sub_len: usize = 0,
    caps: caps.Cap = .{},
    exp: i64 = 0,

    pub fn sub(self: *const VerifiedJwt) []const u8 {
        return self.sub_buf[0..self.sub_len];
    }

    pub fn toPrincipal(self: *const VerifiedJwt) caps.Principal {
        const kind: caps.PrincipalKind = if (self.caps.emu_fault_inject)
            .mcp_live_fault_lab
        else if (self.caps.emu_exec_control)
            .mcp_live_debugger
        else if (self.caps.emu_speculative_fork)
            .mcp_analyst
        else
            .mcp_observer;
        return .{
            .id = self.sub(),
            .kind = kind,
            .caps = self.caps.intersect(caps.mcp_hard_ceiling),
            .is_mcp = true,
        };
    }
};

const JwtHeader = struct {
    alg: []const u8,
    kid: []const u8,
};

const JwtPayload = struct {
    sub: []const u8,
    aud: []const u8,
    exp: i64,
    scope: []const u8 = "",
};

/// Verify an Authentik-issued EdDSA or RS256 JWT and map `scope` -> `Cap intersect mcp_hard_ceiling`.
pub fn verifyJwt(
    allocator: std.mem.Allocator,
    jwt: []const u8,
    cache: *const JwksCache,
    expected_aud: []const u8,
    now_s: i64,
) !VerifiedJwt {
    const dot1 = std.mem.indexOfScalar(u8, jwt, '.') orelse return error.InvalidJwt;
    const dot2_rel = std.mem.indexOfScalar(u8, jwt[dot1 + 1 ..], '.') orelse return error.InvalidJwt;
    const dot2 = dot1 + 1 + dot2_rel;
    if (std.mem.indexOfScalar(u8, jwt[dot2 + 1 ..], '.') != null) return error.InvalidJwt;

    const signing_input = jwt[0..dot2];
    const hdr_bytes = try decodeB64Alloc(allocator, jwt[0..dot1], 1024);
    defer allocator.free(hdr_bytes);
    const pay_bytes = try decodeB64Alloc(allocator, jwt[dot1 + 1 .. dot2], 4096);
    defer allocator.free(pay_bytes);
    const sig_bytes = try decodeB64Alloc(allocator, jwt[dot2 + 1 ..], max_rsa_bytes);
    defer allocator.free(sig_bytes);

    const hdr = std.json.parseFromSlice(JwtHeader, allocator, hdr_bytes, .{ .ignore_unknown_fields = true }) catch {
        return error.InvalidJwt;
    };
    defer hdr.deinit();
    const key = cache.find(hdr.value.kid) orelse return error.UnknownKeyId;
    try verifyJwtSig(allocator, key, hdr.value.alg, signing_input, sig_bytes);

    const pay = std.json.parseFromSlice(JwtPayload, allocator, pay_bytes, .{ .ignore_unknown_fields = true }) catch {
        return error.InvalidJwt;
    };
    defer pay.deinit();
    return buildVerifiedJwt(pay.value, expected_aud, now_s);
}

fn buildVerifiedJwt(pay: JwtPayload, expected_aud: []const u8, now_s: i64) JwksError!VerifiedJwt {
    if (now_s >= pay.exp) return error.TokenExpired;
    if (!std.mem.eql(u8, pay.aud, expected_aud)) return error.AudienceMismatch;
    if (pay.sub.len == 0 or pay.sub.len > 64) return error.InvalidJwt;
    const mapped = caps.Cap.fromScopeList(pay.scope);
    if (mapped.isEmpty()) return error.EmptyScopes;
    var out: VerifiedJwt = .{ .sub_len = pay.sub.len, .caps = mapped, .exp = pay.exp };
    @memcpy(out.sub_buf[0..pay.sub.len], pay.sub);
    return out;
}

fn verifyJwtSig(
    allocator: std.mem.Allocator,
    key: JwkMaterial,
    alg: []const u8,
    signing_input: []const u8,
    sig: []const u8,
) !void {
    switch (key) {
        .ed25519 => |pub_key| {
            if (!std.mem.eql(u8, alg, "EdDSA") or sig.len != 64) return error.InvalidSignature;
            const ed_sig = Ed25519.Signature.fromBytes(sig[0..64].*);
            ed_sig.verify(signing_input, pub_key) catch return error.InvalidSignature;
        },
        .rs256 => |rsa| {
            if (!std.mem.eql(u8, alg, "RS256")) return error.UnsupportedAlgorithm;
            try verifyRs256(allocator, rsa, signing_input, sig);
        },
    }
}

/// Pure-Zig PKCS#1 v1.5 RSASSA-SHA256 verification via `std.math.big.int.Managed`.
fn verifyRs256(
    allocator: std.mem.Allocator,
    rsa: RsaPublicKey,
    signing_input: []const u8,
    sig: []const u8,
) !void {
    if (sig.len != rsa.n_len) return error.InvalidSignature;
    var digest: [32]u8 = undefined;
    Sha256.hash(signing_input, &digest, .{});

    var expected_em: [max_rsa_bytes]u8 = @splat(0xFF);
    const t_len = sha256_digest_info.len + digest.len;
    if (rsa.n_len < t_len + 11) return error.InvalidSignature;
    expected_em[0] = 0x00;
    expected_em[1] = 0x01;
    expected_em[rsa.n_len - t_len - 1] = 0x00;
    @memcpy(expected_em[rsa.n_len - t_len ..][0..sha256_digest_info.len], &sha256_digest_info);
    @memcpy(expected_em[rsa.n_len - digest.len ..][0..digest.len], &digest);

    var s_int = try bigFromBe(allocator, sig);
    defer s_int.deinit();
    var e_int = try bigFromBe(allocator, rsa.e[0..rsa.e_len]);
    defer e_int.deinit();
    var n_int = try bigFromBe(allocator, rsa.n[0..rsa.n_len]);
    defer n_int.deinit();
    if (s_int.order(n_int) != .lt) return error.InvalidSignature;

    var m_int = try powMod(allocator, s_int, e_int, n_int);
    defer m_int.deinit();
    var em_buf: [max_rsa_bytes]u8 = @splat(0);
    try bigToBe(m_int, em_buf[0..rsa.n_len]);
    if (!std.mem.eql(u8, em_buf[0..rsa.n_len], expected_em[0..rsa.n_len])) {
        return error.InvalidSignature;
    }
}

fn bigFromBe(allocator: std.mem.Allocator, bytes: []const u8) !std.math.big.int.Managed {
    var acc = try std.math.big.int.Managed.initSet(allocator, 0);
    errdefer acc.deinit();
    for (bytes) |b| {
        try acc.shiftLeft(&acc, 8);
        try acc.addScalar(&acc, b);
    }
    return acc;
}

fn bigToBe(val: std.math.big.int.Managed, out: []u8) !void {
    @memset(out, 0);
    var tmp = try val.clone();
    defer tmp.deinit();
    var idx = out.len;
    while (idx > 0) {
        idx -= 1;
        out[idx] = @truncate(tmp.limbs[0]);
        try tmp.shiftRight(&tmp, 8);
    }
}

fn powMod(
    allocator: std.mem.Allocator,
    base: std.math.big.int.Managed,
    exp: std.math.big.int.Managed,
    mod: std.math.big.int.Managed,
) !std.math.big.int.Managed {
    var res = try std.math.big.int.Managed.initSet(allocator, 1);
    errdefer res.deinit();
    var cur = try base.clone();
    defer cur.deinit();
    var e = try exp.clone();
    defer e.deinit();
    var q = try std.math.big.int.Managed.init(allocator);
    defer q.deinit();
    var r = try std.math.big.int.Managed.init(allocator);
    defer r.deinit();
    var prod = try std.math.big.int.Managed.init(allocator);
    defer prod.deinit();

    while (!e.eqlZero()) {
        if ((e.limbs[0] & 1) == 1) {
            try prod.mul(&res, &cur);
            try q.divFloor(&r, &prod, &mod);
            try res.copy(r.toConst());
        }
        try prod.mul(&cur, &cur);
        try q.divFloor(&r, &prod, &mod);
        try cur.copy(r.toConst());
        try e.shiftRight(&e, 1);
    }
    return res;
}

fn decodeB64Alloc(allocator: std.mem.Allocator, encoded: []const u8, max_len: usize) ![]u8 {
    const len = b64url.Decoder.calcSizeForSlice(encoded) catch return error.InvalidJwt;
    if (len == 0 or len > max_len) return error.InvalidJwt;
    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    b64url.Decoder.decode(buf, encoded) catch return error.InvalidJwt;
    return buf;
}

/// Format RFC 9728 `GET /.well-known/oauth-protected-resource` JSON body.
pub fn formatProtectedResourceJson(resource: []const u8, issuer: []const u8, out: []u8) JwksError![]const u8 {
    return std.fmt.bufPrint(
        out,
        "{{\"resource\":\"{s}\",\"authorization_servers\":[\"{s}\"]," ++
            "\"scopes_supported\":[\"ra8:emu.read\",\"ra8:emu.speculative\"," ++
            "\"ra8:emu.debug.lease\",\"ra8:emu.fault\"]," ++
            "\"bearer_methods_supported\":[\"header\"]}}",
        .{ resource, issuer },
    ) catch return error.BufferTooSmall;
}

/// Format full HTTP 200 response for `GET /.well-known/oauth-protected-resource`.
pub fn formatProtectedResourceHttp(resource: []const u8, issuer: []const u8, out: []u8) JwksError![]const u8 {
    var body_buf: [512]u8 = undefined;
    const body = try formatProtectedResourceJson(resource, issuer, &body_buf);
    return std.fmt.bufPrint(
        out,
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Cache-Control: public, max-age=300\r\n" ++
            "Connection: close\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    ) catch return error.BufferTooSmall;
}

test "JWKS verifies EdDSA JWT, maps Authentik scopes into mcp_hard_ceiling, and serves RFC 9728 metadata" {
    const gpa = std.testing.allocator;
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x7A);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    var cache: JwksCache = .{};
    try cache.addEd25519("ak-1", kp.public_key);

    const hdr_json = "{\"alg\":\"EdDSA\",\"kid\":\"ak-1\",\"typ\":\"JWT\"}";
    const pay_json =
        "{\"sub\":\"svc-antigravity\",\"aud\":\"https://mcp.example.com\"," ++
        "\"exp\":1800000000,\"scope\":\"ra8:emu.read ra8:emu.speculative ra8:emu.debug.lease\"}";

    var h_b64: [128]u8 = undefined;
    var p_b64: [256]u8 = undefined;
    const hs = b64url.Encoder.encode(&h_b64, hdr_json);
    const ps = b64url.Encoder.encode(&p_b64, pay_json);

    var sign_in: [512]u8 = undefined;
    const msg = try std.fmt.bufPrint(&sign_in, "{s}.{s}", .{ hs, ps });
    const sig = (try kp.sign(msg, null)).toBytes();
    var s_b64: [128]u8 = undefined;
    const ss = b64url.Encoder.encode(&s_b64, &sig);

    var jwt_buf: [640]u8 = undefined;
    const jwt = try std.fmt.bufPrint(&jwt_buf, "{s}.{s}", .{ msg, ss });

    const ok = try verifyJwt(gpa, jwt, &cache, "https://mcp.example.com", 1_750_000_000);
    try std.testing.expectEqualStrings("svc-antigravity", ok.sub());
    try std.testing.expect(ok.caps.emu_read_core);
    try std.testing.expect(ok.caps.emu_speculative_fork);
    try std.testing.expect(ok.caps.emu_exec_control);
    try std.testing.expect(ok.caps.lease_request);
    try std.testing.expect(!ok.caps.hw_targets_control);
    try std.testing.expect(!ok.caps.lease_preempt);

    try std.testing.expectError(
        error.TokenExpired,
        verifyJwt(gpa, jwt, &cache, "https://mcp.example.com", 1_800_000_001),
    );
    try std.testing.expectError(
        error.AudienceMismatch,
        verifyJwt(gpa, jwt, &cache, "https://wrong.example.com", 1_750_000_000),
    );

    var meta_buf: [768]u8 = undefined;
    const http = try formatProtectedResourceHttp("https://mcp.example.com", "https://auth.example.com", &meta_buf);
    try std.testing.expect(std.mem.startsWith(u8, http, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, http, "\"ra8:emu.speculative\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, http, "Access-Control-Allow-Origin") == null);
}
