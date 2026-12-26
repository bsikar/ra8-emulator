//! Pure-Zig signed capability tokens (`ra8t1.<payload_b64url>.<sig_b64url>`)
//! supporting HMAC-SHA256 & Ed25519, `kid` rotation, and `tid` revocation,
//! plus re-exports for Authentik JWKS/OAuth 2.1 and static `policy.json` (RA8EMU-1504).
const std = @import("std");

const caps = @import("session/capabilities.zig");
pub const jwks = @import("auth_jwks.zig");
pub const policy_file = @import("auth_policy.zig");

const b64url = std.base64.url_safe_no_pad;
const Ed25519 = std.crypto.sign.Ed25519;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const token_prefix = "ra8t1.";
pub const max_keys: usize = 8;
pub const max_revocations: usize = 256;
pub const max_clock_skew_s: i64 = 60;

pub const AuthError = error{
    InvalidTokenFormat,
    UnsupportedVersion,
    UnknownKeyId,
    InvalidSignature,
    TokenExpired,
    TokenNotYetValid,
    AudienceMismatch,
    TokenRevoked,
    InvalidRole,
    KeyRingFull,
    RevocationSetFull,
    BufferTooSmall,
};

pub const Algorithm = enum { hs256, ed25519 };

pub const Claims = struct {
    v: u8 = 1,
    alg: []const u8 = "hs256",
    kid: []const u8 = "k1",
    tid: []const u8,
    sub: []const u8,
    kind: []const u8,
    caps: u64,
    iat: i64,
    exp: i64,
    aud: []const u8 = "ra8-emu",
    quotas: ?caps.Quotas = null,
};

pub const VerifiedToken = struct {
    tid_buf: [64]u8 = @splat(0),
    tid_len: usize = 0,
    sub_buf: [64]u8 = @splat(0),
    sub_len: usize = 0,
    kind: caps.PrincipalKind = .mcp_observer,
    caps: caps.Cap = .{},
    quotas: caps.Quotas = .{},
    exp: i64 = 0,

    pub fn tid(self: *const VerifiedToken) []const u8 {
        return self.tid_buf[0..self.tid_len];
    }

    pub fn sub(self: *const VerifiedToken) []const u8 {
        return self.sub_buf[0..self.sub_len];
    }

    pub fn toPrincipal(self: *const VerifiedToken) caps.Principal {
        return .{
            .id = self.sub(),
            .kind = self.kind,
            .caps = self.caps,
            .quotas = self.quotas,
            .is_mcp = self.kind.isMcp(),
        };
    }
};

pub const KeyMaterial = union(Algorithm) {
    hs256: [32]u8,
    ed25519: Ed25519.PublicKey,
};

pub const KeyEntry = struct {
    active: bool = false,
    kid_buf: [32]u8 = @splat(0),
    kid_len: usize = 0,
    material: KeyMaterial = .{ .hs256 = @splat(0) },

    pub fn kid(self: *const KeyEntry) []const u8 {
        return self.kid_buf[0..self.kid_len];
    }
};

/// Keyring supporting zero-downtime `kid` rotation across HMAC-SHA256 and Ed25519 keys.
pub const KeyRing = struct {
    entries: [max_keys]KeyEntry = @splat(.{}),

    pub fn addHmac(self: *KeyRing, kid: []const u8, secret: [32]u8) AuthError!void {
        return self.addEntry(kid, .{ .hs256 = secret });
    }

    pub fn addEd25519(self: *KeyRing, kid: []const u8, public_key: Ed25519.PublicKey) AuthError!void {
        return self.addEntry(kid, .{ .ed25519 = public_key });
    }

    fn addEntry(self: *KeyRing, kid: []const u8, material: KeyMaterial) AuthError!void {
        if (kid.len == 0 or kid.len > 32) return error.InvalidTokenFormat;
        for (&self.entries) |*entry| {
            if (entry.active and std.mem.eql(u8, entry.kid(), kid)) {
                entry.material = material;
                return;
            }
        }
        for (&self.entries) |*entry| {
            if (!entry.active) {
                entry.* = .{ .active = true, .kid_len = kid.len, .material = material };
                @memcpy(entry.kid_buf[0..kid.len], kid);
                return;
            }
        }
        return error.KeyRingFull;
    }

    pub fn find(self: *const KeyRing, kid: []const u8) ?KeyMaterial {
        for (self.entries) |entry| {
            if (entry.active and std.mem.eql(u8, entry.kid(), kid)) return entry.material;
        }
        return null;
    }
};

