//! Pure-Zig OAuth 2.1 JWT verifier (RS256 & ES256) against cached Authentik
//! JWKS JSON + RFC 9728 Protected Resource Metadata builder (RA8EMU-1509).
//!
//! Verification is strictly fail-closed: only `RS256` and `ES256` are accepted
//! (`none`/HMAC/unknown algorithms are refused), signatures are checked solely
//! against cached JWKS keys matching `kid` and key type, and `iss`, `aud`,
//! `exp`, `nbf`, `sub`, and optional `scope` are validated on every token.
const std = @import("std");

const jwt_crypto = @import("jwt_crypto.zig");

const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const max_keys = jwt_crypto.max_keys;
pub const max_kid_len = jwt_crypto.max_kid_len;
pub const max_token_bytes: usize = 16_384;
pub const default_jwks_ttl_sec = jwt_crypto.default_jwks_ttl_sec;
pub const min_rsa_modulus_bytes = jwt_crypto.min_rsa_modulus_bytes;

pub const Alg = jwt_crypto.Alg;
pub const RsaKey = jwt_crypto.RsaKey;
pub const KeyMaterial = jwt_crypto.KeyMaterial;
pub const KeyEntry = jwt_crypto.KeyEntry;
pub const JwksCache = jwt_crypto.JwksCache;

pub const Error = error{
    TokenTooLarge,
    MalformedJwt,
    InvalidJson,
    UnsupportedAlgorithm,
    MissingKid,
    UnknownKid,
    IssuerMismatch,
    AudienceMismatch,
    MissingSubject,
    MissingExpiration,
    TokenExpired,
    TokenNotYetValid,
    InsufficientScope,
} || jwt_crypto.CryptoError;

pub const VerifyPolicy = struct {
    issuer: []const u8,
    audience: []const u8,
    required_scope: ?[]const u8 = null,
    clock_skew_sec: i64 = 30,
    require_kid: bool = true,
};

pub const VerifiedClaims = struct {
    sub: []const u8,
    iss: []const u8,
    kid: []const u8,
    scope: []const u8,
    alg: Alg,
    exp: i64,
    nbf: ?i64 = null,
    iat: ?i64 = null,

    pub fn deinit(self: *VerifiedClaims, allocator: std.mem.Allocator) void {
        allocator.free(self.sub);
        allocator.free(self.iss);
        allocator.free(self.kid);
        allocator.free(self.scope);
    }

    pub fn hasScope(self: *const VerifiedClaims, required: []const u8) bool {
        return scopeContains(self.scope, required);
    }
};

/// RFC 9728 OAuth 2.1 Protected Resource Metadata (`/.well-known/oauth-protected-resource`).
pub const ResourceMetadata = struct {
    resource: []const u8,
    authorization_servers: []const []const u8,
    scopes_supported: []const []const u8 = &.{},
    bearer_methods_supported: []const []const u8 = &.{"header"},
    jwks_uri: ?[]const u8 = null,
    resource_documentation: ?[]const u8 = null,
};

/// Serialize RFC 9728 Protected Resource Metadata as JSON.
pub fn writeProtectedResourceJson(meta: ResourceMetadata, writer: anytype) !void {
    try writer.writeAll("{\"resource\":\"");
    try writeJsonEscaped(writer, meta.resource);
    try writer.writeAll("\",\"authorization_servers\":");
    try writeJsonStringArray(writer, meta.authorization_servers);
    try writer.writeAll(",\"bearer_methods_supported\":");
    try writeJsonStringArray(writer, meta.bearer_methods_supported);
    if (meta.scopes_supported.len > 0) {
        try writer.writeAll(",\"scopes_supported\":");
        try writeJsonStringArray(writer, meta.scopes_supported);
    }
    if (meta.jwks_uri) |uri| {
        try writer.writeAll(",\"jwks_uri\":\"");
        try writeJsonEscaped(writer, uri);
        try writer.writeByte('"');
    }
    if (meta.resource_documentation) |doc| {
        try writer.writeAll(",\"resource_documentation\":\"");
        try writeJsonEscaped(writer, doc);
        try writer.writeByte('"');
    }
    try writer.writeByte('}');
}

