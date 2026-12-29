//! Pure-Zig RFC 7517 JWKS cache and RFC 7519 JWS JWT verification (RS256, ES256, EdDSA).
const mcp = @import("mcp");
const std = @import("std");

const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Ed25519 = std.crypto.sign.Ed25519;
const Mod4096 = std.crypto.ff.Modulus(4096);
const Sha256 = std.crypto.hash.sha2.Sha256;
const b64url = std.base64.url_safe_no_pad;

pub const max_keys: usize = 16;
pub const max_kid_len: usize = 128;
pub const max_token_bytes: usize = 16 * 1024;
pub const default_jwks_ttl_sec: i64 = 300;
const min_rsa_modulus_bytes: usize = 256;
const jwks_limits: mcp.jsonrpc.ParseLimits = .{
    .max_depth = 8,
    .max_keys = 64,
    .max_array_items = 256,
    .max_bytes = 256 * 1024,
};
const jwt_limits: mcp.jsonrpc.ParseLimits = .{
    .max_depth = 8,
    .max_keys = 64,
    .max_array_items = 128,
    .max_bytes = max_token_bytes,
};

const sha256_digest_info = [_]u8{
    0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01,
    0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
};

pub const Alg = enum { rs256, es256, eddsa };

pub const JwtPolicy = struct {
    issuer: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    clock_skew_sec: i64 = 60,
    require_kid: bool = false,
};

pub const VerifiedClaims = struct {
    sub: []u8,
    iss: []u8,
    kid: []u8,
    scope: []u8,
    alg: Alg,
    exp: i64,

    pub fn deinit(self: *VerifiedClaims, gpa: std.mem.Allocator) void {
        for ([_][]u8{ self.sub, self.iss, self.kid, self.scope }) |s| {
            gpa.free(s);
        }
    }
};

pub const RsaKey = struct {
    n: [512]u8 = undefined,
    n_len: usize = 0,
    e: [8]u8 = undefined,
    e_len: usize = 0,
};

pub const KeyMaterial = union(enum) {
    rsa: RsaKey,
    ec_p256: EcdsaP256.PublicKey,
    ed25519: Ed25519.PublicKey,
};

pub const KeyEntry = struct {
    kid: [max_kid_len]u8 = undefined,
    kid_len: usize = 0,
    alg: ?Alg = null,
    material: KeyMaterial,

    pub fn kidSlice(self: *const KeyEntry) []const u8 {
        return self.kid[0..self.kid_len];
    }
};

pub const JwksCache = struct {
    keys: [max_keys]KeyEntry = undefined,
    count: usize = 0,
    loaded_at_sec: i64 = 0,
    ttl_sec: i64 = default_jwks_ttl_sec,
    rotations: u64 = 0,

    pub fn isExpired(self: *const JwksCache, now_sec: i64) bool {
        return self.count == 0 or @as(i128, now_sec) >= @as(i128, self.loaded_at_sec) + @as(i128, self.ttl_sec);
    }
    pub fn findByKid(self: *const JwksCache, kid: []const u8) ?*const KeyEntry {
        for (self.keys[0..self.count]) |*entry| {
            if (std.mem.eql(u8, entry.kidSlice(), kid)) return entry;
        }
        return null;
    }
    pub fn loadJson(self: *JwksCache, gpa: std.mem.Allocator, jwks_json: []const u8, now_sec: i64) !void {
        var parsed = mcp.jsonrpc.parseValueOwned(gpa, jwks_json, jwks_limits) catch return error.InvalidJwks;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidJwks;
        const keys_val = parsed.value.object.get("keys") orelse return error.InvalidJwks;
        if (keys_val != .array) return error.InvalidJwks;

        var staging: [max_keys]KeyEntry = undefined;
        var staged: usize = 0;
        for (keys_val.array.items) |item| {
            if (staged >= max_keys) break;
            if (parseJwkItem(item)) |entry| {
                staging[staged] = entry;
                staged += 1;
            }
        }
        if (staged == 0) return error.NoUsableKeys;
        self.keys = staging;
        self.count = staged;
        self.loaded_at_sec = now_sec;
        self.rotations += 1;
    }
};

