//! Pure-Zig RS256 (PKCS#1 v1.5 SHA-256) and ES256 (ECDSA P-256 SHA-256)
//! signature verification and Authentik JWKS key parsing (RA8EMU-1509).
const std = @import("std");

const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Mod4096 = std.crypto.ff.Modulus(4096);
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_keys: usize = 16;
pub const max_kid_len: usize = 128;
pub const default_jwks_ttl_sec: i64 = 300;
pub const min_rsa_modulus_bytes: usize = 256;

/// RFC 8017 Section 9.2 DigestInfo prefix for SHA-256 EMSA-PKCS1-v1_5.
const sha256_digest_info_prefix = [_]u8{
    0x30, 0x31, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01,
    0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
};

pub const CryptoError = error{
    InvalidBase64,
    KeyAlgorithmMismatch,
    SignatureInvalid,
    InvalidJwks,
    NoUsableKeys,
};

pub const Alg = enum {
    rs256,
    es256,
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

/// Cached JWKS key set supporting atomic rotation on refresh.
pub const JwksCache = struct {
    keys: [max_keys]KeyEntry = undefined,
    count: usize = 0,
    loaded_at_sec: i64 = 0,
    ttl_sec: i64 = default_jwks_ttl_sec,
    rotations: u64 = 0,

    pub fn init(ttl_sec: i64) JwksCache {
        return .{ .ttl_sec = ttl_sec };
    }

    pub fn isExpired(self: *const JwksCache, now_sec: i64) bool {
        return self.count == 0 or now_sec >= self.loaded_at_sec + self.ttl_sec;
    }

    pub fn findByKid(self: *const JwksCache, kid: []const u8) ?*const KeyEntry {
        for (self.keys[0..self.count]) |*entry| {
            if (std.mem.eql(u8, entry.kidSlice(), kid)) return entry;
        }
        return null;
    }

    /// Parse Authentik/RFC 7517 JWKS JSON and atomically replace cached keys.
    pub fn loadJson(self: *JwksCache, allocator: std.mem.Allocator, jwks_json: []const u8, now_sec: i64) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, jwks_json, .{}) catch {
            return CryptoError.InvalidJwks;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return CryptoError.InvalidJwks;
        const keys_val = parsed.value.object.get("keys") orelse return CryptoError.InvalidJwks;
        if (keys_val != .array) return CryptoError.InvalidJwks;

        var staging: [max_keys]KeyEntry = undefined;
        var staged_count: usize = 0;
        for (keys_val.array.items) |item| {
            if (staged_count >= max_keys) break;
            if (parseJwkItem(item)) |entry| {
                staging[staged_count] = entry;
                staged_count += 1;
            }
        }
        if (staged_count == 0) return CryptoError.NoUsableKeys;

        self.keys = staging;
        self.count = staged_count;
        self.loaded_at_sec = now_sec;
        self.rotations += 1;
    }
};

pub fn parseAlg(s: []const u8) ?Alg {
    if (std.mem.eql(u8, s, "RS256")) return .rs256;
    if (std.mem.eql(u8, s, "ES256")) return .es256;
    return null;
}

pub fn verifySignature(
    alg: Alg,
    material: KeyMaterial,
    signing_input: []const u8,
    sig_bytes: []const u8,
) CryptoError!void {
    return switch (alg) {
        .rs256 => switch (material) {
            .rsa => |rsa| verifyRs256(signing_input, sig_bytes, rsa),
            else => CryptoError.KeyAlgorithmMismatch,
        },
        .es256 => switch (material) {
            .ec_p256 => |pk| verifyEs256(signing_input, sig_bytes, pk),
            else => CryptoError.KeyAlgorithmMismatch,
        },
    };
}

pub fn decodeBase64UrlFixed(dst: []u8, encoded: []const u8) ?usize {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const needed = decoder.calcSizeForSlice(encoded) catch return null;
    if (needed > dst.len) return null;
    decoder.decode(dst[0..needed], encoded) catch return null;
    return needed;
}

pub fn decodeBase64UrlAlloc(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const needed = decoder.calcSizeForSlice(encoded) catch return CryptoError.InvalidBase64;
    const out = try allocator.alloc(u8, needed);
    errdefer allocator.free(out);
    decoder.decode(out, encoded) catch return CryptoError.InvalidBase64;
    return out;
}

fn verifyEs256(signing_input: []const u8, sig_bytes: []const u8, pk: EcdsaP256.PublicKey) CryptoError!void {
    if (sig_bytes.len != EcdsaP256.Signature.encoded_length) return CryptoError.SignatureInvalid;
    const sig = EcdsaP256.Signature.fromBytes(sig_bytes[0..EcdsaP256.Signature.encoded_length].*);
    sig.verify(signing_input, pk) catch return CryptoError.SignatureInvalid;
}