/// Build an RFC 9728 `WWW-Authenticate` Bearer challenge header value.
pub fn formatWwwAuthenticate(buf: []u8, realm: []const u8, resource_metadata_url: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "Bearer realm=\"{s}\", resource_metadata=\"{s}\"", .{
        realm,
        resource_metadata_url,
    });
}

/// Verify a compact JWS JWT against `cache` and `policy` at `now_sec`.
pub fn verifyJwt(
    allocator: std.mem.Allocator,
    token: []const u8,
    cache: *const JwksCache,
    policy: VerifyPolicy,
    now_sec: i64,
) !VerifiedClaims {
    if (token.len > max_token_bytes) return Error.TokenTooLarge;
    const parts = splitJwt(token) orelse return Error.MalformedJwt;

    const hdr_bytes = try jwt_crypto.decodeBase64UrlAlloc(allocator, parts.header_b64);
    defer allocator.free(hdr_bytes);
    const hdr = try parseHeader(allocator, hdr_bytes, policy.require_kid);
    defer allocator.free(hdr.kid);

    const key = resolveKey(cache, hdr.kid, hdr.alg) orelse return Error.UnknownKid;
    if (key.alg) |kalg| {
        if (kalg != hdr.alg) return Error.KeyAlgorithmMismatch;
    }

    const sig_bytes = try jwt_crypto.decodeBase64UrlAlloc(allocator, parts.sig_b64);
    defer allocator.free(sig_bytes);
    try jwt_crypto.verifySignature(hdr.alg, key.material, parts.signing_input, sig_bytes);

    const pay_bytes = try jwt_crypto.decodeBase64UrlAlloc(allocator, parts.payload_b64);
    defer allocator.free(pay_bytes);
    return validateClaims(allocator, pay_bytes, hdr.alg, hdr.kid, policy, now_sec);
}

const JwtParts = struct {
    header_b64: []const u8,
    payload_b64: []const u8,
    sig_b64: []const u8,
    signing_input: []const u8,
};

fn splitJwt(token: []const u8) ?JwtParts {
    const dot1 = std.mem.indexOfScalar(u8, token, '.') orelse return null;
    const dot2 = std.mem.indexOfScalarPos(u8, token, dot1 + 1, '.') orelse return null;
    if (std.mem.indexOfScalarPos(u8, token, dot2 + 1, '.') != null) return null;
    if (dot1 == 0 or dot2 <= dot1 + 1 or dot2 + 1 >= token.len) return null;
    return .{
        .header_b64 = token[0..dot1],
        .payload_b64 = token[dot1 + 1 .. dot2],
        .sig_b64 = token[dot2 + 1 ..],
        .signing_input = token[0..dot2],
    };
}

const ParsedHeader = struct {
    alg: Alg,
    kid: []u8,
};

fn parseHeader(allocator: std.mem.Allocator, bytes: []const u8, require_kid: bool) !ParsedHeader {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return Error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return Error.InvalidJson;
    const obj = parsed.value.object;
    const alg_str = getString(obj, "alg") orelse return Error.UnsupportedAlgorithm;
    const alg = jwt_crypto.parseAlg(alg_str) orelse return Error.UnsupportedAlgorithm;
    const kid_str = getString(obj, "kid") orelse "";
    if (require_kid and kid_str.len == 0) return Error.MissingKid;
    return .{ .alg = alg, .kid = try allocator.dupe(u8, kid_str) };
}

fn resolveKey(cache: *const JwksCache, kid: []const u8, alg: Alg) ?*const KeyEntry {
    if (kid.len > 0) return cache.findByKid(kid);
    if (cache.count == 1) {
        const only = &cache.keys[0];
        if (only.alg == null or only.alg.? == alg) return only;
    }
    return null;
}

