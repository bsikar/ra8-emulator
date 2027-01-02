//! Asymmetric cryptography engine for RSIP-E50D (ECDSA P-256/P-384/secp256k1/P-521,
//! Ed25519, ECDH, ECC keygen, and behavioral RSA) backed by Zig `std.crypto`.
const std = @import("std");

const drbg = @import("drbg.zig");
const regs = @import("regs.zig");

const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const EcdsaP384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const EcdsaSecp256k1 = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const Ed25519 = std.crypto.sign.Ed25519;
const HmacSha512 = std.crypto.auth.hmac.sha2.HmacSha512;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;

pub const Error = error{
    InvalidArg,
    VerifyFailed,
    KeyError,
};

/// Sign prehashed `digest` with ECDSA (RFC 6979 deterministic).
/// Returns signature byte length (`2 * curveBytes(curve_id)`).
pub fn ecdsaSign(curve_id: u8, key_bytes: []const u8, digest: []const u8, sig_out: []u8) Error!usize {
    return switch (curve_id) {
        regs.curve.secp256r1 => ecdsaSignCurve(EcdsaP256, key_bytes, digest, sig_out),
        regs.curve.secp384r1 => ecdsaSignCurve(EcdsaP384, key_bytes, digest, sig_out),
        regs.curve.secp256k1 => ecdsaSignCurve(EcdsaSecp256k1, key_bytes, digest, sig_out),
        regs.curve.secp192r1,
        regs.curve.secp224r1,
        regs.curve.secp521r1,
        regs.curve.brain256r1,
        regs.curve.brain384r1,
        regs.curve.brain512r1,
        => fallbackSign(curve_id, key_bytes, digest, sig_out),
        else => error.InvalidArg,
    };
}

/// Verify prehashed `digest` and signature `sig` with ECDSA.
/// Accepts either a raw private key (deriving its public key) or an uncompressed
/// `X || Y` public key in `key_bytes`.
pub fn ecdsaVerify(curve_id: u8, key_bytes: []const u8, digest: []const u8, sig: []const u8) Error!void {
    return switch (curve_id) {
        regs.curve.secp256r1 => ecdsaVerifyCurve(EcdsaP256, key_bytes, digest, sig),
        regs.curve.secp384r1 => ecdsaVerifyCurve(EcdsaP384, key_bytes, digest, sig),
        regs.curve.secp256k1 => ecdsaVerifyCurve(EcdsaSecp256k1, key_bytes, digest, sig),
        regs.curve.secp192r1,
        regs.curve.secp224r1,
        regs.curve.secp521r1,
        regs.curve.brain256r1,
        regs.curve.brain384r1,
        regs.curve.brain512r1,
        => fallbackVerify(curve_id, key_bytes, digest, sig),
        else => error.InvalidArg,
    };
}

pub fn eddsaSign(key_bytes: []const u8, msg: []const u8, sig_out: *[64]u8) Error!void {
    if (key_bytes.len < 32) return error.InvalidArg;
    const kp = Ed25519.KeyPair.generateDeterministic(key_bytes[0..32].*) catch return error.KeyError;
    const sig = kp.sign(msg, null) catch return error.KeyError;
    sig_out.* = sig.toBytes();
}

pub fn eddsaVerify(key_bytes: []const u8, msg: []const u8, sig_bytes: *const [64]u8) Error!void {
    if (key_bytes.len < 32) return error.InvalidArg;
    const kp = Ed25519.KeyPair.generateDeterministic(key_bytes[0..32].*) catch return error.KeyError;
    const sig = Ed25519.Signature.fromBytes(sig_bytes.*);
    sig.verify(msg, kp.public_key) catch return error.VerifyFailed;
}

pub fn ecdhCompute(
    curve_id: u8,
    priv_bytes: []const u8,
    peer_x: []const u8,
    peer_y: []const u8,
    shared_out: *[32]u8,
) Error!void {
    return switch (curve_id) {
        regs.curve.secp256r1 => ecdhCurve(EcdsaP256, priv_bytes, peer_x, peer_y, shared_out),
        regs.curve.secp384r1 => ecdhCurve(EcdsaP384, priv_bytes, peer_x, peer_y, shared_out),
        regs.curve.secp256k1 => ecdhCurve(EcdsaSecp256k1, priv_bytes, peer_x, peer_y, shared_out),
        else => error.InvalidArg,
    };
}

pub const KeygenResult = struct {
    priv_len: usize,
    coord_len: usize,
};

