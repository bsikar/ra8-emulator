//! Hash and HMAC primitives for RSIP-E50D backed by Zig `std.crypto`.
const std = @import("std");

const regs = @import("regs.zig");

const sha2 = std.crypto.hash.sha2;
const sha3 = std.crypto.hash.sha3;
const hmac = std.crypto.auth.hmac;

/// Compute digest for `alg` over `msg` into `out`. Returns digest byte count,
/// or null if `alg` is unsupported. For SHAKE128/256, fills `out.len` bytes.
pub fn computeHash(alg: u32, msg: []const u8, out: []u8) ?usize {
    return switch (alg) {
        regs.hash_alg.sha224 => runHash(sha2.Sha224, msg, out),
        regs.hash_alg.sha256 => runHash(sha2.Sha256, msg, out),
        regs.hash_alg.sha384 => runHash(sha2.Sha384, msg, out),
        regs.hash_alg.sha512 => runHash(sha2.Sha512, msg, out),
        regs.hash_alg.sha512_224 => runHash(sha2.Sha512_224, msg, out),
        regs.hash_alg.sha512_256 => runHash(sha2.Sha512_256, msg, out),
        regs.hash_alg.sha3_224 => runHash(sha3.Sha3_224, msg, out),
        regs.hash_alg.sha3_256 => runHash(sha3.Sha3_256, msg, out),
        regs.hash_alg.sha3_384 => runHash(sha3.Sha3_384, msg, out),
        regs.hash_alg.sha3_512 => runHash(sha3.Sha3_512, msg, out),
        regs.hash_alg.shake128 => runShake(sha3.Shake128, msg, out),
        regs.hash_alg.shake256 => runShake(sha3.Shake256, msg, out),
        else => null,
    };
}

/// Compute HMAC for `key_alg` over `msg` with `key` into `out`.
pub fn computeHmac(key_alg: u32, key: []const u8, msg: []const u8, out: []u8) ?usize {
    return switch (key_alg) {
        regs.oem_cmd.hmac_sha224 => runHmac(hmac.sha2.HmacSha224, key, msg, out),
        regs.oem_cmd.hmac_sha256 => runHmac(hmac.sha2.HmacSha256, key, msg, out),
        regs.oem_cmd.hmac_sha384 => runHmac(hmac.sha2.HmacSha384, key, msg, out),
        regs.oem_cmd.hmac_sha512 => runHmac(hmac.sha2.HmacSha512, key, msg, out),
        regs.oem_cmd.hmac_sha512_224 => runHmac(hmac.Hmac(sha2.Sha512_224), key, msg, out),
        regs.oem_cmd.hmac_sha512_256 => runHmac(hmac.Hmac(sha2.Sha512_256), key, msg, out),
        else => null,
    };
}

fn runHash(comptime Hasher: type, msg: []const u8, out: []u8) ?usize {
    if (out.len < Hasher.digest_length) return null;
    Hasher.hash(msg, out[0..Hasher.digest_length], .{});
    return Hasher.digest_length;
}

fn runShake(comptime Xof: type, msg: []const u8, out: []u8) usize {
    var st = Xof.init(.{});
    st.update(msg);
    st.squeeze(out);
    return out.len;
}

fn runHmac(comptime Mac: type, key: []const u8, msg: []const u8, out: []u8) ?usize {
    if (out.len < Mac.mac_length) return null;
    Mac.create(out[0..Mac.mac_length], msg, key);
    return Mac.mac_length;
}

test "SHA-256, SHA-384, SHA-512, and HMAC-SHA-256 match FIPS 180-4 and RFC 4231" {
    var out: [64]u8 = @splat(0);
    const n256 = computeHash(regs.hash_alg.sha256, "abc", &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 32), n256);
    var exp256: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&exp256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    try std.testing.expectEqualSlices(u8, &exp256, out[0..32]);

    const n384 = computeHash(regs.hash_alg.sha384, "abc", &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 48), n384);
    try std.testing.expectEqual(@as(u8, 0xCB), out[0]);
    try std.testing.expectEqual(@as(u8, 0xA7), out[47]);

    const n512 = computeHash(regs.hash_alg.sha512, "abc", &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 64), n512);
    try std.testing.expectEqual(@as(u8, 0xDD), out[0]);
    try std.testing.expectEqual(@as(u8, 0xAF), out[1]);

    const nmac = computeHmac(
        regs.oem_cmd.hmac_sha256,
        "Jefe",
        "what do ya want for nothing?",
        &out,
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 32), nmac);
    var exp_mac: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&exp_mac, "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843");
    try std.testing.expectEqualSlices(u8, &exp_mac, out[0..32]);
}
