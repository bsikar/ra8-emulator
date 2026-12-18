//! Formed blocks kept by start address (RA8EMU-405).
//!
//! `next` hands `Cpu.step` the instruction at the PC with its decode, from
//! the block it is walking when the PC is the next entry, else from the
//! block that starts at the PC, formed on a miss. A write from anywhere over
//! a marked code line drops the blocks on it (RA8EMU-407, RA8EMU-409), so a
//! block in DTCM, MRAM or SRAM is trusted as formed. A block anywhere else is
//! checked against the halfwords now in memory before each entry is handed
//! out, so rewritten code never runs stale. A null answer sends the step down its own fetch and decode,
//! which reports any fault or unknown encoding exactly as before.
const std = @import("std");

const block = @import("block.zig");
const bus = @import("../bus.zig");
const code_lines = @import("../code_lines.zig");
const decode = @import("../decode/decode.zig");
const Instr = @import("../instr.zig").Instr;

const chip_root = @import("../../../root.zig");

/// Direct-mapped by start address; a power of two.
pub const slots: usize = 1024;

pub const BlockCache = struct {
    blocks: [slots]block.Block,
    decoded: decode.cache.DecodeCache,
    current: ?*block.Block,
    index: usize,
    /// Lines the blocks cover; attach to the machine's fanout while running.
    lines: code_lines.CodeLines,
    /// Blocks formed, blocks found already formed, entries whose memory
    /// had changed since they were formed, and blocks a store dropped.
    formed: u64,
    reused: u64,
    stale: u64,
    dropped: u64,

    /// Set up in place: the cache is too large to build on the stack.
    pub fn init(self: *BlockCache) void {
        self.lines.layout = code_lines.ra8_layout;
        self.clear();
    }

    /// Drop formed blocks and line marks while keeping the attached layout.
    pub fn clear(self: *BlockCache) void {
        for (&self.blocks) |*one| {
            one.start = 0;
            one.len = 0;
        }
        self.decoded = .{};
        self.current = null;
        self.index = 0;
        self.lines.clear();
        self.dropped = 0;
        self.formed = 0;
        self.reused = 0;
        self.stale = 0;
    }

    /// The instruction at `address` and its decode, or null to step it the
    /// slow way.
    pub fn next(self: *BlockCache, from: bus.Bus, core: decode.profile.Profile, address: u32) ?block.Entry {
        if (self.lines.dirty) self.drop();
        if (self.current) |walking| {
            if (self.index < walking.len and walking.entries[self.index].instr.address == address) {
                return self.take(from, walking);
            }
        }
        const found = &self.blocks[(address >> 1) & (slots - 1)];
        if (found.len != 0 and found.start == address) {
            self.reused += 1;
        } else {
            found.* = block.Block.form(from, &self.decoded, core, address);
            found.tracked = self.lines.layout.covers(found.start, found.end());
            self.lines.mark(found.start, found.end());
            self.formed += 1;
        }
        self.current = found;
        self.index = 0;
        return self.take(from, found);
    }

    fn take(self: *BlockCache, from: bus.Bus, walking: *block.Block) ?block.Entry {
        if (self.index >= walking.len) return self.leave();
        const kept = walking.entries[self.index];
        if (walking.tracked) {
            self.index += 1;
            return kept;
        }
        const now = Instr.fetch(from, kept.instr.address) catch return self.leave();
        if (now.size != kept.instr.size or now.hw1 != kept.instr.hw1 or now.hw2 != kept.instr.hw2) {
            walking.len = 0;
            self.stale += 1;
            return self.leave();
        }
        self.index += 1;
        return kept;
    }

    /// Drop every block on a line a store has written since the last drop.
    fn drop(self: *BlockCache) void {
        const low = self.lines.low;
        const high = self.lines.high;
        self.lines.dirty = false;
        for (&self.blocks) |*one| {
            if (one.len == 0) continue;
            const first = self.lines.layout.line(one.start) orelse continue;
            const last = self.lines.layout.line(one.end() -% 1) orelse first;
            if (last < low or first > high) continue;
            one.len = 0;
            self.dropped += 1;
        }
        if (self.current) |walking| if (walking.len == 0) {
            self.current = null;
        };
    }

    fn leave(self: *BlockCache) ?block.Entry {
        self.current = null;
        return null;
    }
};

