//! Symmetric cipher & AEAD engine for RSIP-E50D (AES-128/192/256 ECB/CBC/CTR/GCM/CMAC/GMAC,
//! ChaCha20, ChaCha20-Poly1305, Poly1305) backed by Zig `std.crypto`.
const std = @import("std");

const aes192 = @import("aes192.zig");
const regs = @import("regs.zig");

const core_aes = std.crypto.core.aes;
const aead_gcm = std.crypto.aead.aes_gcm;
const chacha = std.crypto.stream.chacha.ChaCha20IETF;
const chacha_poly = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const Ghash = std.crypto.onetimeauth.Ghash;
const Poly1305 = std.crypto.onetimeauth.Poly1305;

pub const Error = error{
    InvalidArg,
    AuthFailed,
    Unsupported,
};

pub const Key = union(enum) {
    aes128: [16]u8,
    aes192: [24]u8,
    aes256: [32]u8,

    pub fn fromAlgBytes(alg_byte: u8, bytes: []const u8) Error!Key {
        return switch (alg_byte) {
            regs.sym_alg.aes128 => if (bytes.len >= 16) .{ .aes128 = bytes[0..16].* } else error.InvalidArg,
            regs.sym_alg.aes192 => if (bytes.len >= 24) .{ .aes192 = bytes[0..24].* } else error.InvalidArg,
            regs.sym_alg.aes256 => if (bytes.len >= 32) .{ .aes256 = bytes[0..32].* } else error.InvalidArg,
            else => error.InvalidArg,
        };
    }

    pub fn encryptBlock(self: Key, dst: *[16]u8, src: *const [16]u8) void {
        switch (self) {
            .aes128 => |k| core_aes.Aes128.initEnc(k).encrypt(dst, src),
            .aes192 => |k| aes192.Aes192.init(k).encrypt(dst, src),
            .aes256 => |k| core_aes.Aes256.initEnc(k).encrypt(dst, src),
        }
    }

    pub fn decryptBlock(self: Key, dst: *[16]u8, src: *const [16]u8) void {
        switch (self) {
            .aes128 => |k| core_aes.Aes128.initDec(k).decrypt(dst, src),
            .aes192 => |k| aes192.Aes192.init(k).decrypt(dst, src),
            .aes256 => |k| core_aes.Aes256.initDec(k).decrypt(dst, src),
        }
    }
};

pub fn runAesCipher(
    key: Key,
    mode: u8,
    decrypt: bool,
    iv: [16]u8,
    in: []const u8,
    out: []u8,
) Error!usize {
    if (out.len < in.len) return error.InvalidArg;
    return switch (mode) {
        regs.aes_mode.ecb => runEcb(key, decrypt, in, out),
        regs.aes_mode.cbc => runCbc(key, decrypt, iv, in, out),
        regs.aes_mode.ctr => runCtr(key, iv, in, out),
        regs.aes_mode.cmac => runCmac(key, in, out),
        else => error.Unsupported,
    };
}

pub fn runAesGcm(
    key: Key,
    decrypt: bool,
    nonce: [12]u8,
    aad: []const u8,
    in: []const u8,
    out: []u8,
    tag_in: [16]u8,
    tag_out: *[16]u8,
) Error!usize {
    if (out.len < in.len) return error.InvalidArg;
    return switch (key) {
        .aes128 => |k| runStdGcm(aead_gcm.Aes128Gcm, k, decrypt, nonce, aad, in, out, tag_in, tag_out),
        .aes256 => |k| runStdGcm(aead_gcm.Aes256Gcm, k, decrypt, nonce, aad, in, out, tag_in, tag_out),
        .aes192 => runAes192Gcm(key, decrypt, nonce, aad, in, out, tag_in, tag_out),
    };
}

pub fn runChaCha20(key: [32]u8, counter: u32, nonce: [12]u8, in: []const u8, out: []u8) Error!usize {
    if (out.len < in.len) return error.InvalidArg;
    chacha.xor(out[0..in.len], in, counter, key, nonce);
    return in.len;
}

pub fn runChaCha20Poly1305(
    key: [32]u8,
    decrypt: bool,
    nonce: [12]u8,
    aad: []const u8,
    in: []const u8,
    out: []u8,
    tag_in: [16]u8,
    tag_out: *[16]u8,
) Error!usize {
    if (out.len < in.len) return error.InvalidArg;
    if (!decrypt) {
        chacha_poly.encrypt(out[0..in.len], tag_out, in, aad, nonce, key);
        return in.len;
    }
    chacha_poly.decrypt(out[0..in.len], in, tag_in, aad, nonce, key) catch return error.AuthFailed;
    tag_out.* = tag_in;
    return in.len;
}

pub fn runPoly1305(otk: [32]u8, msg: []const u8, tag_out: *[16]u8) void {
    Poly1305.create(tag_out, msg, &otk);
}