fn verifyRs256(signing_input: []const u8, sig_bytes: []const u8, rsa: RsaKey) CryptoError!void {
    if (rsa.n_len < min_rsa_modulus_bytes or sig_bytes.len != rsa.n_len) return CryptoError.SignatureInvalid;
    const n_slice = rsa.n[0..rsa.n_len];
    const e_slice = rsa.e[0..rsa.e_len];
    const mod = Mod4096.fromBytes(n_slice, .big) catch return CryptoError.SignatureInvalid;
    const sig_fe = Mod4096.Fe.fromBytes(mod, sig_bytes, .big) catch return CryptoError.SignatureInvalid;
    const em_fe = mod.powWithEncodedPublicExponent(sig_fe, e_slice, .big) catch return CryptoError.SignatureInvalid;

    var em_buf: [512]u8 = undefined;
    const em = em_buf[0..rsa.n_len];
    em_fe.toBytes(em, .big) catch return CryptoError.SignatureInvalid;

    var expected_buf: [512]u8 = undefined;
    const expected = buildPkcs1v15Sha256(&expected_buf, rsa.n_len, signing_input) orelse {
        return CryptoError.SignatureInvalid;
    };
    if (!constantTimeEql(em, expected)) return CryptoError.SignatureInvalid;
}

fn buildPkcs1v15Sha256(buf: *[512]u8, em_len: usize, signing_input: []const u8) ?[]const u8 {
    const t_len = sha256_digest_info_prefix.len + Sha256.digest_length;
    if (em_len < t_len + 11 or em_len > buf.len) return null;
    const ps_len = em_len - t_len - 3;
    buf[0] = 0x00;
    buf[1] = 0x01;
    @memset(buf[2 .. 2 + ps_len], 0xFF);
    buf[2 + ps_len] = 0x00;
    const t_off = 3 + ps_len;
    @memcpy(buf[t_off .. t_off + sha256_digest_info_prefix.len], &sha256_digest_info_prefix);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(signing_input, &digest, .{});
    @memcpy(buf[t_off + sha256_digest_info_prefix.len .. em_len], &digest);
    return buf[0..em_len];
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| {
        diff |= x ^ y;
    }
    return diff == 0;
}

fn parseJwkItem(val: std.json.Value) ?KeyEntry {
    if (val != .object) return null;
    const obj = val.object;
    if (getString(obj, "use")) |use| {
        if (!std.mem.eql(u8, use, "sig")) return null;
    }
    const kid_str = getString(obj, "kid") orelse "";
    if (kid_str.len > max_kid_len) return null;
    const alg = if (getString(obj, "alg")) |a| (parseAlg(a) orelse return null) else null;
    const kty = getString(obj, "kty") orelse return null;

    const material: KeyMaterial = if (std.mem.eql(u8, kty, "RSA"))
        .{ .rsa = parseRsaJwk(obj) orelse return null }
    else if (std.mem.eql(u8, kty, "EC"))
        .{ .ec_p256 = parseEcJwk(obj) orelse return null }
    else
        return null;

    var entry: KeyEntry = .{ .alg = alg, .material = material };
    @memcpy(entry.kid[0..kid_str.len], kid_str);
    entry.kid_len = kid_str.len;
    return entry;
}

fn parseRsaJwk(obj: std.json.ObjectMap) ?RsaKey {
    const n_b64 = getString(obj, "n") orelse return null;
    const e_b64 = getString(obj, "e") orelse return null;
    var key: RsaKey = .{};
    key.n_len = decodeBase64UrlFixed(&key.n, n_b64) orelse return null;
    key.e_len = decodeBase64UrlFixed(&key.e, e_b64) orelse return null;
    if (key.n_len < min_rsa_modulus_bytes or key.e_len == 0) return null;
    if ((key.n[key.n_len - 1] & 1) == 0 or (key.e[key.e_len - 1] & 1) == 0) return null;
    if (key.e_len == 1 and key.e[0] < 3) return null;
    return key;
}

fn parseEcJwk(obj: std.json.ObjectMap) ?EcdsaP256.PublicKey {
    const crv = getString(obj, "crv") orelse return null;
    if (!std.mem.eql(u8, crv, "P-256")) return null;
    const x_b64 = getString(obj, "x") orelse return null;
    const y_b64 = getString(obj, "y") orelse return null;
    var sec1: [65]u8 = undefined;
    sec1[0] = 0x04;
    if ((decodeBase64UrlFixed(sec1[1..33], x_b64) orelse return null) != 32) return null;
    if ((decodeBase64UrlFixed(sec1[33..65], y_b64) orelse return null) != 32) return null;
    return EcdsaP256.PublicKey.fromSec1(&sec1) catch null;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}