pub fn verifyJwt(
    gpa: std.mem.Allocator,
    token: []const u8,
    cache: *const JwksCache,
    policy: JwtPolicy,
    now_sec: i64,
) !VerifiedClaims {
    if (token.len > max_token_bytes) return error.TokenTooLarge;
    const dot1 = std.mem.indexOfScalar(u8, token, '.') orelse return error.MalformedJwt;
    const dot2 = std.mem.indexOfScalarPos(u8, token, dot1 + 1, '.') orelse return error.MalformedJwt;
    if (std.mem.indexOfScalarPos(u8, token, dot2 + 1, '.') != null) return error.MalformedJwt;
    if (dot1 == 0 or dot2 <= dot1 + 1 or dot2 + 1 >= token.len) return error.MalformedJwt;

    const hdr_bytes = try decodeB64UrlAlloc(gpa, token[0..dot1]);
    defer gpa.free(hdr_bytes);
    const hdr = try parseHeader(gpa, hdr_bytes, policy.require_kid);
    defer gpa.free(hdr.kid);

    const key = resolveKey(cache, hdr.kid, hdr.alg) orelse return error.UnknownKid;
    if (key.alg) |kalg| {
        if (kalg != hdr.alg) return error.KeyAlgorithmMismatch;
    }

    const sig_bytes = try decodeB64UrlAlloc(gpa, token[dot2 + 1 ..]);
    defer gpa.free(sig_bytes);
    try verifySignature(hdr.alg, key.material, token[0..dot2], sig_bytes);

    const pay_bytes = try decodeB64UrlAlloc(gpa, token[dot1 + 1 .. dot2]);
    defer gpa.free(pay_bytes);
    return validateClaims(gpa, pay_bytes, hdr.alg, hdr.kid, policy, now_sec);
}

fn parseHeader(gpa: std.mem.Allocator, bytes: []const u8, require_kid: bool) !struct { alg: Alg, kid: []u8 } {
    var parsed = mcp.jsonrpc.parseValueOwned(gpa, bytes, jwt_limits) catch return error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    const alg = parseAlg(getStr(parsed.value.object, "alg") orelse return error.UnsupportedAlgorithm) orelse
        return error.UnsupportedAlgorithm;
    const kid_str = getStr(parsed.value.object, "kid") orelse "";
    if (require_kid and kid_str.len == 0) return error.MissingKid;
    return .{ .alg = alg, .kid = try gpa.dupe(u8, kid_str) };
}

fn resolveKey(cache: *const JwksCache, kid: []const u8, alg: Alg) ?*const KeyEntry {
    if (kid.len > 0) return cache.findByKid(kid);
    if (cache.count == 1) {
        const only = &cache.keys[0];
        if (only.alg == null or only.alg.? == alg) return only;
    }
    return null;
}

fn verifySignature(alg: Alg, m: KeyMaterial, input: []const u8, sig: []const u8) !void {
    return switch (alg) {
        .rs256 => if (m == .rsa) verifyRs256(input, sig, m.rsa) else error.KeyAlgorithmMismatch,
        .es256 => if (m == .ec_p256) verifyEs256(input, sig, m.ec_p256) else error.KeyAlgorithmMismatch,
        .eddsa => if (m == .ed25519) verifyEd25519(input, sig, m.ed25519) else error.KeyAlgorithmMismatch,
    };
}

fn verifyEs256(signing_input: []const u8, sig_bytes: []const u8, pk: EcdsaP256.PublicKey) !void {
    if (sig_bytes.len != EcdsaP256.Signature.encoded_length) return error.SignatureInvalid;
    const sig = EcdsaP256.Signature.fromBytes(sig_bytes[0..EcdsaP256.Signature.encoded_length].*);
    sig.verify(signing_input, pk) catch return error.SignatureInvalid;
}

fn verifyEd25519(signing_input: []const u8, sig_bytes: []const u8, pk: Ed25519.PublicKey) !void {
    if (sig_bytes.len != Ed25519.Signature.encoded_length) return error.SignatureInvalid;
    const sig = Ed25519.Signature.fromBytes(sig_bytes[0..Ed25519.Signature.encoded_length].*);
    sig.verify(signing_input, pk) catch return error.SignatureInvalid;
}

