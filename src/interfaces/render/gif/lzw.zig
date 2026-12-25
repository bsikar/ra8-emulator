//! GIF LZW over 8-bit palette indices: codes widen from 9 to 12 bits and the
//! table clears when it reaches 4096 entries, as the GIF89a spec describes.
const std = @import("std");

const lzw_decode = @import("lzw_decode.zig");

pub const min_code_size: u8 = 8;
const clear: u16 = 256;
const end: u16 = 257;
const first_free: u16 = 258;
const max_codes: u16 = 4096;
const max_width: u4 = 12;

const table_bits: u5 = 13;
const hash_shift: u5 = 19;
const table_size: usize = 1 << table_bits;
const table_mask: usize = table_size - 1;

/// L1-resident 8192-slot open-addressed dictionary (32 KiB, load <= 0.47).
/// Each u32 packs `(key:20 << 12) | code:12`; since all inserted codes are
/// >= `first_free` (258), `0` serves as the empty sentinel with zero extra storage.
const Dict = struct {
    slots: [table_size]u32 = @splat(0),

    inline fn hash(key: u32) usize {
        return @intCast(((key *% 0x9E37_79B1) >> hash_shift) & table_mask);
    }

    inline fn clearTable(self: *Dict) void {
        @memset(&self.slots, 0);
    }

    /// Look up `key`; returns its code if present, or null and the empty slot index.
    inline fn find(self: *const Dict, key: u32) struct { code: ?u16, slot: usize } {
        const key_shifted = key << 12;
        var idx = hash(key);
        while (true) {
            const entry = self.slots[idx];
            if (entry == 0) return .{ .code = null, .slot = idx };
            if ((entry & 0xFFFF_F000) == key_shifted) return .{ .code = @intCast(entry & 0xFFF), .slot = idx };
            idx = (idx + 1) & table_mask;
        }
    }

    inline fn insertAt(self: *Dict, slot: usize, key: u32, code: u16) void {
        self.slots[slot] = (key << 12) | code;
    }
};

/// Packs codes least significant bit first into a local stack buffer,
/// flushing in chunks to avoid per-byte ArrayList growth checks.
const BitSink = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    bits: u64 = 0,
    count: u6 = 0,
    buf: [256]u8 = undefined,
    len: usize = 0,

    inline fn put(self: *BitSink, code: u16, width: u4) !void {
        self.bits |= @as(u64, code) << self.count;
        self.count += width;
        if (self.count >= 32) {
            try self.drain4();
        }
    }

    fn drain4(self: *BitSink) !void {
        if (self.len + 4 > self.buf.len) {
            try self.out.appendSlice(self.gpa, self.buf[0..self.len]);
            self.len = 0;
        }
        std.mem.writeInt(u32, self.buf[self.len..][0..4], @truncate(self.bits), .little);
        self.len += 4;
        self.bits >>= 32;
        self.count -= 32;
    }

    fn flush(self: *BitSink) !void {
        if (self.len + 8 > self.buf.len) {
            try self.out.appendSlice(self.gpa, self.buf[0..self.len]);
            self.len = 0;
        }
        while (self.count >= 8) {
            self.buf[self.len] = @truncate(self.bits);
            self.len += 1;
            self.bits >>= 8;
            self.count -= 8;
        }
        if (self.count != 0) {
            self.buf[self.len] = @truncate(self.bits);
            self.len += 1;
        }
        if (self.len != 0) {
            try self.out.appendSlice(self.gpa, self.buf[0..self.len]);
            self.len = 0;
        }
        self.bits = 0;
        self.count = 0;
    }
};

/// The width the decoder will read the next code at, once it has caught up
/// with `next` table entries.
fn widen(width: u4, next: u16) u4 {
    return if (width < max_width and next == (@as(u16, 1) << width)) width + 1 else width;
}

/// Appends the LZW code stream for `indices` (clear first, end last) to `out`.
pub fn encode(allocator: std.mem.Allocator, indices: []const u8, out: *std.ArrayList(u8)) !void {
    var dict = Dict{};
    var sink: BitSink = .{ .gpa = allocator, .out = out };
    var width: u4 = 9;
    var next: u16 = first_free;
    try sink.put(clear, width);
    if (indices.len == 0) {
        try sink.put(end, width);
        return sink.flush();
    }
    var prefix: u16 = indices[0];
    for (indices[1..]) |byte| {
        const key = (@as(u32, prefix) << 8) | byte;
        const hit = dict.find(key);
        if (hit.code) |code| {
            prefix = code;
            continue;
        }
        try sink.put(prefix, width);
        if (next == max_codes) {
            try sink.put(clear, width);
            dict.clearTable();
            next = first_free;
            width = 9;
        } else {
            width = widen(width, next);
            dict.insertAt(hit.slot, key, next);
            next += 1;
        }
        prefix = byte;
    }
    try sink.put(prefix, width);
    if (next < max_codes) width = widen(width, next);
    try sink.put(end, width);
    try sink.flush();
}

fn roundTrip(indices: []const u8) !usize {
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(std.testing.allocator);
    try encode(std.testing.allocator, indices, &encoded);
    const decoded = try lzw_decode.decode(std.testing.allocator, encoded.items);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, indices, decoded);
    return encoded.items.len;
}

test "LZW round-trips empty, short and repeating inputs" {
    _ = try roundTrip(&.{});
    _ = try roundTrip(&.{7});
    _ = try roundTrip("TOBEORNOTTOBEORTOBEORNOT");
    // A run of one value takes the code-equals-next path on every new entry.
    _ = try roundTrip(&(@as([5000]u8, @splat(0x41))));
}

test "LZW widens past 9 bits and clears the table at 4096 codes" {
    const indices = try std.testing.allocator.alloc(u8, 40_000);
    defer std.testing.allocator.free(indices);
    var prng = std.Random.DefaultPrng.init(0x5eed_0583);
    prng.random().bytes(indices);
    const size = try roundTrip(indices);
    // Random bytes barely compress, so this many codes forces several clears.
    try std.testing.expect(size > indices.len);
}

test "a flat 1024x600 frame encodes to a few KB" {
    const indices = try std.testing.allocator.alloc(u8, 1024 * 600);
    defer std.testing.allocator.free(indices);
    @memset(indices, 0xE0);
    const size = try roundTrip(indices);
    try std.testing.expect(size < 4096);
}

test "the stream starts with clear and is deterministic" {
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(std.testing.allocator);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(std.testing.allocator);
    try encode(std.testing.allocator, "abcabcabc", &a);
    try encode(std.testing.allocator, "abcabcabc", &b);
    try std.testing.expectEqualSlices(u8, a.items, b.items);
    try std.testing.expectEqual(clear, @as(u16, a.items[0]) | (@as(u16, a.items[1] & 1) << 8));
}
