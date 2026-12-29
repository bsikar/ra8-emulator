//! IT8951 memory burst command state (MEM_BST_RD_T, MEM_BST_RD_S, MEM_BST_WR,
//! MEM_BST_END) backed by a bounded addressable word window.
const std = @import("std");

const proto = @import("wire.zig");

pub const capacity: usize = 256;

pub const MemBurst = struct {
    base_addr: u32 = 0,
    addr: u32 = 0,
    size: u32 = 0,
    pos: u32 = 0,
    active: bool = false,
    words: [capacity]u16 = @splat(0),
    writes: u32 = 0,
    reads: u32 = 0,
    overruns: u32 = 0,

    pub fn takeArg(self: *MemBurst, data_index: u32, word: u16, is_write: bool) void {
        switch (data_index) {
            proto.arg.mem_addr_l => self.addr = (self.addr & 0xFFFF_0000) | word,
            proto.arg.mem_addr_h => {
                self.addr = (@as(u32, word) << 16) | (self.addr & 0xFFFF);
                if (is_write) self.base_addr = self.addr;
            },
            proto.arg.mem_size_l => self.size = (self.size & 0xFFFF_0000) | word,
            proto.arg.mem_size_h => {
                self.size = (@as(u32, word) << 16) | (self.size & 0xFFFF);
                self.pos = 0;
                self.active = is_write;
            },
            else => {
                if (is_write and data_index >= proto.arg.mem_first_data) self.writeWord(word);
            },
        }
    }

    pub fn startRead(self: *MemBurst) void {
        self.pos = 0;
        self.active = true;
    }

    pub fn end(self: *MemBurst) void {
        self.active = false;
        self.size = 0;
        self.pos = 0;
    }

    fn writeWord(self: *MemBurst, word: u16) void {
        if (!self.active or self.pos >= self.size) {
            self.overruns +|= 1;
            return;
        }
        const offset = self.slotIndex(self.addr +% self.pos * 2);
        if (offset) |idx| {
            self.words[idx] = word;
            self.writes +|= 1;
        } else {
            self.overruns +|= 1;
        }
        self.pos += 1;
    }

    pub fn nextWord(self: *MemBurst) u16 {
        if (!self.active or self.pos >= self.size) {
            self.overruns +|= 1;
            return 0;
        }
        const word = if (self.slotIndex(self.addr +% self.pos * 2)) |idx| self.words[idx] else 0;
        self.pos += 1;
        self.reads +|= 1;
        return word;
    }

    fn slotIndex(self: *const MemBurst, byte_addr: u32) ?usize {
        if (byte_addr < self.base_addr) return null;
        const idx = (byte_addr - self.base_addr) / 2;
        if (idx >= capacity) return null;
        return @intCast(idx);
    }
};

test "memory burst write and read round-trip words by address and bound overruns" {
    var burst: MemBurst = .{};
    burst.takeArg(proto.arg.mem_addr_l, 0x1000, true);
    burst.takeArg(proto.arg.mem_addr_h, 0x0012, true);
    burst.takeArg(proto.arg.mem_size_l, 2, true);
    burst.takeArg(proto.arg.mem_size_h, 0, true);
    burst.takeArg(4, 0x1234, true);
    burst.takeArg(5, 0xABCD, true);
    burst.takeArg(6, 0xFFFF, true);
    try std.testing.expectEqual(@as(u32, 2), burst.writes);
    try std.testing.expectEqual(@as(u32, 1), burst.overruns);
    burst.end();

    burst.takeArg(proto.arg.mem_addr_l, 0x1000, false);
    burst.takeArg(proto.arg.mem_addr_h, 0x0012, false);
    burst.takeArg(proto.arg.mem_size_l, 2, false);
    burst.takeArg(proto.arg.mem_size_h, 0, false);
    burst.startRead();
    try std.testing.expectEqual(@as(u16, 0x1234), burst.nextWord());
    try std.testing.expectEqual(@as(u16, 0xABCD), burst.nextWord());
    try std.testing.expectEqual(@as(u16, 0), burst.nextWord());
    try std.testing.expectEqual(@as(u32, 2), burst.reads);
    try std.testing.expectEqual(@as(u32, 2), burst.overruns);
}