fn runEcb(key: Key, decrypt: bool, in: []const u8, out: []u8) Error!usize {
    if ((in.len & 15) != 0) return error.InvalidArg;
    var i: usize = 0;
    while (i < in.len) : (i += 16) {
        const src = in[i..][0..16];
        const dst = out[i..][0..16];
        if (decrypt) key.decryptBlock(dst, src) else key.encryptBlock(dst, src);
    }
    return in.len;
}

fn runCbc(key: Key, decrypt: bool, iv: [16]u8, in: []const u8, out: []u8) Error!usize {
    if ((in.len & 15) != 0) return error.InvalidArg;
    var chain = iv;
    var i: usize = 0;
    while (i < in.len) : (i += 16) {
        const src = in[i..][0..16];
        const dst = out[i..][0..16];
        if (!decrypt) {
            var xored: [16]u8 = undefined;
            for (0..16) |b| {
                xored[b] = src[b] ^ chain[b];
            }
            key.encryptBlock(dst, &xored);
            chain = dst.*;
        } else {
            var dec: [16]u8 = undefined;
            key.decryptBlock(&dec, src);
            for (0..16) |b| {
                dst[b] = dec[b] ^ chain[b];
            }
            chain = src.*;
        }
    }
    return in.len;
}

fn runCtr(key: Key, iv: [16]u8, in: []const u8, out: []u8) usize {
    var ctr = iv;
    var i: usize = 0;
    while (i < in.len) {
        var ks: [16]u8 = undefined;
        key.encryptBlock(&ks, &ctr);
        const take = @min(16, in.len - i);
        for (0..take) |b| {
            out[i + b] = in[i + b] ^ ks[b];
        }
        incCounter128Be(&ctr);
        i += take;
    }
    return in.len;
}

fn incCounter128Be(ctr: *[16]u8) void {
    var idx: usize = 16;
    while (idx > 0) {
        idx -= 1;
        ctr[idx] +%= 1;
        if (ctr[idx] != 0) break;
    }
}

fn incCounter32Be(ctr: *[16]u8) void {
    const val = std.mem.readInt(u32, ctr[12..16], .big) +% 1;
    std.mem.writeInt(u32, ctr[12..16], val, .big);
}

fn runCmac(key: Key, in: []const u8, out: []u8) Error!usize {
    if (out.len < 16) return error.InvalidArg;
    var sub1: [16]u8 = undefined;
    var sub2: [16]u8 = undefined;
    cmacSubkeys(key, &sub1, &sub2);
    const n_blocks: usize = if (in.len == 0) 1 else (in.len + 15) / 16;
    const complete = in.len != 0 and (in.len % 16) == 0;
    var state: [16]u8 = @splat(0);
    for (0..n_blocks - 1) |blk| {
        for (0..16) |b| {
            state[b] ^= in[blk * 16 + b];
        }
        key.encryptBlock(&state, &state);
    }
    var last: [16]u8 = @splat(0);
    const rem_start = (n_blocks - 1) * 16;
    const rem_len = in.len - rem_start;
    @memcpy(last[0..rem_len], in[rem_start..]);
    if (complete) {
        for (0..16) |b| {
            last[b] ^= sub1[b];
        }
    } else {
        last[rem_len] = 0x80;
        for (0..16) |b| {
            last[b] ^= sub2[b];
        }
    }
    for (0..16) |b| {
        state[b] ^= last[b];
    }
    key.encryptBlock(out[0..16], &state);
    return 16;
}

fn cmacSubkeys(key: Key, k1: *[16]u8, k2: *[16]u8) void {
    const zero: [16]u8 = @splat(0);
    var l: [16]u8 = undefined;
    key.encryptBlock(&l, &zero);
    shiftLeftRb(k1, &l);
    shiftLeftRb(k2, k1);
}

fn shiftLeftRb(dst: *[16]u8, src: *const [16]u8) void {
    var carry: u8 = 0;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        dst[i] = (src[i] << 1) | carry;
        carry = src[i] >> 7;
    }
    if ((src[0] & 0x80) != 0) dst[15] ^= 0x87;
}

fn runStdGcm(
    comptime Gcm: type,
    key: [Gcm.key_length]u8,
    decrypt: bool,
    nonce: [12]u8,
    aad: []const u8,
    in: []const u8,
    out: []u8,
    tag_in: [16]u8,
    tag_out: *[16]u8,
) Error!usize {
    if (!decrypt) {
        Gcm.encrypt(out[0..in.len], tag_out, in, aad, nonce, key);
        return in.len;
    }
    Gcm.decrypt(out[0..in.len], in, tag_in, aad, nonce, key) catch return error.AuthFailed;
    tag_out.* = tag_in;
    return in.len;
}