/// Bounded `tid` revocation set preventing replay of revoked capability tokens.
pub const RevocationSet = struct {
    tids: [max_revocations][64]u8 = undefined,
    lens: [max_revocations]usize = @splat(0),
    count: usize = 0,

    pub fn revoke(self: *RevocationSet, tid: []const u8) AuthError!void {
        if (tid.len == 0 or tid.len > 64) return error.InvalidTokenFormat;
        if (self.isRevoked(tid)) return;
        if (self.count >= max_revocations) return error.RevocationSetFull;
        @memcpy(self.tids[self.count][0..tid.len], tid);
        self.lens[self.count] = tid.len;
        self.count += 1;
    }

    pub fn isRevoked(self: *const RevocationSet, tid: []const u8) bool {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.tids[i][0..self.lens[i]], tid)) return true;
        }
        return false;
    }
};

/// Mint a signed `ra8t1.<payload_b64url>.<sig_b64url>` capability token using HMAC-SHA256.
pub fn mintHmac(
    allocator: std.mem.Allocator,
    claims: Claims,
    secret: [32]u8,
    out: []u8,
) ![]const u8 {
    var fixed = claims;
    fixed.alg = "hs256";
    const payload_json = try encodeClaimsJson(allocator, fixed);
    defer allocator.free(payload_json);

    var sig: [HmacSha256.mac_length]u8 = undefined;
    var hmac = HmacSha256.init(&secret);
    hmac.update(token_prefix);
    hmac.update(payload_json);
    hmac.final(&sig);
    return formatToken(payload_json, &sig, out);
}

/// Mint a signed `ra8t1.<payload_b64url>.<sig_b64url>` capability token using Ed25519.
pub fn mintEd25519(
    allocator: std.mem.Allocator,
    claims: Claims,
    keypair: Ed25519.KeyPair,
    out: []u8,
) ![]const u8 {
    var fixed = claims;
    fixed.alg = "ed25519";
    const payload_json = try encodeClaimsJson(allocator, fixed);
    defer allocator.free(payload_json);

    const msg = try std.mem.concat(allocator, u8, &.{ token_prefix, payload_json });
    defer allocator.free(msg);
    const sig = (try keypair.sign(msg, null)).toBytes();
    return formatToken(payload_json, &sig, out);
}

/// Verify a `ra8t1.*` capability token against `keys`, `revocations`, `expected_aud`, and `now_s`.
pub fn verify(
    allocator: std.mem.Allocator,
    token: []const u8,
    keys: *const KeyRing,
    revocations: ?*const RevocationSet,
    expected_aud: []const u8,
    now_s: i64,
) !VerifiedToken {
    if (!std.mem.startsWith(u8, token, token_prefix)) return error.InvalidTokenFormat;
    const rest = token[token_prefix.len..];
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidTokenFormat;
    const payload_b64 = rest[0..dot];
    const sig_b64 = rest[dot + 1 ..];
    if (payload_b64.len == 0 or sig_b64.len == 0 or std.mem.indexOfScalar(u8, sig_b64, '.') != null) {
        return error.InvalidTokenFormat;
    }

    const payload_len = b64url.Decoder.calcSizeForSlice(payload_b64) catch return error.InvalidTokenFormat;
    if (payload_len == 0 or payload_len > 4096) return error.InvalidTokenFormat;
    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    b64url.Decoder.decode(payload, payload_b64) catch return error.InvalidTokenFormat;

    const sig_len = b64url.Decoder.calcSizeForSlice(sig_b64) catch return error.InvalidTokenFormat;
    if (sig_len != 32 and sig_len != 64) return error.InvalidSignature;
    var sig_buf: [64]u8 = @splat(0);
    b64url.Decoder.decode(sig_buf[0..sig_len], sig_b64) catch return error.InvalidSignature;

    const parsed = std.json.parseFromSlice(Claims, allocator, payload, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidTokenFormat;
    defer parsed.deinit();

    return validateClaimsAndSig(parsed.value, payload, sig_buf[0..sig_len], keys, revocations, expected_aud, now_s);
}

fn validateClaimsAndSig(
    c: Claims,
    payload: []const u8,
    sig: []const u8,
    keys: *const KeyRing,
    revocations: ?*const RevocationSet,
    expected_aud: []const u8,
    now_s: i64,
) AuthError!VerifiedToken {
    if (c.v != 1) return error.UnsupportedVersion;
    const key = keys.find(c.kid) orelse return error.UnknownKeyId;
    try verifySignature(key, c.alg, payload, sig);
    if (now_s >= c.exp) return error.TokenExpired;
    if (c.iat > now_s + max_clock_skew_s) return error.TokenNotYetValid;
    if (!std.mem.eql(u8, c.aud, expected_aud)) return error.AudienceMismatch;
    if (revocations) |rev| {
        if (rev.isRevoked(c.tid)) return error.TokenRevoked;
    }
    const kind = caps.PrincipalKind.parse(c.kind) orelse return error.InvalidRole;
    if (c.tid.len == 0 or c.tid.len > 64 or c.sub.len == 0 or c.sub.len > 64) {
        return error.InvalidTokenFormat;
    }
    var out: VerifiedToken = .{
        .tid_len = c.tid.len,
        .sub_len = c.sub.len,
        .kind = kind,
        .caps = caps.Cap.fromInt(c.caps),
        .quotas = c.quotas orelse .{},
        .exp = c.exp,
    };
    if (kind.isMcp()) out.caps = out.caps.intersect(caps.mcp_hard_ceiling);
    @memcpy(out.tid_buf[0..c.tid.len], c.tid);
    @memcpy(out.sub_buf[0..c.sub.len], c.sub);
    return out;
}

fn verifySignature(key: KeyMaterial, alg: []const u8, payload: []const u8, sig: []const u8) AuthError!void {
    switch (key) {
        .hs256 => |secret| {
            if (!std.mem.eql(u8, alg, "hs256") or sig.len != 32) return error.InvalidSignature;
            var expected: [32]u8 = undefined;
            var hmac = HmacSha256.init(&secret);
            hmac.update(token_prefix);
            hmac.update(payload);
            hmac.final(&expected);
            if (!std.crypto.timing_safe.eql([32]u8, expected, sig[0..32].*)) return error.InvalidSignature;
        },
        .ed25519 => |pub_key| {
            if (!std.mem.eql(u8, alg, "ed25519") or sig.len != 64) return error.InvalidSignature;
            const ed_sig = Ed25519.Signature.fromBytes(sig[0..64].*);
            var verifier = ed_sig.verifier(pub_key) catch return error.InvalidSignature;
            verifier.update(token_prefix);
            verifier.update(payload);
            verifier.verify() catch return error.InvalidSignature;
        },
    }
}

fn encodeClaimsJson(allocator: std.mem.Allocator, claims: Claims) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, claims, .{});
}

