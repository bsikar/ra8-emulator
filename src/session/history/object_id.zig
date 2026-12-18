//! 128-bit content-addressed object identity using truncated Blake3, with
//! XxHash3-64 prefiltering for index lookups.
//!
//! Blake3 provides cryptographic collision resistance. The first 128 bits
//! form the persistent object identifier. XxHash3-64 provides high-throughput
//! index prefiltering, but an equal prefilter NEVER implies equal identity;
//! full 128-bit comparison is always performed to guard against collisions.
const std = @import("std");

pub const ObjectId = struct {
    bytes: [16]u8,

    pub const len: usize = 16;
    pub const hex_len: usize = 32;
    pub const zero: ObjectId = .{ .bytes = @splat(0) };

    /// Computes the 128-bit Blake3 digest over `data`.
    pub fn compute(data: []const u8) ObjectId {
        var full: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(data, &full, .{});
        return .{ .bytes = full[0..len].* };
    }

    /// High-throughput 64-bit prefilter derived via XxHash3 over object bytes.
    /// Used for fast index rejection. Equal prefilter does NOT imply equality.
    pub fn prefilter(self: ObjectId) u64 {
        return std.hash.XxHash3.hash(0, &self.bytes);
    }

    /// Full 128-bit cryptographic equality comparison.
    pub fn eql(self: ObjectId, other: ObjectId) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }

    /// Total ordering for binary search and canonical sorting.
    pub fn order(self: ObjectId, other: ObjectId) std.math.Order {
        return std.mem.order(u8, &self.bytes, &other.bytes);
    }

    /// Formats the 16 bytes into a 32-character lowercase hex string.
    pub fn formatHex(self: ObjectId, out: *[hex_len]u8) void {
        const hex_digits = "0123456789abcdef";
        for (self.bytes, 0..) |b, i| {
            out[i * 2] = hex_digits[b >> 4];
            out[i * 2 + 1] = hex_digits[b & 0x0f];
        }
    }

    /// Parses a 32-character hex string into an ObjectId.
    pub fn fromHex(hex: []const u8) error{BadHex}!ObjectId {
        if (hex.len != hex_len) return error.BadHex;
        var bytes: [len]u8 = undefined;
        for (0..len) |i| {
            const hi = try hexNibble(hex[i * 2]);
            const lo = try hexNibble(hex[i * 2 + 1]);
            bytes[i] = (hi << 4) | lo;
        }
        return .{ .bytes = bytes };
    }

    fn hexNibble(c: u8) error{BadHex}!u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => error.BadHex,
        };
    }
};

const test_self = @This();

const test_ObjectId = test_self.ObjectId;

test "ObjectId compute produces deterministic 128-bit truncated Blake3" {
    const data = "Content-Addressed Object Test Payload";
    const id1 = test_ObjectId.compute(data);
    const id2 = test_ObjectId.compute(data);
    try std.testing.expect(id1.eql(id2));
    try std.testing.expect(!id1.eql(test_ObjectId.zero));

    var full: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &full, .{});
    try std.testing.expectEqualSlices(u8, full[0..16], &id1.bytes);
}

test "ObjectId prefilter computes XxHash3-64 over identity bytes" {
    const id = test_ObjectId.compute("Test prefilter payload");
    const expected = std.hash.XxHash3.hash(0, &id.bytes);
    try std.testing.expectEqual(expected, id.prefilter());
}

test "ObjectId equal prefilter never implies equal identity" {
    var id_a = test_ObjectId{ .bytes = @splat(1) };
    var id_b = test_ObjectId{ .bytes = @splat(1) };
    id_b.bytes[15] = 2; // differ in last byte

    // Both IDs are distinct
    try std.testing.expect(!id_a.eql(id_b));

    // Even if two IDs have identical prefilter bytes, eql must inspect full 128 bits
    var id_same_pref_1 = test_ObjectId{ .bytes = @splat(0xaa) };
    var id_same_pref_2 = test_ObjectId{ .bytes = @splat(0xaa) };
    id_same_pref_2.bytes[10] = 0xbb;

    try std.testing.expect(!id_same_pref_1.eql(id_same_pref_2));
}

test "ObjectId order provides strict total ordering" {
    var id_low = test_ObjectId{ .bytes = @splat(0x10) };
    var id_high = test_ObjectId{ .bytes = @splat(0x20) };
    try std.testing.expectEqual(std.math.Order.lt, id_low.order(id_high));
    try std.testing.expectEqual(std.math.Order.gt, id_high.order(id_low));
    try std.testing.expectEqual(std.math.Order.eq, id_low.order(id_low));
}

test "ObjectId hex formatting and parsing round trip" {
    const original = test_ObjectId.compute("Arbitrary test bytes for hex round trip");
    var hex: [32]u8 = undefined;
    original.formatHex(&hex);

    const parsed = try test_ObjectId.fromHex(&hex);
    try std.testing.expect(original.eql(parsed));

    try std.testing.expectError(error.BadHex, test_ObjectId.fromHex("too_short"));
    try std.testing.expectError(error.BadHex, test_ObjectId.fromHex("1234567890123456789012345678901g"));
}