fn verifyRs256(signing_input: []const u8, sig_bytes: []const u8, rsa: RsaKey) !void {
    if (rsa.n_len < min_rsa_modulus_bytes or sig_bytes.len != rsa.n_len) return error.SignatureInvalid;
    if (!isValidRsaExponent(rsa.e[0..rsa.e_len])) return error.SignatureInvalid;
    const mod = Mod4096.fromBytes(rsa.n[0..rsa.n_len], .big) catch return error.SignatureInvalid;
    const sig_fe = Mod4096.Fe.fromBytes(mod, sig_bytes, .big) catch return error.SignatureInvalid;
    const em_fe = mod.powWithEncodedPublicExponent(sig_fe, rsa.e[0..rsa.e_len], .big) catch
        return error.SignatureInvalid;

    var em_buf: [512]u8 = undefined;
    const em = em_buf[0..rsa.n_len];
    em_fe.toBytes(em, .big) catch return error.SignatureInvalid;

    var expected_buf: [512]u8 = undefined;
    const expected = buildPkcs1v15Sha256(&expected_buf, rsa.n_len, signing_input) orelse return error.SignatureInvalid;
    if (!ctSliceEql(em, expected)) return error.SignatureInvalid;
}

fn buildPkcs1v15Sha256(buf: *[512]u8, em_len: usize, signing_input: []const u8) ?[]const u8 {
    const t_len = sha256_digest_info.len + Sha256.digest_length;
    if (em_len < t_len + 11 or em_len > buf.len) return null;
    const ps_len = em_len - t_len - 3;
    buf[0] = 0x00;
    buf[1] = 0x01;
    @memset(buf[2 .. 2 + ps_len], 0xFF);
    buf[2 + ps_len] = 0x00;
    const t_off = 3 + ps_len;
    @memcpy(buf[t_off .. t_off + sha256_digest_info.len], &sha256_digest_info);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(signing_input, &digest, .{});
    @memcpy(buf[t_off + sha256_digest_info.len .. em_len], &digest);
    return buf[0..em_len];
}

fn validateClaims(
    gpa: std.mem.Allocator,
    payload_bytes: []const u8,
    alg: Alg,
    kid: []const u8,
    policy: JwtPolicy,
    now_sec: i64,
) !VerifiedClaims {
    var parsed = mcp.jsonrpc.parseValueOwned(gpa, payload_bytes, jwt_limits) catch return error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    const obj = parsed.value.object;

    const iss = getStr(obj, "iss") orelse "";
    if (policy.issuer) |want_iss| {
        if (!std.mem.eql(u8, iss, want_iss)) return error.IssuerMismatch;
    }
    if (policy.audience) |want_aud| {
        if (!matchesAud(obj.get("aud"), want_aud)) return error.AudienceMismatch;
    }
    const sub = getStr(obj, "sub") orelse return error.MissingSubject;
    if (sub.len == 0) return error.MissingSubject;
    const exp = getInt(obj, "exp") orelse return error.MissingExpiration;
    if (@as(i128, now_sec) >= @as(i128, exp) + @as(i128, policy.clock_skew_sec)) return error.TokenExpired;
    if (getInt(obj, "nbf")) |nbf| {
        if (@as(i128, now_sec) + @as(i128, policy.clock_skew_sec) < @as(i128, nbf)) return error.TokenNotYetValid;
    }
    const scope = try extractScope(gpa, obj);
    errdefer gpa.free(scope);
    const sub_dup = try gpa.dupe(u8, sub);
    errdefer gpa.free(sub_dup);
    const iss_dup = try gpa.dupe(u8, iss);
    errdefer gpa.free(iss_dup);
    const kid_dup = try gpa.dupe(u8, kid);
    return .{ .sub = sub_dup, .iss = iss_dup, .kid = kid_dup, .scope = scope, .alg = alg, .exp = exp };
}

fn extractScope(gpa: std.mem.Allocator, obj: std.json.ObjectMap) ![]u8 {
    if (getStr(obj, "scope")) |s| return try gpa.dupe(u8, s);
    const scp = obj.get("scp") orelse return try gpa.dupe(u8, "");
    if (scp == .string) return try gpa.dupe(u8, scp.string);
    if (scp != .array) return try gpa.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (scp.array.items) |item| {
        if (item != .string or item.string.len == 0) continue;
        if (out.items.len > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, item.string);
    }
    return try out.toOwnedSlice(gpa);
}

