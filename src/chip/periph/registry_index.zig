//! Compact MRU + sorted binary-search index for peripheral MMIO block lookup.
//! Preserves `Bus.blocks` insertion order while turning O(N) scans over ~150+
//! blocks into O(1) MRU hits and O(log N) binary search over a 1 KiB table.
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