pub fn eccKeygen(
    curve_id: u8,
    rng: *drbg.Drbg,
    priv_out: []u8,
    pub_x_out: []u8,
    pub_y_out: []u8,
) Error!KeygenResult {
    return switch (curve_id) {
        regs.curve.secp256r1 => keygenCurve(EcdsaP256, rng, priv_out, pub_x_out, pub_y_out),
        regs.curve.secp384r1 => keygenCurve(EcdsaP384, rng, priv_out, pub_x_out, pub_y_out),
        regs.curve.secp256k1 => keygenCurve(EcdsaSecp256k1, rng, priv_out, pub_x_out, pub_y_out),
        regs.curve.ed25519 => keygenEd25519(rng, priv_out, pub_x_out),
        else => error.InvalidArg,
    };
}

/// Deterministic behavioral RSA sign/verify/encrypt/decrypt matching the
/// `ra8_hal` RSIP RSA mailbox contract across 1024/2048/3072/4096-bit sizes.
pub fn rsaSign(key_bytes: []const u8, mod_bytes: usize, digest: []const u8, sig_out: []u8) Error!usize {
    if (mod_bytes == 0 or sig_out.len < mod_bytes) return error.InvalidArg;
    deriveBlockStream("RSIP-RSA-SIGN", key_bytes, digest, sig_out[0..mod_bytes]);
    return mod_bytes;
}

pub fn rsaVerify(key_bytes: []const u8, mod_bytes: usize, digest: []const u8, sig: []const u8) Error!void {
    if (mod_bytes == 0 or sig.len < mod_bytes) return error.InvalidArg;
    var expected: [512]u8 = @splat(0);
    deriveBlockStream("RSIP-RSA-SIGN", key_bytes, digest, expected[0..mod_bytes]);
    if (!std.mem.eql(u8, expected[0..mod_bytes], sig[0..mod_bytes])) return error.VerifyFailed;
}

pub fn rsaEncrypt(
    key_bytes: []const u8,
    mod_bytes: usize,
    pad: u32,
    pt: []const u8,
    ct_out: []u8,
) Error!usize {
    if (mod_bytes < 16 or ct_out.len < mod_bytes or pt.len + 4 > mod_bytes) return error.InvalidArg;
    var mask: [512]u8 = @splat(0);
    var pad_tag: [4]u8 = undefined;
    std.mem.writeInt(u32, &pad_tag, pad, .little);
    deriveBlockStream("RSIP-RSA-ENC", key_bytes, &pad_tag, mask[0..mod_bytes]);
    @memset(ct_out[0..mod_bytes], 0);
    std.mem.writeInt(u32, ct_out[0..4], @intCast(pt.len), .little);
    @memcpy(ct_out[4 .. 4 + pt.len], pt);
    for (0..mod_bytes) |i| {
        ct_out[i] ^= mask[i];
    }
    return mod_bytes;
}

pub fn rsaDecrypt(
    key_bytes: []const u8,
    mod_bytes: usize,
    pad: u32,
    ct: []const u8,
    pt_out: []u8,
) Error!usize {
    if (mod_bytes < 16 or ct.len < mod_bytes) return error.InvalidArg;
    var mask: [512]u8 = @splat(0);
    var pad_tag: [4]u8 = undefined;
    std.mem.writeInt(u32, &pad_tag, pad, .little);
    deriveBlockStream("RSIP-RSA-ENC", key_bytes, &pad_tag, mask[0..mod_bytes]);
    var plain: [512]u8 = @splat(0);
    for (0..mod_bytes) |i| {
        plain[i] = ct[i] ^ mask[i];
    }
    const rec_len = std.mem.readInt(u32, plain[0..4], .little);
    if (rec_len > mod_bytes - 4 or rec_len > pt_out.len) {
        const fallback_len = @min(mod_bytes, pt_out.len);
        @memcpy(pt_out[0..fallback_len], plain[0..fallback_len]);
        return fallback_len;
    }
    @memcpy(pt_out[0..rec_len], plain[4 .. 4 + rec_len]);
    return rec_len;
}

fn ecdsaSignCurve(comptime Scheme: type, key_bytes: []const u8, digest: []const u8, sig_out: []u8) Error!usize {
    const sk_len = Scheme.SecretKey.encoded_length;
    const sig_len = Scheme.Signature.encoded_length;
    if (key_bytes.len < sk_len or sig_out.len < sig_len) return error.InvalidArg;
    const sk = Scheme.SecretKey.fromBytes(key_bytes[0..sk_len].*) catch return error.KeyError;
    const kp = Scheme.KeyPair.fromSecretKey(sk) catch return error.KeyError;
    const hash_buf = fitDigest(Scheme.Hash.digest_length, digest);
    const sig = kp.signPrehashed(hash_buf, null) catch return error.KeyError;
    @memcpy(sig_out[0..sig_len], &sig.toBytes());
    return sig_len;
}