const test_bus = chip_root.core.cpu.bus;

const test_decode = chip_root.core.cpu.decode;

const test_BlockCache = test_decode.block_cache.BlockCache;

const Ram = struct {
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn put(self: *Ram, at: u32, half: u16) void {
        std.mem.writeInt(u16, self.bytes[at..][0..2], half, .little);
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        _ = .{ ctx, address, from };
        return test_bus.Error.Unmapped;
    }
};

const m85 = test_decode.profile.Profile.m85;

fn freshCache() !*test_BlockCache {
    const cache = try std.testing.allocator.create(test_BlockCache);
    cache.init();
    return cache;
}

fn straightRun(ram: *Ram) void {
    ram.put(0, 0x2001); // movs r0,#1
    ram.put(2, 0x2102); // movs r1,#2
    ram.put(4, 0xE7FA); // b 0
}

test "a walk through a block forms it once and reuses it" {
    var ram: Ram = .{};
    straightRun(&ram);
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    for (0..2) |_| {
        for ([_]u32{ 0, 2, 4 }) |at| {
            const kept = cache.next(ram.view(), m85, at).?;
            try std.testing.expectEqual(at, kept.instr.address);
        }
    }
    try std.testing.expectEqual(@as(u64, 1), cache.formed);
    try std.testing.expectEqual(@as(u64, 1), cache.reused);
    try std.testing.expectEqual(@as(u64, 0), cache.stale);
}

test "rewritten code is never handed out stale" {
    var ram: Ram = .{};
    straightRun(&ram);
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    _ = cache.next(ram.view(), m85, 0).?;
    ram.put(2, 0x2207); // movs r2,#7
    try std.testing.expect(cache.next(ram.view(), m85, 2) == null);
    try std.testing.expectEqual(@as(u64, 1), cache.stale);
    const again = cache.next(ram.view(), m85, 0).?;
    try std.testing.expectEqual(@as(u16, 0x2001), again.instr.hw1);
    try std.testing.expectEqual(@as(u16, 0x2207), cache.next(ram.view(), m85, 2).?.instr.hw1);
    try std.testing.expectEqual(@as(u64, 2), cache.formed);
}

test "a jump into the middle of a block starts a block there" {
    var ram: Ram = .{};
    straightRun(&ram);
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    _ = cache.next(ram.view(), m85, 0).?;
    const mid = cache.next(ram.view(), m85, 4).?;
    try std.testing.expectEqual(@as(u16, 0xE7FA), mid.instr.hw1);
    try std.testing.expectEqual(@as(u64, 2), cache.formed);
}

test "an address that cannot be fetched is left to the step" {
    var ram: Ram = .{};
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    try std.testing.expect(cache.next(ram.view(), m85, 64) == null);
}

test "an exception mid-block leaves it and resumes at the interrupted instruction" {
    var ram: Ram = .{};
    straightRun(&ram);
    ram.put(32, 0x4770); // the handler: bx lr
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    _ = cache.next(ram.view(), m85, 0).?;
    // Taken before the instruction at 2: the handler runs, then 2 resumes.
    try std.testing.expectEqual(@as(u16, 0x4770), cache.next(ram.view(), m85, 32).?.instr.hw1);
    const resumed = cache.next(ram.view(), m85, 2).?;
    try std.testing.expectEqual(@as(u32, 2), resumed.instr.address);
    try std.testing.expectEqual(@as(u16, 0x2102), resumed.instr.hw1);
    try std.testing.expectEqual(@as(u32, 4), cache.next(ram.view(), m85, 4).?.instr.address);
    try std.testing.expectEqual(@as(u64, 0), cache.stale);
}

