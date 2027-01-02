//! Compact FIPS-197 AES-192 single-block cipher for RSIP-E50D (Zig's
//! `std.crypto.core.aes` provides Aes128 and Aes256 only).
const std = @import("std");

const sbox = [256]u8{
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
};

const inv_sbox: [256]u8 = blk: {
    var tbl: [256]u8 = undefined;
    for (sbox, 0..) |v, i| {
        tbl[v] = @intCast(i);
    }
    break :blk tbl;
};

const rcon = [8]u8{ 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80 };

pub const Aes192 = struct {
    pub const key_bits: usize = 192;
    pub const block = struct {
        pub const block_length: usize = 16;
    };

    round_keys: [13][16]u8,

    pub fn init(key: [24]u8) Aes192 {
        var words: [52][4]u8 = undefined;
        for (0..6) |i| {
            words[i] = key[i * 4 ..][0..4].*;
        }
        for (6..52) |i| {
            const prev = words[i - 1];
            const temp: [4]u8 = if (i % 6 == 0)
                .{ sbox[prev[1]] ^ rcon[i / 6 - 1], sbox[prev[2]], sbox[prev[3]], sbox[prev[0]] }
            else
                prev;
            for (0..4) |b| {
                words[i][b] = words[i - 6][b] ^ temp[b];
            }
        }
        var rk: [13][16]u8 = undefined;
        for (0..13) |r| {
            for (0..4) |w| {
                rk[r][w * 4 ..][0..4].* = words[r * 4 + w];
            }
        }
        return .{ .round_keys = rk };
    }

    pub fn encrypt(self: Aes192, dst: *[16]u8, src: *const [16]u8) void {
        var s = src.*;
        addRoundKey(&s, &self.round_keys[0]);
        for (1..12) |r| {
            subAndShift(&s);
            mixColumns(&s);
            addRoundKey(&s, &self.round_keys[r]);
        }
        subAndShift(&s);
        addRoundKey(&s, &self.round_keys[12]);
        dst.* = s;
    }

    pub fn decrypt(self: Aes192, dst: *[16]u8, src: *const [16]u8) void {
        var s = src.*;
        addRoundKey(&s, &self.round_keys[12]);
        var r: usize = 11;
        while (r >= 1) : (r -= 1) {
            invShiftAndSub(&s);
            addRoundKey(&s, &self.round_keys[r]);
            invMixColumns(&s);
        }
        invShiftAndSub(&s);
        addRoundKey(&s, &self.round_keys[0]);
        dst.* = s;
    }
};

fn addRoundKey(s: *[16]u8, rk: *const [16]u8) void {
    for (0..16) |i| {
        s[i] ^= rk[i];
    }
}

fn subAndShift(s: *[16]u8) void {
    const t = s.*;
    const perm = [16]u8{ 0, 5, 10, 15, 4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11 };
    for (perm, 0..) |src_idx, dst_idx| {
        s[dst_idx] = sbox[t[src_idx]];
    }
}

fn invShiftAndSub(s: *[16]u8) void {
    const t = s.*;
    const perm = [16]u8{ 0, 13, 10, 7, 4, 1, 14, 11, 8, 5, 2, 15, 12, 9, 6, 3 };
    for (perm, 0..) |src_idx, dst_idx| {
        s[dst_idx] = inv_sbox[t[src_idx]];
    }
}

fn xtime(x: u8) u8 {
    return (x << 1) ^ (if ((x & 0x80) != 0) @as(u8, 0x1B) else 0);
}

fn gmul(a: u8, b: u8) u8 {
    var x = a;
    var y = b;
    var acc: u8 = 0;
    for (0..8) |_| {
        if ((y & 1) != 0) acc ^= x;
        x = xtime(x);
        y >>= 1;
    }
    return acc;
}

fn mixColumns(s: *[16]u8) void {
    for (0..4) |c| {
        const i = c * 4;
        const a0 = s[i];
        const a1 = s[i + 1];
        const a2 = s[i + 2];
        const a3 = s[i + 3];
        s[i] = gmul(a0, 2) ^ gmul(a1, 3) ^ a2 ^ a3;
        s[i + 1] = a0 ^ gmul(a1, 2) ^ gmul(a2, 3) ^ a3;
        s[i + 2] = a0 ^ a1 ^ gmul(a2, 2) ^ gmul(a3, 3);
        s[i + 3] = gmul(a0, 3) ^ a1 ^ a2 ^ gmul(a3, 2);
    }
}

fn invMixColumns(s: *[16]u8) void {
    for (0..4) |c| {
        const i = c * 4;
        const a0 = s[i];
        const a1 = s[i + 1];
        const a2 = s[i + 2];
        const a3 = s[i + 3];
        s[i] = gmul(a0, 14) ^ gmul(a1, 11) ^ gmul(a2, 13) ^ gmul(a3, 9);
        s[i + 1] = gmul(a0, 9) ^ gmul(a1, 14) ^ gmul(a2, 11) ^ gmul(a3, 13);
        s[i + 2] = gmul(a0, 13) ^ gmul(a1, 9) ^ gmul(a2, 14) ^ gmul(a3, 11);
        s[i + 3] = gmul(a0, 11) ^ gmul(a1, 13) ^ gmul(a2, 9) ^ gmul(a3, 14);
    }
}

test "AES-192 matches NIST FIPS-197 Appendix C.2 vector" {
    var key: [24]u8 = undefined;
    var pt: [16]u8 = undefined;
    var exp_ct: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&key, "000102030405060708090a0b0c0d0e0f1011121314151617");
    _ = try std.fmt.hexToBytes(&pt, "00112233445566778899aabbccddeeff");
    _ = try std.fmt.hexToBytes(&exp_ct, "dda97ca4864cdfe06eaf70a0ec0d7191");

    const ctx = Aes192.init(key);
    var ct: [16]u8 = undefined;
    var rt: [16]u8 = undefined;
    ctx.encrypt(&ct, &pt);
    try std.testing.expectEqualSlices(u8, &exp_ct, &ct);
    ctx.decrypt(&rt, &ct);
    try std.testing.expectEqualSlices(u8, &pt, &rt);
}