fn formatToken(payload_json: []const u8, sig: []const u8, out: []u8) AuthError![]const u8 {
    const p_len = b64url.Encoder.calcSize(payload_json.len);
    const s_len = b64url.Encoder.calcSize(sig.len);
    const total = token_prefix.len + p_len + 1 + s_len;
    if (out.len < total) return error.BufferTooSmall;
    @memcpy(out[0..token_prefix.len], token_prefix);
    _ = b64url.Encoder.encode(out[token_prefix.len..][0..p_len], payload_json);
    out[token_prefix.len + p_len] = '.';
    _ = b64url.Encoder.encode(out[token_prefix.len + p_len + 1 ..][0..s_len], sig);
    return out[0..total];
}

test "ra8t1 HMAC-SHA256 & Ed25519 mint, verify, expiry, revocation, aud, kid rotation, and ceiling" {
    const gpa = std.testing.allocator;
    var ring: KeyRing = .{};
    const hmac_secret: [32]u8 = @splat(0x42);
    try ring.addHmac("k1", hmac_secret);

    const ed_seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x19);
    const ed_kp = try Ed25519.KeyPair.generateDeterministic(ed_seed);
    try ring.addEd25519("k2", ed_kp.public_key);

    var rev: RevocationSet = .{};
    const now: i64 = 1_750_000_000;
    const base_claims: Claims = .{
        .kid = "k1",
        .tid = "tid-001",
        .sub = "antigravity",
        .kind = "mcp_analyst",
        .caps = caps.presets.human_workbench.toInt(),
        .iat = now - 10,
        .exp = now + 3600,
        .aud = "ra8-emu",
    };

    var tok_buf: [1024]u8 = undefined;
    const tok = try mintHmac(gpa, base_claims, hmac_secret, &tok_buf);
    const verified = try verify(gpa, tok, &ring, &rev, "ra8-emu", now);
    try std.testing.expectEqualStrings("antigravity", verified.sub());
    try std.testing.expectEqual(caps.PrincipalKind.mcp_analyst, verified.kind);
    try std.testing.expect(!verified.caps.hw_targets_control);
    try std.testing.expect(verified.caps.emu_speculative_fork);

    try std.testing.expectError(error.TokenExpired, verify(gpa, tok, &ring, &rev, "ra8-emu", now + 3600));
    try std.testing.expectError(error.AudienceMismatch, verify(gpa, tok, &ring, &rev, "other-aud", now));
    try rev.revoke("tid-001");
    try std.testing.expectError(error.TokenRevoked, verify(gpa, tok, &ring, &rev, "ra8-emu", now));

    // Ed25519 rotation under kid=k2
    var ed_claims = base_claims;
    ed_claims.kid = "k2";
    ed_claims.tid = "tid-002";
    var ed_buf: [1024]u8 = undefined;
    const ed_tok = try mintEd25519(gpa, ed_claims, ed_kp, &ed_buf);
    const ed_ok = try verify(gpa, ed_tok, &ring, &rev, "ra8-emu", now);
    try std.testing.expectEqualStrings("tid-002", ed_ok.tid());

    // Tampered signature fails verification.
    ed_buf[ed_tok.len - 1] ^= 0x01;
    try std.testing.expectError(error.InvalidSignature, verify(gpa, ed_buf[0..ed_tok.len], &ring, &rev, "ra8-emu", now));
}
