//! Deterministic seeded DRBG/TRNG engine for the RSIP-E50D behavioral model.
//!
//! Backed by ChaCha20-IETF keyed on a 32-byte seed and a monotonic 64-bit
//! counter so every emulated run and snapshot restore produces a reproducible
//! entropy stream without touching host randomness.
const std = @import("std");

const ChaCha20 = std.crypto.stream.chacha.ChaCha20IETF;

pub const default_seed: [32]u8 = "RSIP-E50D-EMU-DRBG-DEFAULT-SEED!".*;

pub const Drbg = struct {
    seed: [32]u8 = default_seed,
    counter: u64 = 0,
    ctrl: u32 = 0,

    pub fn init() Drbg {
        return .{};
    }

    pub fn reseed(self: *Drbg, seed: [32]u8) void {
        self.seed = seed;
        self.counter = 0;
    }

    pub fn resetCounter(self: *Drbg) void {
        self.counter = 0;
    }

    /// Generate the next deterministic 32-bit entropy word and advance counter.
    pub fn nextWord(self: *Drbg) u32 {
        var nonce: [12]u8 = @splat(0);
        std.mem.writeInt(u64, nonce[0..8], self.counter, .little);
        var block: [4]u8 = undefined;
        ChaCha20.stream(&block, 0, self.seed, nonce);
        self.counter +%= 1;
        return std.mem.readInt(u32, &block, .little);
    }

    /// Fill `out` with deterministic bytes from the DRBG.
    pub fn fillBytes(self: *Drbg, out: []u8) void {
        var i: usize = 0;
        while (i < out.len) {
            const word = self.nextWord();
            var raw: [4]u8 = undefined;
            std.mem.writeInt(u32, &raw, word, .little);
            const take = @min(4, out.len - i);
            @memcpy(out[i .. i + take], raw[0..take]);
            i += take;
        }
    }
};

test "DRBG is deterministic across identical seeds and varies across words" {
    var a = Drbg.init();
    var b = Drbg.init();
    const w0 = a.nextWord();
    const w1 = a.nextWord();
    try std.testing.expect(w0 != 0);
    try std.testing.expect(w0 != w1);
    try std.testing.expectEqual(w0, b.nextWord());
    try std.testing.expectEqual(w1, b.nextWord());

    a.reseed("CUSTOM-TEST-SEED-FOR-RSIP-DRBG!!".*);
    try std.testing.expect(a.nextWord() != w0);
}