fn validateClaims(
    allocator: std.mem.Allocator,
    payload_bytes: []const u8,
    alg: Alg,
    kid: []const u8,
    policy: VerifyPolicy,
    now_sec: i64,
) !VerifiedClaims {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload_bytes, .{}) catch {
        return Error.InvalidJson;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return Error.InvalidJson;
    const obj = parsed.value.object;

    const iss = getString(obj, "iss") orelse return Error.IssuerMismatch;
    if (!std.mem.eql(u8, iss, policy.issuer)) return Error.IssuerMismatch;
    if (!matchesAudience(obj.get("aud"), policy.audience)) return Error.AudienceMismatch;

    const sub = getString(obj, "sub") orelse return Error.MissingSubject;
    if (sub.len == 0) return Error.MissingSubject;

    const exp = getInt(obj, "exp") orelse return Error.MissingExpiration;
    if (now_sec >= exp + policy.clock_skew_sec) return Error.TokenExpired;
    const nbf = getInt(obj, "nbf");
    if (nbf) |not_before| {
        if (now_sec + policy.clock_skew_sec < not_before) return Error.TokenNotYetValid;
    }

    const scope = getString(obj, "scope") orelse "";
    if (policy.required_scope) |req_scope| {
        if (!scopeContains(scope, req_scope)) return Error.InsufficientScope;
    }

    const sub_dup = try allocator.dupe(u8, sub);
    errdefer allocator.free(sub_dup);
    const iss_dup = try allocator.dupe(u8, iss);
    errdefer allocator.free(iss_dup);
    const kid_dup = try allocator.dupe(u8, kid);
    errdefer allocator.free(kid_dup);
    const scope_dup = try allocator.dupe(u8, scope);
    return .{
        .sub = sub_dup,
        .iss = iss_dup,
        .kid = kid_dup,
        .scope = scope_dup,
        .alg = alg,
        .exp = exp,
        .nbf = nbf,
        .iat = getInt(obj, "iat"),
    };
}

fn matchesAudience(aud_val: ?std.json.Value, wanted: []const u8) bool {
    const val = aud_val orelse return false;
    return switch (val) {
        .string => |s| std.mem.eql(u8, s, wanted),
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, wanted)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn scopeContains(scope_list: []const u8, wanted: []const u8) bool {
    var tokens = std.mem.tokenizeScalar(u8, scope_list, ' ');
    while (tokens.next()) |tok| {
        if (std.mem.eql(u8, tok, wanted)) return true;
    }
    return false;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return if (val == .integer) val.integer else null;
}

fn writeJsonStringArray(writer: anytype, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.writeByte('"');
        try writeJsonEscaped(writer, item);
        try writer.writeByte('"');
    }
    try writer.writeByte(']');
}

fn writeJsonEscaped(writer: anytype, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
}

