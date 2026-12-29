//! Protected key handle sealing/unsealing (HUK-backed), AES-GCM key wrap/unwrap,
//! and HKDF / HUK / UID key derivation for RSIP-E50D.
const std = @import("std");

const aes = @import("aes.zig");
const regs = @import("regs.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const HmacSha384 = std.crypto.auth.hmac.sha2.HmacSha384;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const HkdfSha384 = std.crypto.kdf.hkdf.Hkdf(HmacSha384);
const HkdfSha512 = std.crypto.kdf.hkdf.HkdfSha512;

pub const default_huk: [32]u8 = "RA8-RSIP-E50D-HARDWARE-UNIQUE-KY".*;
pub const default_uid: [16]u8 = "RA8-RSIP-UID-001".*;

const seal_magic: u32 = 0x5253_4950;
pub const wrapped_blob_bytes: usize = 64;
const wrap_max_payload: usize = 40;

pub const Error = error{
    InvalidArg,
    TamperedHandle,
    AuthFailed,
};

pub const Unsealed = struct {
    bytes: [regs.handle_words.max * 4]u8 = @splat(0),
    len: usize = 0,
};

/// Seal raw key bytes into a HUK-authenticated protected handle body.
/// Footer layout at the last 4 words (`words - 4 .. words`):
///   [0] seal_magic ("RSIP")
///   [1] (cmd << 16) | raw_len
///   [2..4] 8-byte HMAC-SHA256 tag over (cmd, raw_len, encrypted payload)
pub fn sealHandle(
    huk: [32]u8,
    cmd: u32,
    raw: []const u8,
    out_words: []u32,
) Error!u32 {
    const total_words = regs.handleWordsFor(cmd);
    if (total_words < 4 or total_words > out_words.len) return error.InvalidArg;
    const body_cap: usize = (total_words - 4) * 4;
    if (raw.len > body_cap) return error.InvalidArg;

    var buf: [regs.handle_words.max * 4]u8 = @splat(0);
    @memcpy(buf[0..raw.len], raw);
    const iv = sealIv(huk, cmd, @intCast(raw.len));
    _ = aes.runAesCipher(.{ .aes256 = huk }, regs.aes_mode.ctr, false, iv, buf[0..body_cap], buf[0..body_cap]) catch
        return error.InvalidArg;

    const tag = sealTag(huk, cmd, @intCast(raw.len), buf[0..body_cap]);
    const payload_words = total_words - 4;
    for (0..payload_words) |w| {
        out_words[w] = std.mem.readInt(u32, buf[w * 4 ..][0..4], .little);
    }
    out_words[payload_words] = seal_magic;
    out_words[payload_words + 1] = ((cmd & 0xFFFF) << 16) | (@as(u32, @intCast(raw.len)) & 0xFFFF);
    out_words[payload_words + 2] = std.mem.readInt(u32, tag[0..4], .little);
    out_words[payload_words + 3] = std.mem.readInt(u32, tag[4..8], .little);
    return total_words;
}

/// Unseal a staged key handle. Supports both HUK-sealed handles (verifying the
/// MAC and rejecting tampered blobs) and raw unsealed handles passed directly
/// by `ra8_rsip_protected_ecdsa_sign`.
pub fn unsealHandle(huk: [32]u8, alg: u32, staged: []const u32) Error!Unsealed {
    const expected = regs.handleWordsFor(alg);
    if (expected >= 4 and staged.len >= expected and staged[expected - 4] == seal_magic) {
        return unsealProtected(huk, alg, staged[0..expected]);
    }
    var out: Unsealed = .{};
    const word_count = @min(staged.len, regs.handle_words.max);
    for (0..word_count) |w| {
        std.mem.writeInt(u32, out.bytes[w * 4 ..][0..4], staged[w], .little);
    }
    out.len = word_count * 4;
    return out;
}

fn unsealProtected(huk: [32]u8, alg: u32, words: []const u32) Error!Unsealed {
    const payload_words = words.len - 4;
    const meta = words[payload_words + 1];
    const stored_cmd = meta >> 16;
    const raw_len: usize = meta & 0xFFFF;
    const body_cap: usize = payload_words * 4;
    if (stored_cmd != (alg & 0xFFFF) or raw_len > body_cap) return error.TamperedHandle;

    var cipher: [regs.handle_words.max * 4]u8 = @splat(0);
    for (0..payload_words) |w| {
        std.mem.writeInt(u32, cipher[w * 4 ..][0..4], words[w], .little);
    }
    const want_tag = sealTag(huk, alg, @intCast(raw_len), cipher[0..body_cap]);
    var got_tag: [8]u8 = undefined;
    std.mem.writeInt(u32, got_tag[0..4], words[payload_words + 2], .little);
    std.mem.writeInt(u32, got_tag[4..8], words[payload_words + 3], .little);
    if (!std.crypto.timing_safe.eql([8]u8, want_tag, got_tag)) return error.TamperedHandle;

    var out: Unsealed = .{ .len = raw_len };
    const iv = sealIv(huk, alg, @intCast(raw_len));
    const k = aes.Key{ .aes256 = huk };
    _ = aes.runAesCipher(k, regs.aes_mode.ctr, true, iv, cipher[0..body_cap], out.bytes[0..body_cap]) catch
        return error.InvalidArg;
    return out;
}

/// Wrap `src_alg` + `src_raw` into a 64-byte AES-GCM authenticated key blob
/// under `kek` and 16-byte `iv` (`iv[0..12]` = nonce, `iv[12..16]` = AAD).
pub fn wrapBlob(
    kek: aes.Key,
    iv: [16]u8,
    src_alg: u32,
    src_raw: []const u8,
    blob_out: *[wrapped_blob_bytes]u8,
) Error!void {
    if (src_raw.len > wrap_max_payload) return error.InvalidArg;
    var plain: [48]u8 = @splat(0);
    std.mem.writeInt(u32, plain[0..4], src_alg, .little);
    std.mem.writeInt(u32, plain[4..8], @intCast(src_raw.len), .little);
    @memcpy(plain[8 .. 8 + src_raw.len], src_raw);

    var tag: [16]u8 = undefined;
    _ = aes.runAesGcm(kek, false, iv[0..12].*, iv[12..16], &plain, blob_out[0..48], @splat(0), &tag) catch
        return error.InvalidArg;
    @memcpy(blob_out[48..64], &tag);
}

pub const UnwrappedBlob = struct {
    alg: u32,
    raw: [wrap_max_payload]u8 = @splat(0),
    len: usize = 0,
};

/// Authenticate and unwrap a 64-byte wrapped key blob under `kek` + `iv`.
pub fn unwrapBlob(kek: aes.Key, iv: [16]u8, blob: *const [wrapped_blob_bytes]u8) Error!UnwrappedBlob {
    var plain: [48]u8 = undefined;
    var chk: [16]u8 = undefined;
    _ = aes.runAesGcm(kek, true, iv[0..12].*, iv[12..16], blob[0..48], &plain, blob[48..64].*, &chk) catch
        return error.AuthFailed;

    const alg = std.mem.readInt(u32, plain[0..4], .little);
    const len = std.mem.readInt(u32, plain[4..8], .little);
    if (regs.handleWordsFor(alg) == 0 or len > wrap_max_payload) return error.AuthFailed;
    var out: UnwrappedBlob = .{ .alg = alg, .len = len };
    @memcpy(out.raw[0..len], plain[8 .. 8 + len]);
    return out;
}

/// Derive key material for KDF opcodes (`HUK+label`, `UID+label`, HKDF-SHA256/384/512).
pub fn deriveKdf(
    op: u32,
    huk: [32]u8,
    uid: [16]u8,
    ikm: []const u8,
    salt: []const u8,
    label: []const u8,
    out: []u8,
) Error!void {
    if (out.len == 0) return error.InvalidArg;
    switch (op) {
        regs.kdf_op.huk_label => expandHkdf(HkdfSha256, &huk, salt, label, out),
        regs.kdf_op.uid_label => expandHkdf(HkdfSha256, &uid, salt, label, out),
        regs.kdf_op.hkdf_sha256 => expandHkdf(HkdfSha256, ikm, salt, label, out),
        regs.kdf_op.hkdf_sha384 => expandHkdf(HkdfSha384, ikm, salt, label, out),
        regs.kdf_op.hkdf_sha512 => expandHkdf(HkdfSha512, ikm, salt, label, out),
        else => return error.InvalidArg,
    }
}

fn expandHkdf(comptime Kdf: type, ikm: []const u8, salt: []const u8, info: []const u8, out: []u8) void {
    const prk = Kdf.extract(salt, ikm);
    Kdf.expand(out, info, prk);
}

fn sealIv(huk: [32]u8, cmd: u32, raw_len: u32) [16]u8 {
    var h = Sha256.init(.{});
    h.update(&huk);
    var meta: [8]u8 = undefined;
    std.mem.writeInt(u32, meta[0..4], cmd, .little);
    std.mem.writeInt(u32, meta[4..8], raw_len, .little);
    h.update(&meta);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest[0..16].*;
}

fn sealTag(huk: [32]u8, cmd: u32, raw_len: u32, cipher: []const u8) [8]u8 {
    var mac = HmacSha256.init(&huk);
    var meta: [8]u8 = undefined;
    std.mem.writeInt(u32, meta[0..4], cmd, .little);
    std.mem.writeInt(u32, meta[4..8], raw_len, .little);
    mac.update(&meta);
    mac.update(cipher);
    var full: [32]u8 = undefined;
    mac.final(&full);
    return full[0..8].*;
}

test "sealHandle and unsealHandle round-trip and reject tampering" {
    const raw = "0123456789ABCDEF".*;
    var words: [regs.handle_words.max]u32 = @splat(0);
    const n = try sealHandle(default_huk, regs.oem_cmd.aes128, &raw, &words);
    try std.testing.expectEqual(regs.handle_words.aes128, n);
    try std.testing.expect(!std.mem.eql(u8, &raw, std.mem.sliceAsBytes(words[0..4])));

    const unsealed = try unsealHandle(default_huk, regs.oem_cmd.aes128, words[0..n]);
    try std.testing.expectEqualSlices(u8, &raw, unsealed.bytes[0..unsealed.len]);

    words[0] ^= 1;
    try std.testing.expectError(error.TamperedHandle, unsealHandle(default_huk, regs.oem_cmd.aes128, words[0..n]));
}

test "wrapBlob and unwrapBlob authenticate under KEK and IV" {
    const kek: aes.Key = .{ .aes256 = @splat(0x33) };
    const iv: [16]u8 = @splat(0x55);
    const src_key = "AES128-SECRET-KY".*;
    var blob: [wrapped_blob_bytes]u8 = undefined;
    try wrapBlob(kek, iv, regs.oem_cmd.aes128, &src_key, &blob);

    const dec = try unwrapBlob(kek, iv, &blob);
    try std.testing.expectEqual(regs.oem_cmd.aes128, dec.alg);
    try std.testing.expectEqualSlices(u8, &src_key, dec.raw[0..dec.len]);

    var bad_blob = blob;
    bad_blob[10] ^= 0x80;
    try std.testing.expectError(error.AuthFailed, unwrapBlob(kek, iv, &bad_blob));

    const wrong_kek: aes.Key = .{ .aes256 = @splat(0x34) };
    try std.testing.expectError(error.AuthFailed, unwrapBlob(wrong_kek, iv, &blob));
}