fn matchesAud(val: ?std.json.Value, want: []const u8) bool {
    const v = val orelse return false;
    return switch (v) {
        .string => |s| std.mem.eql(u8, s, want),
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, want)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn parseJwkItem(val: std.json.Value) ?KeyEntry {
    if (val != .object) return null;
    const obj = val.object;
    if (getStr(obj, "use")) |u| {
        if (!std.mem.eql(u8, u, "sig")) return null;
    }
    const kid_str = getStr(obj, "kid") orelse "";
    if (kid_str.len > max_kid_len) return null;
    const alg = if (getStr(obj, "alg")) |a| (parseAlg(a) orelse return null) else null;
    const kty = getStr(obj, "kty") orelse return null;

    const material = parseKeyMaterial(obj, kty) orelse return null;
    var entry: KeyEntry = .{ .alg = alg, .material = material, .kid_len = kid_str.len };
    @memcpy(entry.kid[0..kid_str.len], kid_str);
    return entry;
}

fn parseKeyMaterial(obj: std.json.ObjectMap, kty: []const u8) ?KeyMaterial {
    if (std.mem.eql(u8, kty, "RSA")) return .{ .rsa = parseRsaJwk(obj) orelse return null };
    if (std.mem.eql(u8, kty, "EC")) return .{ .ec_p256 = parseEcJwk(obj) orelse return null };
    if (std.mem.eql(u8, kty, "OKP")) return .{ .ed25519 = parseOkpJwk(obj) orelse return null };
    return null;
}

fn isValidRsaExponent(e_bytes: []const u8) bool {
    if (e_bytes.len == 0 or e_bytes.len > 8) return false;
    var val: u64 = 0;
    for (e_bytes) |b| {
        val = (val << 8) | b;
    }
    return val >= 3 and (val & 1) == 1;
}

fn parseRsaJwk(obj: std.json.ObjectMap) ?RsaKey {
    const n_b64 = getStr(obj, "n") orelse return null;
    const e_b64 = getStr(obj, "e") orelse return null;
    var key: RsaKey = .{};
    key.n_len = decodeB64UrlBuf(&key.n, n_b64) orelse return null;
    key.e_len = decodeB64UrlBuf(&key.e, e_b64) orelse return null;
    if (key.n_len < min_rsa_modulus_bytes or key.n[0] == 0 or (key.n[key.n_len - 1] & 1) == 0) return null;
    if (!isValidRsaExponent(key.e[0..key.e_len])) return null;
    return key;
}

fn parseEcJwk(obj: std.json.ObjectMap) ?EcdsaP256.PublicKey {
    const crv = getStr(obj, "crv") orelse return null;
    if (!std.mem.eql(u8, crv, "P-256")) return null;
    const x_b64 = getStr(obj, "x") orelse return null;
    const y_b64 = getStr(obj, "y") orelse return null;
    var sec1: [65]u8 = undefined;
    sec1[0] = 0x04;
    if ((decodeB64UrlBuf(sec1[1..33], x_b64) orelse return null) != 32) return null;
    if ((decodeB64UrlBuf(sec1[33..65], y_b64) orelse return null) != 32) return null;
    return EcdsaP256.PublicKey.fromSec1(&sec1) catch null;
}

fn parseOkpJwk(obj: std.json.ObjectMap) ?Ed25519.PublicKey {
    const crv = getStr(obj, "crv") orelse return null;
    if (!std.mem.eql(u8, crv, "Ed25519")) return null;
    const x_b64 = getStr(obj, "x") orelse return null;
    var raw: [32]u8 = undefined;
    if ((decodeB64UrlBuf(&raw, x_b64) orelse return null) != 32) return null;
    return Ed25519.PublicKey.fromBytes(raw) catch null;
}

fn parseAlg(s: []const u8) ?Alg {
    if (std.mem.eql(u8, s, "RS256")) return .rs256;
    if (std.mem.eql(u8, s, "ES256")) return .es256;
    if (std.mem.eql(u8, s, "EdDSA")) return .eddsa;
    return null;
}

fn decodeB64UrlBuf(dest: []u8, encoded: []const u8) ?usize {
    const size = b64url.Decoder.calcSizeForSlice(encoded) catch return null;
    if (size > dest.len) return null;
    b64url.Decoder.decode(dest[0..size], encoded) catch return null;
    return size;
}

fn decodeB64UrlAlloc(gpa: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const size = b64url.Decoder.calcSizeForSlice(encoded) catch return error.InvalidBase64;
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    b64url.Decoder.decode(buf, encoded) catch return error.InvalidBase64;
    return buf;
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn ctSliceEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| {
        diff |= x ^ y;
    }
    return diff == 0;
}

test "http_jwt verifies EdDSA JWT and rejects expired or wrong-aud tokens" {
    const gpa = std.testing.allocator;
    const kp = Ed25519.KeyPair.generateDeterministic(@splat(0x42)) catch unreachable;
    var x_b64: [64]u8 = undefined;
    const jwks_json = try std.fmt.allocPrint(
        gpa,
        "{{\"keys\":[{{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"use\":\"sig\",\"alg\":\"EdDSA\",\"kid\":\"k1\",\"x\":\"{s}\"}}]}}",
        .{b64url.Encoder.encode(&x_b64, &kp.public_key.bytes)},
    );
    defer gpa.free(jwks_json);
    var cache: JwksCache = .{};
    try cache.loadJson(gpa, jwks_json, 1000);
    var h_buf: [128]u8 = undefined;
    var p_buf: [256]u8 = undefined;
    var s_buf: [128]u8 = undefined;
    const signing_input = try std.fmt.allocPrint(gpa, "{s}.{s}", .{
        b64url.Encoder.encode(&h_buf, "{\"alg\":\"EdDSA\",\"typ\":\"JWT\",\"kid\":\"k1\"}"),
        b64url.Encoder.encode(&p_buf, "{\"iss\":\"https://auth.example.com\",\"aud\":\"https://mcp.example.com\",\"sub\":\"u1\",\"scope\":\"ra8:mcp:analyst\",\"exp\":2000}"),
    });
    defer gpa.free(signing_input);
    const sig = try kp.sign(signing_input, null);
    const token = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ signing_input, b64url.Encoder.encode(&s_buf, &sig.toBytes()) });
    defer gpa.free(token);
    const pol: JwtPolicy = .{ .issuer = "https://auth.example.com", .audience = "https://mcp.example.com" };
    var claims = try verifyJwt(gpa, token, &cache, pol, 1500);
    defer claims.deinit(gpa);
    try std.testing.expectEqualStrings("u1", claims.sub);
    try std.testing.expectError(error.TokenExpired, verifyJwt(gpa, token, &cache, pol, 2100));
    try std.testing.expectError(error.AudienceMismatch, verifyJwt(gpa, token, &cache, .{ .issuer = "https://auth.example.com", .audience = "wrong" }, 1500));
}