test "verifyJwt validates genuine 2048-bit RS256 token and rejects tampering" {
    const rsa_n_b64 =
        "tq82DLAR-L8oGElJFjxG1Iqq14ZHFeefQGt04ua3DEQYnHyy-6356GgkKlcse0JDoTBWWJC2Cv0yKDVZmvLcYXOVAWBFsvP4BZ29xdgF1IF8zwK2lWxEgf_0z-D2ItOKrPqBgzrp8fGhxtQSc7xRQ-L0YfpRcPcL8M7DHNZFCTz_72i15QSfUK-rRkpegIvrl_1bDTMXFzwwiY9QXfiEAKaI6VdhINMJsWmK3BUka57zoUR4oHXazR7RnZ9cOiBhVJ7ZimITjjnjzVTO-EvVLNejgQnk06ZP9Bsib74GWsAPzKuMXJGg7ZXlM-u9nzvs2i7aQ-p0KL75pgnywhGdCw";
    const jwks_json = "{\"keys\":[{\"kty\":\"RSA\",\"use\":\"sig\",\"alg\":\"RS256\",\"kid\":\"rsa-k1\",\"n\":\"" ++
        rsa_n_b64 ++ "\",\"e\":\"AQAB\"}]}";
    const valid_jwt =
        "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InJzYS1rMSJ9." ++
        "eyJpc3MiOiJodHRwczovL2F1dGguZXhhbXBsZS5jb20vYXBwbGljYXRpb24vby9yYTgtbWNwLyIsImF1ZCI6WyJodHRwczovL21jcC5leGFtcGxlLmNvbS9tY3AiLCJyYTgtbWNwIl0sInN1YiI6ImFsaWNlIiwic2NvcGUiOiJvcGVuaWQgcmE4OmVtdS5yZWFkIHJhODplbXUuZXhlYyIsImlhdCI6MTcwMDAwMDAwMCwibmJmIjoxNzAwMDAwMDAwLCJleHAiOjE3MDAwMDM2MDB9." ++
        "OU5dGaAFfUatJAiivEz01pbaW4tmU0WzucS5w_T9wIiFoutA3dBj3k9Mf-87V2GSK4cYZvQWworUGNSnaXO-QW0tNqZO2uIB3XNltnr8lsLghQlVDuo0fudYAz16Sur0p414GkWDJhtJeiUmFQo7G9LkWtl5lJGpvqhoAMmchFDM7FNLxWJ5HNONSymzEA7B0tZ1hPquG5YlN_jYvr-DHLzGKua2-w84NQkIt1Mg95O6sr80s1x_dZYLbQYXYGscvKZ0DirnrRw2jKphLbVBCL145pF5XhUjObVOxtRNJGJWAGFHkhsIl92Fik-6RCxLAiKwlxDj2h_jrxZEFlcBsg";

    var cache = JwksCache.init(300);
    try cache.loadJson(std.testing.allocator, jwks_json, 1_700_000_010);

    const policy: VerifyPolicy = .{
        .issuer = "https://auth.example.com/application/o/ra8-mcp/",
        .audience = "https://mcp.example.com/mcp",
        .required_scope = "ra8:emu.exec",
    };

    var claims = try verifyJwt(std.testing.allocator, valid_jwt, &cache, policy, 1_700_000_500);
    defer claims.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("alice", claims.sub);
    try std.testing.expectEqualStrings("rsa-k1", claims.kid);
    try std.testing.expectEqual(Alg.rs256, claims.alg);
    try std.testing.expect(claims.hasScope("ra8:emu.read"));
    try std.testing.expect(!claims.hasScope("ra8:emu.admin"));

    try std.testing.expectError(
        Error.TokenExpired,
        verifyJwt(std.testing.allocator, valid_jwt, &cache, policy, 1_700_004_000),
    );
    try std.testing.expectError(
        Error.TokenNotYetValid,
        verifyJwt(std.testing.allocator, valid_jwt, &cache, policy, 1_699_999_000),
    );
    var admin_policy = policy;
    admin_policy.required_scope = "ra8:emu.admin";
    try std.testing.expectError(
        Error.InsufficientScope,
        verifyJwt(std.testing.allocator, valid_jwt, &cache, admin_policy, 1_700_000_500),
    );

    var tampered = try std.testing.allocator.dupe(u8, valid_jwt);
    defer std.testing.allocator.free(tampered);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == 'A') 'B' else 'A';
    try std.testing.expectError(
        Error.SignatureInvalid,
        verifyJwt(std.testing.allocator, tampered, &cache, policy, 1_700_000_500),
    );
}

test "verifyJwt validates live ES256 tokens, enforces kid rotation, and rejects alg=none" {
    const kp1 = EcdsaP256.KeyPair.generate(std.testing.io);
    const kp2 = EcdsaP256.KeyPair.generate(std.testing.io);

    const jwks1 = try buildEcJwksJson(std.testing.allocator, "ec-k1", kp1.public_key);
    defer std.testing.allocator.free(jwks1);
    const jwks2 = try buildEcJwksJson(std.testing.allocator, "ec-k2", kp2.public_key);
    defer std.testing.allocator.free(jwks2);

    const tok1 = try signEs256Jwt(
        std.testing.allocator,
        kp1,
        "ec-k1",
        "{\"iss\":\"https://auth.example.com/\",\"aud\":\"ra8-mcp\",\"sub\":\"bob\",\"scope\":\"ra8:emu.read\",\"exp\":2000}",
    );
    defer std.testing.allocator.free(tok1);
    const tok2 = try signEs256Jwt(
        std.testing.allocator,
        kp2,
        "ec-k2",
        "{\"iss\":\"https://auth.example.com/\",\"aud\":\"ra8-mcp\",\"sub\":\"carol\",\"scope\":\"ra8:emu.read\",\"exp\":2000}",
    );
    defer std.testing.allocator.free(tok2);

    var cache = JwksCache.init(60);
    try cache.loadJson(std.testing.allocator, jwks1, 1000);
    const policy: VerifyPolicy = .{
        .issuer = "https://auth.example.com/",
        .audience = "ra8-mcp",
        .required_scope = "ra8:emu.read",
    };

    var c1 = try verifyJwt(std.testing.allocator, tok1, &cache, policy, 1500);
    defer c1.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("bob", c1.sub);
    try std.testing.expectEqual(Alg.es256, c1.alg);

    try cache.loadJson(std.testing.allocator, jwks2, 1600);
    try std.testing.expectEqual(@as(u64, 2), cache.rotations);
    try std.testing.expectError(Error.UnknownKid, verifyJwt(std.testing.allocator, tok1, &cache, policy, 1600));

    var c2 = try verifyJwt(std.testing.allocator, tok2, &cache, policy, 1600);
    defer c2.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("carol", c2.sub);

    const alg_none_tok = "eyJhbGciOiJub25lIiwia2lkIjoiZWMtazIifQ.eyJpc3MiOiJodHRwczovL2F1dGguZXhhbXBsZS5jb20vIiwiYXVkIjoicmE4LW1jcCIsInN1YiI6ImV2ZSIsImV4cCI6MjAwMH0.AAAA";
    try std.testing.expectError(Error.UnsupportedAlgorithm, verifyJwt(std.testing.allocator, alg_none_tok, &cache, policy, 1600));
}