const SramRam = struct {
    bytes: [64]u8 = @splat(0),
    const base = chip_root.core.memmap.sram_base;

    fn view(self: *SramRam) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *SramRam = @ptrCast(@alignCast(ctx));
        if (address < base or address - base + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address - base ..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *SramRam = @ptrCast(@alignCast(ctx));
        if (address < base or address - base + from.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(self.bytes[address - base ..][0..from.len], from);
    }
};

test "a store over a cached block through the bus drops it and the new code runs" {
    var ram: SramRam = .{};
    std.mem.writeInt(u16, ram.bytes[0..2], 0x2001, .little); // movs r0,#1
    std.mem.writeInt(u16, ram.bytes[2..4], 0x2102, .little); // movs r1,#2
    std.mem.writeInt(u16, ram.bytes[4..6], 0xE7FE, .little); // b .
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    var fan: test_decode.code_lines.Fanout = .{};
    try fan.attach(&cache.lines);
    defer fan.detach(&cache.lines);
    var view = ram.view();
    view.lines = &fan;
    _ = cache.next(view, m85, SramRam.base).?;
    var patch: [2]u8 = undefined;
    std.mem.writeInt(u16, &patch, 0x2207, .little); // movs r2,#7
    try view.write(SramRam.base + 2, &patch);
    const after = cache.next(view, m85, SramRam.base + 2).?;
    try std.testing.expectEqual(@as(u64, 1), cache.dropped);
    try std.testing.expectEqual(@as(u16, 0x2207), after.instr.hw1);
    try std.testing.expectEqual(@as(u64, 0), cache.stale);
}

test "a write that bypasses the bus drops the block once it is reported" {
    var ram: SramRam = .{};
    std.mem.writeInt(u16, ram.bytes[0..2], 0x2001, .little); // movs r0,#1
    std.mem.writeInt(u16, ram.bytes[2..4], 0xE7FE, .little); // b .
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    var fan: test_decode.code_lines.Fanout = .{};
    try fan.attach(&cache.lines);
    defer fan.detach(&cache.lines);
    _ = cache.next(ram.view(), m85, SramRam.base).?;
    // A DMA-style copy straight into memory, reported the way Engine.write does.
    std.mem.writeInt(u16, ram.bytes[0..2], 0x2309, .little); // movs r3,#9
    fan.notify(SramRam.base, 2);
    const after = cache.next(ram.view(), m85, SramRam.base).?;
    try std.testing.expectEqual(@as(u64, 1), cache.dropped);
    try std.testing.expectEqual(@as(u16, 0x2309), after.instr.hw1);
}

test "an unwatched cache hears nothing" {
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    var fan: test_decode.code_lines.Fanout = .{};
    cache.lines.mark(SramRam.base, SramRam.base + 4);
    fan.notify(SramRam.base, 2);
    try std.testing.expect(!cache.lines.dirty);
}

test "a block in tracked memory is trusted and one outside it is re-checked" {
    var ram: SramRam = .{};
    std.mem.writeInt(u16, ram.bytes[0..2], 0x2001, .little); // movs r0,#1
    std.mem.writeInt(u16, ram.bytes[2..4], 0xE7FE, .little); // b .
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    _ = cache.next(ram.view(), m85, SramRam.base).?;
    try std.testing.expect(cache.current.?.tracked);
    // Rewritten with no report: the trusted block hands out what it formed.
    std.mem.writeInt(u16, ram.bytes[0..2], 0x2309, .little);
    cache.current = null;
    const kept = cache.next(ram.view(), m85, SramRam.base).?;
    try std.testing.expectEqual(@as(u16, 0x2001), kept.instr.hw1);
    try std.testing.expectEqual(@as(u64, 0), cache.stale);

    var low: Ram = .{};
    straightRun(&low);
    _ = cache.next(low.view(), m85, 0).?;
    try std.testing.expect(!cache.current.?.tracked);
}

test {
    _ = block;
    _ = code_lines;
}
