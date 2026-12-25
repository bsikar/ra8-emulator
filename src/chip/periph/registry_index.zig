//! Compact MRU + sorted binary-search index for peripheral MMIO block lookup.
//! Preserves `Bus.blocks` insertion order while turning O(N) scans over ~150+
//! blocks into O(1) MRU hits and O(log N) binary search over a 1 KiB table.
const std = @import("std");

pub fn Index(comptime Block: type, comptime max_blocks: usize) type {
    return struct {
        const Self = @This();

        sorted_bases: [max_blocks]u32 = undefined,
        sorted_idx: [max_blocks]u8 = undefined,
        sorted_count: usize = 0,
        mru_base: u32 = 0,
        mru_size: u32 = 0,
        mru_idx: u8 = 0,

        pub fn insert(self: *Self, base: u32, idx: u8) void {
            if (self.sorted_count >= max_blocks) return;
            var pos = self.sorted_count;
            while (pos > 0 and self.sorted_bases[pos - 1] > base) : (pos -= 1) {
                self.sorted_bases[pos] = self.sorted_bases[pos - 1];
                self.sorted_idx[pos] = self.sorted_idx[pos - 1];
            }
            self.sorted_bases[pos] = base;
            self.sorted_idx[pos] = idx;
            self.sorted_count += 1;
        }

        pub inline fn lookup(self: *Self, blocks: *[max_blocks]Block, address: u32) ?*Block {
            if (address >= self.mru_base and address - self.mru_base < self.mru_size) {
                return &blocks[self.mru_idx];
            }
            return self.lookupSorted(blocks, address);
        }

        fn lookupSorted(self: *Self, blocks: *[max_blocks]Block, address: u32) ?*Block {
            var lo: usize = 0;
            var hi: usize = self.sorted_count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.sorted_bases[mid] <= address) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if (lo == 0) return null;
            const idx = self.sorted_idx[lo - 1];
            const block = &blocks[idx];
            if (address - block.base >= block.size) return null;
            self.mru_base = block.base;
            self.mru_size = block.size;
            self.mru_idx = idx;
            return block;
        }
    };
}

const TestBlock = struct {
    base: u32,
    size: u32,
    id: u8,
};

test "registry_index empty table returns null including address zero" {
    var blocks: [4]TestBlock = undefined;
    var index: Index(TestBlock, 4) = .{};
    try std.testing.expect(index.lookup(&blocks, 0) == null);
    try std.testing.expect(index.lookup(&blocks, 0x4000_0000) == null);
    try std.testing.expect(index.lookup(&blocks, 0xFFFF_FFFF) == null);
}

test "registry_index sorts unsorted inserts and checks exact window boundaries" {
    var blocks = [_]TestBlock{
        .{ .base = 0x4002_0000, .size = 0x100, .id = 0 },
        .{ .base = 0x4000_1000, .size = 0x200, .id = 1 },
        .{ .base = 0x4001_0000, .size = 0x100, .id = 2 },
        .{ .base = 0x4000_1200, .size = 0x080, .id = 3 },
    };
    var index: Index(TestBlock, 4) = .{};
    for (blocks, 0..) |blk, i| {
        index.insert(blk.base, @intCast(i));
    }
    try std.testing.expect(index.lookup(&blocks, 0x4000_0FFF) == null);
    try std.testing.expectEqual(@as(u8, 1), index.lookup(&blocks, 0x4000_1000).?.id);
    try std.testing.expectEqual(@as(u8, 1), index.lookup(&blocks, 0x4000_11FF).?.id);
    try std.testing.expectEqual(@as(u8, 3), index.lookup(&blocks, 0x4000_1200).?.id);
    try std.testing.expectEqual(@as(u8, 3), index.lookup(&blocks, 0x4000_127F).?.id);
    try std.testing.expect(index.lookup(&blocks, 0x4000_1280) == null);
    try std.testing.expectEqual(@as(u8, 2), index.lookup(&blocks, 0x4001_0050).?.id);
    try std.testing.expectEqual(@as(u8, 0), index.lookup(&blocks, 0x4002_00FF).?.id);
    try std.testing.expect(index.lookup(&blocks, 0x4002_0100) == null);
}

test "registry_index MRU fast path updates and replaces across misses" {
    var blocks = [_]TestBlock{
        .{ .base = 0x4000_0000, .size = 0x40, .id = 10 },
        .{ .base = 0x4000_1000, .size = 0x40, .id = 20 },
    };
    var index: Index(TestBlock, 2) = .{};
    index.insert(blocks[1].base, 1);
    index.insert(blocks[0].base, 0);

    try std.testing.expectEqual(@as(u8, 20), index.lookup(&blocks, 0x4000_1010).?.id);
    try std.testing.expectEqual(@as(u8, 1), index.mru_idx);
    try std.testing.expectEqual(@as(u8, 20), index.lookup(&blocks, 0x4000_103F).?.id);
    try std.testing.expectEqual(@as(u8, 10), index.lookup(&blocks, 0x4000_0004).?.id);
    try std.testing.expectEqual(@as(u8, 0), index.mru_idx);
}

test "registry_index handles top-of-4GiB block, zero-size block, and full-table saturation" {
    var blocks = [_]TestBlock{
        .{ .base = 0xFFFF_FF00, .size = 0x100, .id = 1 },
        .{ .base = 0x5000_0000, .size = 0, .id = 2 },
    };
    var index: Index(TestBlock, 2) = .{};
    index.insert(blocks[0].base, 0);
    index.insert(blocks[1].base, 1);
    index.insert(0x6000_0000, 0); // capacity reached -> ignored cleanly
    try std.testing.expectEqual(@as(usize, 2), index.sorted_count);
    try std.testing.expect(index.lookup(&blocks, 0xFFFF_FEFF) == null);
    try std.testing.expectEqual(@as(u8, 1), index.lookup(&blocks, 0xFFFF_FF00).?.id);
    try std.testing.expectEqual(@as(u8, 1), index.lookup(&blocks, 0xFFFF_FFFF).?.id);
    try std.testing.expect(index.lookup(&blocks, 0x5000_0000) == null);
}