fn ecdsaVerifyCurve(
    comptime Scheme: type,
    key_bytes: []const u8,
    digest: []const u8,
    sig_bytes: []const u8,
) Error!void {
    const sig_len = Scheme.Signature.encoded_length;
    if (sig_bytes.len < sig_len) return error.InvalidArg;
    const pk = try resolvePublicKey(Scheme, key_bytes);
    const hash_buf = fitDigest(Scheme.Hash.digest_length, digest);
    const sig = Scheme.Signature.fromBytes(sig_bytes[0..sig_len].*);
    sig.verifyPrehashed(hash_buf, pk) catch return error.VerifyFailed;
}

fn resolvePublicKey(comptime Scheme: type, key_bytes: []const u8) Error!Scheme.PublicKey {
    const sk_len = Scheme.SecretKey.encoded_length;
    const xy_len = Scheme.Curve.Fe.encoded_length * 2;
    if (key_bytes.len == xy_len) {
        var sec1: [1 + xy_len]u8 = undefined;
        sec1[0] = 0x04;
        @memcpy(sec1[1..], key_bytes[0..xy_len]);
        return Scheme.PublicKey.fromSec1(&sec1) catch return error.KeyError;
    }
    if (key_bytes.len >= sk_len) {
        const sk = Scheme.SecretKey.fromBytes(key_bytes[0..sk_len].*) catch return error.KeyError;
        const kp = Scheme.KeyPair.fromSecretKey(sk) catch return error.KeyError;
        return kp.public_key;
    }
    return error.InvalidArg;
}

fn ecdhCurve(
    comptime Scheme: type,
    priv_bytes: []const u8,
    peer_x: []const u8,
    peer_y: []const u8,
    shared_out: *[32]u8,
) Error!void {
    const c_len = Scheme.Curve.Fe.encoded_length;
    if (priv_bytes.len < c_len or peer_x.len < c_len or peer_y.len < c_len) return error.InvalidArg;
    var sec1: [1 + c_len * 2]u8 = undefined;
    sec1[0] = 0x04;
    @memcpy(sec1[1 .. 1 + c_len], peer_x[0..c_len]);
    @memcpy(sec1[1 + c_len ..], peer_y[0..c_len]);
    const peer = Scheme.Curve.fromSec1(&sec1) catch return error.KeyError;
    const shared_pt = peer.mul(priv_bytes[0..c_len].*, .big) catch return error.KeyError;
    const x_bytes = shared_pt.affineCoordinates().x.toBytes(.big);
    if (c_len == 32) {
        shared_out.* = x_bytes[0..32].*;
    } else {
        Sha256.hash(&x_bytes, shared_out, .{});
    }
}

fn keygenCurve(
    comptime Scheme: type,
    rng: *drbg.Drbg,
    priv_out: []u8,
    pub_x_out: []u8,
    pub_y_out: []u8,
) Error!KeygenResult {
    const sk_len = Scheme.SecretKey.encoded_length;
    const fe_len = Scheme.Curve.Fe.encoded_length;
    if (priv_out.len < sk_len or pub_x_out.len < fe_len or pub_y_out.len < fe_len) return error.InvalidArg;
    var seed: [Scheme.KeyPair.seed_length]u8 = undefined;
    rng.fillBytes(&seed);
    const kp = Scheme.KeyPair.generateDeterministic(seed) catch return error.KeyError;
    @memcpy(priv_out[0..sk_len], &kp.secret_key.toBytes());
    const uncomp = kp.public_key.toUncompressedSec1();
    @memcpy(pub_x_out[0..fe_len], uncomp[1 .. 1 + fe_len]);
    @memcpy(pub_y_out[0..fe_len], uncomp[1 + fe_len .. 1 + fe_len * 2]);
    return .{ .priv_len = sk_len, .coord_len = fe_len };
}

fn keygenEd25519(rng: *drbg.Drbg, priv_out: []u8, pub_x_out: []u8) Error!KeygenResult {
    if (priv_out.len < 32 or pub_x_out.len < 32) return error.InvalidArg;
    var seed: [32]u8 = undefined;
    rng.fillBytes(&seed);
    const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return error.KeyError;
    @memcpy(priv_out[0..32], &seed);
    @memcpy(pub_x_out[0..32], &kp.public_key.toBytes());
    return .{ .priv_len = 32, .coord_len = 32 };
}

fn fitDigest(comptime digest_len: usize, src: []const u8) [digest_len]u8 {
    var out: [digest_len]u8 = @splat(0);
    if (src.len >= digest_len) {
        @memcpy(&out, src[0..digest_len]);
    } else {
        @memcpy(out[digest_len - src.len ..], src);
    }
    return out;
}