test "http_jwt handles maxInt/minInt exp/nbf without overflow and skips non-string scp entries" {
    const gpa = std.testing.allocator;
    const kp = Ed25519.KeyPair.generateDeterministic(@splat(0x73)) catch unreachable;
    var x_b64: [64]u8 = undefined;
    const jwks_json = try std.fmt.allocPrint(
        gpa,
        "{{\"keys\":[{{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"use\":\"sig\",\"alg\":\"EdDSA\",\"kid\":\"k1\",\"x\":\"{s}\"}}]}}",
        .{b64url.Encoder.encode(&x_b64, &kp.public_key.bytes)},
    );
    defer gpa.free(jwks_json);
    var cache: JwksCache = .{};
    try cache.loadJson(gpa, jwks_json, 1000);

    const signToken = struct {
        fn build(alloc: std.mem.Allocator, keypair: Ed25519.KeyPair, payload: []const u8) ![]u8 {
            var h_buf: [128]u8 = undefined;
            var p_buf: [512]u8 = undefined;
            var s_buf: [128]u8 = undefined;
            const input = try std.fmt.allocPrint(alloc, "{s}.{s}", .{
                b64url.Encoder.encode(&h_buf, "{\"alg\":\"EdDSA\",\"typ\":\"JWT\",\"kid\":\"k1\"}"),
                b64url.Encoder.encode(&p_buf, payload),
            });
            defer alloc.free(input);
            const sig = try keypair.sign(input, null);
            return std.fmt.allocPrint(alloc, "{s}.{s}", .{ input, b64url.Encoder.encode(&s_buf, &sig.toBytes()) });
        }
    }.build;

    const pol: JwtPolicy = .{ .clock_skew_sec = 60 };

    // exp = maxInt(i64) must not overflow when adding clock_skew_sec, and non-string scp[0] must not add leading space.
    const max_pay = try std.fmt.allocPrint(
        gpa,
        "{{\"sub\":\"u-max\",\"exp\":{d},\"nbf\":{d},\"scp\":[123,\"\",\"ra8:mcp:analyst\",null,\"ra8:mcp:debug\"]}}",
        .{ std.math.maxInt(i64), std.math.minInt(i64) },
    );
    defer gpa.free(max_pay);
    const max_tok = try signToken(gpa, kp, max_pay);
    defer gpa.free(max_tok);

    var claims = try verifyJwt(gpa, max_tok, &cache, pol, 1500);
    defer claims.deinit(gpa);
    try std.testing.expectEqual(std.math.maxInt(i64), claims.exp);
    try std.testing.expectEqualStrings("ra8:mcp:analyst ra8:mcp:debug", claims.scope);

    // nbf = maxInt(i64) with now_sec = maxInt(i64) - 100 must reject without overflow.
    const nbf_pay = try std.fmt.allocPrint(
        gpa,
        "{{\"sub\":\"u-nbf\",\"exp\":{d},\"nbf\":{d}}}",
        .{ std.math.maxInt(i64), std.math.maxInt(i64) },
    );
    defer gpa.free(nbf_pay);
    const nbf_tok = try signToken(gpa, kp, nbf_pay);
    defer gpa.free(nbf_tok);
    try std.testing.expectError(error.TokenNotYetValid, verifyJwt(gpa, nbf_tok, &cache, pol, std.math.maxInt(i64) - 100));

    // exp = minInt(i64) must expire cleanly without overflow.
    const min_pay = try std.fmt.allocPrint(gpa, "{{\"sub\":\"u-min\",\"exp\":{d}}}", .{std.math.minInt(i64)});
    defer gpa.free(min_pay);
    const min_tok = try signToken(gpa, kp, min_pay);
    defer gpa.free(min_tok);
    try std.testing.expectError(error.TokenExpired, verifyJwt(gpa, min_tok, &cache, pol, 0));
}