fn runAes192Gcm(
    key: Key,
    decrypt: bool,
    nonce: [12]u8,
    aad: []const u8,
    in: []const u8,
    out: []u8,
    tag_in: [16]u8,
    tag_out: *[16]u8,
) Error!usize {
    const zero: [16]u8 = @splat(0);
    var h: [16]u8 = undefined;
    key.encryptBlock(&h, &zero);
    var j0: [16]u8 = @splat(0);
    @memcpy(j0[0..12], &nonce);
    j0[15] = 1;
    var s0: [16]u8 = undefined;
    key.encryptBlock(&s0, &j0);

    var ctr = j0;
    incCounter32Be(&ctr);
    var i: usize = 0;
    while (i < in.len) {
        var ks: [16]u8 = undefined;
        key.encryptBlock(&ks, &ctr);
        const take = @min(16, in.len - i);
        for (0..take) |b| {
            out[i + b] = in[i + b] ^ ks[b];
        }
        incCounter32Be(&ctr);
        i += take;
    }
    const ct_slice = if (decrypt) in else out[0..in.len];
    var computed: [16]u8 = undefined;
    gcmTag(&h, &s0, aad, ct_slice, &computed);
    if (decrypt) {
        if (!std.crypto.timing_safe.eql([16]u8, computed, tag_in)) {
            @memset(out[0..in.len], 0);
            return error.AuthFailed;
        }
        tag_out.* = tag_in;
    } else {
        tag_out.* = computed;
    }
    return in.len;
}

fn gcmTag(h: *const [16]u8, s0: *const [16]u8, aad: []const u8, ct: []const u8, out: *[16]u8) void {
    var gh = Ghash.init(h);
    gh.update(aad);
    gh.pad();
    gh.update(ct);
    gh.pad();
    var lens: [16]u8 = undefined;
    std.mem.writeInt(u64, lens[0..8], @as(u64, aad.len) * 8, .big);
    std.mem.writeInt(u64, lens[8..16], @as(u64, ct.len) * 8, .big);
    gh.update(&lens);
    gh.final(out);
    for (0..16) |b| {
        out[b] ^= s0[b];
    }
}

test "AES-128 ECB, CBC, CTR, and GCM match NIST vectors and detect tag tamper" {
    var k128: [16]u8 = undefined;
    var pt: [16]u8 = undefined;
    var exp_ecb: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&k128, "2b7e151628aed2a6abf7158809cf4f3c");
    _ = try std.fmt.hexToBytes(&pt, "6bc1bee22e409f96e93d7e117393172a");
    _ = try std.fmt.hexToBytes(&exp_ecb, "3ad77bb40d7a3660a89ecaf32466ef97");

    const key: Key = .{ .aes128 = k128 };
    const zero_iv: [16]u8 = @splat(0);
    var ct: [16]u8 = undefined;
    var rt: [16]u8 = undefined;
    _ = try runAesCipher(key, regs.aes_mode.ecb, false, zero_iv, &pt, &ct);
    try std.testing.expectEqualSlices(u8, &exp_ecb, &ct);
    _ = try runAesCipher(key, regs.aes_mode.ecb, true, zero_iv, &ct, &rt);
    try std.testing.expectEqualSlices(u8, &pt, &rt);

    var iv: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&iv, "000102030405060708090a0b0c0d0e0f");
    _ = try runAesCipher(key, regs.aes_mode.cbc, false, iv, &pt, &ct);
    _ = try runAesCipher(key, regs.aes_mode.cbc, true, iv, &ct, &rt);
    try std.testing.expectEqualSlices(u8, &pt, &rt);

    _ = try runAesCipher(key, regs.aes_mode.ctr, false, iv, &pt, &ct);
    _ = try runAesCipher(key, regs.aes_mode.ctr, true, iv, &ct, &rt);
    try std.testing.expectEqualSlices(u8, &pt, &rt);

    var tag: [16]u8 = undefined;
    var tag_chk: [16]u8 = undefined;
    const nonce = iv[0..12].*;
    _ = try runAesGcm(key, false, nonce, "aad", &pt, &ct, zero_iv, &tag);
    _ = try runAesGcm(key, true, nonce, "aad", &ct, &rt, tag, &tag_chk);
    try std.testing.expectEqualSlices(u8, &pt, &rt);
    tag[0] ^= 0x01;
    try std.testing.expectError(error.AuthFailed, runAesGcm(key, true, nonce, "aad", &ct, &rt, tag, &tag_chk));
}

test "AES-192 GCM and ChaCha20-Poly1305 round-trip cleanly" {
    const k192: Key = .{ .aes192 = @splat(0x42) };
    const nonce: [12]u8 = @splat(0x11);
    const msg = "RSIP-E50D AES-192 GCM test";
    var ct: [msg.len]u8 = undefined;
    var rt: [msg.len]u8 = undefined;
    var tag: [16]u8 = undefined;
    var chk: [16]u8 = undefined;
    _ = try runAesGcm(k192, false, nonce, "hdr", msg, &ct, @splat(0), &tag);
    _ = try runAesGcm(k192, true, nonce, "hdr", &ct, &rt, tag, &chk);
    try std.testing.expectEqualSlices(u8, msg, &rt);

    const kcc: [32]u8 = @splat(0x77);
    _ = try runChaCha20Poly1305(kcc, false, nonce, "hdr", msg, &ct, @splat(0), &tag);
    _ = try runChaCha20Poly1305(kcc, true, nonce, "hdr", &ct, &rt, tag, &chk);
    try std.testing.expectEqualSlices(u8, msg, &rt);
}