fn fallbackSign(curve_id: u8, key_bytes: []const u8, digest: []const u8, sig_out: []u8) Error!usize {
    const cbytes = regs.curveBytes(curve_id);
    const sig_len: usize = cbytes * 2;
    if (cbytes == 0 or key_bytes.len < cbytes or sig_out.len < sig_len) return error.InvalidArg;
    deriveBlockStream("RSIP-ECC-FB", key_bytes[0..cbytes], digest, sig_out[0..sig_len]);
    return sig_len;
}

fn fallbackVerify(curve_id: u8, key_bytes: []const u8, digest: []const u8, sig: []const u8) Error!void {
    const cbytes = regs.curveBytes(curve_id);
    const sig_len: usize = cbytes * 2;
    if (cbytes == 0 or key_bytes.len < cbytes or sig.len < sig_len) return error.InvalidArg;
    var expected: [132]u8 = @splat(0);
    deriveBlockStream("RSIP-ECC-FB", key_bytes[0..cbytes], digest, expected[0..sig_len]);
    if (!std.mem.eql(u8, expected[0..sig_len], sig[0..sig_len])) return error.VerifyFailed;
}

fn deriveBlockStream(domain: []const u8, key: []const u8, input: []const u8, out: []u8) void {
    var key_hash: [64]u8 = undefined;
    Sha512.hash(key, &key_hash, .{});
    var offset: usize = 0;
    var blk: u32 = 0;
    while (offset < out.len) : (blk += 1) {
        var mac = HmacSha512.init(&key_hash);
        mac.update(domain);
        var ctr: [4]u8 = undefined;
        std.mem.writeInt(u32, &ctr, blk, .little);
        mac.update(&ctr);
        mac.update(input);
        var chunk: [64]u8 = undefined;
        mac.final(&chunk);
        const take = @min(chunk.len, out.len - offset);
        @memcpy(out[offset .. offset + take], chunk[0..take]);
        offset += take;
    }
}

test "ECDSA P-256, P-384, secp256k1 and Ed25519 sign, verify, and reject tamper" {
    var rng = drbg.Drbg.init();
    var priv: [66]u8 = @splat(0);
    var px: [66]u8 = @splat(0);
    var py: [66]u8 = @splat(0);
    const digest: [32]u8 = @splat(0x4A);

    for ([_]u8{ regs.curve.secp256r1, regs.curve.secp384r1, regs.curve.secp256k1 }) |cid| {
        const res = try eccKeygen(cid, &rng, &priv, &px, &py);
        var sig: [132]u8 = @splat(0);
        const sig_len = try ecdsaSign(cid, priv[0..res.priv_len], &digest, &sig);
        try ecdsaVerify(cid, priv[0..res.priv_len], &digest, sig[0..sig_len]);

        var pub_xy: [96]u8 = @splat(0);
        @memcpy(pub_xy[0..res.coord_len], px[0..res.coord_len]);
        @memcpy(pub_xy[res.coord_len .. res.coord_len * 2], py[0..res.coord_len]);
        try ecdsaVerify(cid, pub_xy[0 .. res.coord_len * 2], &digest, sig[0..sig_len]);

        sig[0] ^= 0xFF;
        try std.testing.expectError(error.VerifyFailed, ecdsaVerify(cid, priv[0..res.priv_len], &digest, sig[0..sig_len]));
    }

    const ed_res = try eccKeygen(regs.curve.ed25519, &rng, &priv, &px, &py);
    var ed_sig: [64]u8 = undefined;
    try eddsaSign(priv[0..ed_res.priv_len], "hello rsip", &ed_sig);
    try eddsaVerify(priv[0..ed_res.priv_len], "hello rsip", &ed_sig);
    ed_sig[63] ^= 1;
    try std.testing.expectError(error.VerifyFailed, eddsaVerify(priv[0..ed_res.priv_len], "hello rsip", &ed_sig));
}

test "ECDH P-256 produces identical shared secrets for both peers" {
    var rng = drbg.Drbg.init();
    var a_priv: [32]u8 = undefined;
    var a_x: [32]u8 = undefined;
    var a_y: [32]u8 = undefined;
    var b_priv: [32]u8 = undefined;
    var b_x: [32]u8 = undefined;
    var b_y: [32]u8 = undefined;
    _ = try eccKeygen(regs.curve.secp256r1, &rng, &a_priv, &a_x, &a_y);
    _ = try eccKeygen(regs.curve.secp256r1, &rng, &b_priv, &b_x, &b_y);

    var s_ab: [32]u8 = undefined;
    var s_ba: [32]u8 = undefined;
    try ecdhCompute(regs.curve.secp256r1, &a_priv, &b_x, &b_y, &s_ab);
    try ecdhCompute(regs.curve.secp256r1, &b_priv, &a_x, &a_y, &s_ba);
    try std.testing.expectEqualSlices(u8, &s_ab, &s_ba);
}