test "http_jwt rejects deeply nested JSON and invalid RSA exponents (e < 3 or even)" {
    const gpa = std.testing.allocator;
    const deep = "{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":1}}}}}}}}}}";
    var cache: JwksCache = .{};
    try std.testing.expectError(error.InvalidJwks, cache.loadJson(gpa, deep, 1000));

    var h_buf: [512]u8 = undefined;
    const deep_tok = try std.fmt.allocPrint(gpa, "{s}.e30.c2ln", .{b64url.Encoder.encode(&h_buf, deep)});
    defer gpa.free(deep_tok);
    try std.testing.expectError(error.InvalidJson, verifyJwt(gpa, deep_tok, &cache, .{}, 1000));

    var n_raw: [256]u8 = @splat(0xab);
    n_raw[0] = 0x81;
    n_raw[255] = 0x01;
    var n_b64_buf: [512]u8 = undefined;
    const n_b64 = b64url.Encoder.encode(&n_b64_buf, &n_raw);

    const bad_exps = [_][]const u8{ "AA", "AQ", "Ag", "BA" }; // e = 0, 1, 2, 4
    for (bad_exps) |e_b64| {
        const jwks = try std.fmt.allocPrint(
            gpa,
            "{{\"keys\":[{{\"kty\":\"RSA\",\"use\":\"sig\",\"alg\":\"RS256\",\"kid\":\"r1\",\"n\":\"{s}\",\"e\":\"{s}\"}}]}}",
            .{ n_b64, e_b64 },
        );
        defer gpa.free(jwks);
        try std.testing.expectError(error.NoUsableKeys, cache.loadJson(gpa, jwks, 1000));
    }

    const good_jwks = try std.fmt.allocPrint(
        gpa,
        "{{\"keys\":[{{\"kty\":\"RSA\",\"use\":\"sig\",\"alg\":\"RS256\",\"kid\":\"r1\",\"n\":\"{s}\",\"e\":\"AQAB\"}}]}}",
        .{n_b64},
    );
    defer gpa.free(good_jwks);
    try cache.loadJson(gpa, good_jwks, 1000);
    try std.testing.expectEqual(@as(usize, 1), cache.count);
}