test "RFC 9728 Protected Resource Metadata JSON builder produces valid metadata" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeProtectedResourceJson(.{
        .resource = "https://mcp.example.com/mcp",
        .authorization_servers = &.{"https://auth.example.com/application/o/ra8-mcp/"},
        .scopes_supported = &.{ "ra8:emu.read", "ra8:emu.exec" },
        .jwks_uri = "https://auth.example.com/application/o/ra8-mcp/jwks/",
    }, &out.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("https://mcp.example.com/mcp", obj.get("resource").?.string);
    try std.testing.expectEqual(@as(usize, 1), obj.get("authorization_servers").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), obj.get("scopes_supported").?.array.items.len);

    var hdr_buf: [160]u8 = undefined;
    const hdr = try formatWwwAuthenticate(
        &hdr_buf,
        "ra8-mcp",
        "https://mcp.example.com/.well-known/oauth-protected-resource",
    );
    try std.testing.expectEqualStrings(
        "Bearer realm=\"ra8-mcp\", resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\"",
        hdr,
    );
}

fn buildEcJwksJson(allocator: std.mem.Allocator, kid: []const u8, pk: EcdsaP256.PublicKey) ![]u8 {
    const sec1 = pk.toUncompressedSec1();
    const enc = std.base64.url_safe_no_pad.Encoder;
    var x_buf: [64]u8 = undefined;
    var y_buf: [64]u8 = undefined;
    const x_b64 = enc.encode(&x_buf, sec1[1..33]);
    const y_b64 = enc.encode(&y_buf, sec1[33..65]);
    return std.fmt.allocPrint(
        allocator,
        "{{\"keys\":[{{\"kty\":\"EC\",\"crv\":\"P-256\",\"use\":\"sig\",\"alg\":\"ES256\",\"kid\":\"{s}\",\"x\":\"{s}\",\"y\":\"{s}\"}}]}}",
        .{ kid, x_b64, y_b64 },
    );
}

fn signEs256Jwt(allocator: std.mem.Allocator, kp: EcdsaP256.KeyPair, kid: []const u8, payload_json: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const hdr_json = try std.fmt.allocPrint(allocator, "{{\"alg\":\"ES256\",\"typ\":\"JWT\",\"kid\":\"{s}\"}}", .{kid});
    defer allocator.free(hdr_json);
    const hdr_b64 = try allocator.alloc(u8, enc.calcSize(hdr_json.len));
    defer allocator.free(hdr_b64);
    _ = enc.encode(hdr_b64, hdr_json);

    const pay_b64 = try allocator.alloc(u8, enc.calcSize(payload_json.len));
    defer allocator.free(pay_b64);
    _ = enc.encode(pay_b64, payload_json);

    const signing_input = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ hdr_b64, pay_b64 });
    defer allocator.free(signing_input);

    const sig = try kp.sign(signing_input, null);
    const sig_bytes = sig.toBytes();
    const sig_b64 = try allocator.alloc(u8, enc.calcSize(sig_bytes.len));
    defer allocator.free(sig_b64);
    _ = enc.encode(sig_b64, &sig_bytes);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ signing_input, sig_b64 });
}
