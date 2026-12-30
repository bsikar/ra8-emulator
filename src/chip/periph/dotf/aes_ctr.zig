//! DOTF AES-CTR keystream generation and decryption (HUM Ch 45.1 p 3048).
//!
//! Counter block format: `{IV[127:28], Address[31:4]}` (big-endian 128-bit
//! block, incremented per 16-byte XSPI line). Supports AES-128 and AES-256
//! via `std.crypto.core.aes` (and falls back cleanly for unset/192-bit keys
//! by using the first 16 key bytes when AES-192 is selected).
const std = @import("std");

const control = @import("control.zig");

const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

/// Build the 16-byte big-endian CTR counter block for `address`.
/// Counter = {IV[127:28], Address[31:4]} (HUM Ch 45.1 p 3048).
pub fn counterBlock(iv: [16]u8, address: u32) [16]u8 {
    var block = iv;
    const line: u32 = address >> 4;
    block[12] = (iv[12] & 0xF0) | @as(u8, @truncate((line >> 24) & 0x0F));
    block[13] = @truncate(line >> 16);
    block[14] = @truncate(line >> 8);
    block[15] = @truncate(line);
    return block;
}

/// Encrypt one 16-byte counter block into its keystream block.
pub fn keystreamBlock(key: [32]u8, key_size: control.KeySize, counter: [16]u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    switch (key_size) {
        .bits256 => {
            const ctx = Aes256.initEnc(key);
            ctx.encrypt(&out, &counter);
        },
        .bits128, .bits192 => {
            const ctx = Aes128.initEnc(key[0..16].*);
            ctx.encrypt(&out, &counter);
        },
        .unset => return @splat(0),
    }
    return out;
}

/// XOR `bytes` in place with the DOTF AES-CTR keystream starting at `address`.
pub fn decryptSlice(key: [32]u8, key_size: control.KeySize, iv: [16]u8, address: u32, bytes: []u8) void {
    if (key_size == .unset or bytes.len == 0) return;
    var cached_line: u32 = std.math.maxInt(u32);
    var ks: [16]u8 = @splat(0);
    for (bytes, 0..) |*slot, i| {
        const at = address +% @as(u32, @intCast(i));
        const line = at >> 4;
        if (line != cached_line) {
            ks = keystreamBlock(key, key_size, counterBlock(iv, at));
            cached_line = line;
        }
        slot.* ^= ks[at & 0xF];
    }
}

test "counterBlock packs IV[127:28] and Address[31:4] per HUM Ch 45.1" {
    const iv = [_]u8{
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1A, 0x1B, 0xA0, 0xFF, 0xFF, 0xFF,
    };
    const ctr = counterBlock(iv, 0x8000_1234);
    try std.testing.expectEqual(@as(u8, 0xA8), ctr[12]);
    try std.testing.expectEqual(@as(u8, 0x00), ctr[13]);
    try std.testing.expectEqual(@as(u8, 0x01), ctr[14]);
    try std.testing.expectEqual(@as(u8, 0x23), ctr[15]);
}

test "AES-128 and AES-256 CTR round-trip across a 16-byte line boundary" {
    var key: [32]u8 = undefined;
    for (&key, 0..) |*b, i| {
        b.* = @truncate(i * 7 + 3);
    }
    const iv: [16]u8 = @splat(0x5A);
    const plain = "Hello DOTF XIP AES-CTR world!!";
    for ([_]control.KeySize{ .bits128, .bits256 }) |ks| {
        var buf: [plain.len]u8 = plain.*;
        decryptSlice(key, ks, iv, 0x8000_0008, &buf);
        try std.testing.expect(!std.mem.eql(u8, plain, &buf));
        decryptSlice(key, ks, iv, 0x8000_0008, &buf);
        try std.testing.expectEqualStrings(plain, &buf);
    }
}
