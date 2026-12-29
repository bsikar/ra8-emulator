//! Formed blocks kept in a 4-way set-associative cache with epoch-guarded
//! direct block-to-block chaining (RA8EMU-405, RA8EMU-1418).
//!
//! `next` hands `Cpu.step` the instruction at the PC with its decode, from
//! the block it is walking when the PC is the next entry, else via the
//! epoch-guarded `next_fallthrough`/`next_branch` chain hint, else from the
//! 4-way set indexed by start address, formed on a miss. A write from anywhere
//! over a marked code line bumps the epoch and drops overlapping blocks
//! (RA8EMU-407, RA8EMU-409), so a tracked block in DTCM, MRAM or SRAM is
//! trusted as formed while rewritten code never runs stale.
const std = @import("std");

const block = @import("block.zig");
const bus = @import("../bus.zig");
const code_lines = @import("../code_lines.zig");
const decode = @import("../decode/decode.zig");
const Instr = @import("../instr.zig").Instr;

const chip_root = @import("../../../root.zig");

/// Sets indexed by start address; a power of two.
pub const slots: usize = 1024;
/// Ways per set in the set-associative block cache.
pub const ways: usize = 4;

/// Compact per-set metadata (24 bytes): fits all 4 way tags inside one cache
/// line so set lookup avoids touching cold `Block` payloads.
const SetMeta = struct {
    starts: [ways]u32 = @splat(0),
    occupied: u4 = 0,
    /// 3-bit tree pseudo-LRU: bit 0 picks {0,1} vs {2,3}, bit 1 picks 0 vs 1,
    /// bit 2 picks 2 vs 3 (0 = left/first is older, 1 = right/second is older).
    plru: u3 = 0,

    inline fn find(self: *const SetMeta, address: u32) ?u8 {
        if (self.occupied == 0) return null;
        inline for (0..ways) |w| {
            const bit: u4 = @as(u4, 1) << w;
            if ((self.occupied & bit) != 0 and self.starts[w] == address) return @intCast(w);
        }
        return null;
    }

    inline fn touch(self: *SetMeta, way: u8) void {
        switch (way) {
            0 => self.plru = (self.plru & 0b100) | 0b011,
            1 => self.plru = (self.plru & 0b100) | 0b001,
            2 => self.plru = (self.plru & 0b010) | 0b100,
            else => self.plru = self.plru & 0b010,
        }
    }

    inline fn victim(self: *const SetMeta) u8 {
        if (self.occupied != 0xF) {
            inline for (0..ways) |w| {
                if ((self.occupied & (@as(u4, 1) << w)) == 0) return @intCast(w);
            }
        }
        if ((self.plru & 1) == 0) {
            return if ((self.plru & 2) == 0) 0 else 1;
        }
        return if ((self.plru & 4) == 0) 2 else 3;
    }

    inline fn place(self: *SetMeta, way: u8, address: u32) void {
        self.starts[way] = address;
        self.occupied |= @as(u4, 1) << @intCast(way);
        self.touch(way);
    }

    inline fn evict(self: *SetMeta, way: u8) void {
        self.occupied &= ~(@as(u4, 1) << @intCast(way));
    }
};

pub const BlockCache = struct {
    /// Way 0 of each set, kept directly indexable by `(pc >> 1) & (slots - 1)`
    /// for `park.zig` and `fixed_trip.zig` compatibility.
    blocks: [slots]block.Block,
    /// Additional ways (1..ways-1) per set.
    extra: [ways - 1][slots]block.Block,
    /// Per-set tags, occupancy bitmask, and pseudo-LRU state.
    sets: [slots]SetMeta,
    decoded: decode.cache.DecodeCache,
    current: ?*block.Block,
    current_set: u16,
    current_way: u8,
    index: usize,
    /// Monotonic generation bumped on `clear`, `drop`, and stale invalidation
    /// so `ChainHint` pointers never target invalidated or rewritten blocks.
    epoch: u32,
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
        self.epoch = 1;
        self.clear();
    }

    /// Drop formed blocks and line marks while keeping the attached layout.
    pub fn clear(self: *BlockCache) void {
        for (&self.blocks) |*one| {
            one.start = 0;
            one.len = 0;
        }
        for (&self.extra) |*bank| {
            for (bank) |*one| {
                one.start = 0;
                one.len = 0;
            }
        }
        @memset(&self.sets, .{});
        self.decoded = .{};
        self.current = null;
        self.current_set = 0;
        self.current_way = 0;
        self.index = 0;
        self.bumpEpoch();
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
            if (self.index == walking.len) {
                if (self.followChain(walking, address)) |chained| {
                    return self.take(from, chained);
                }
            }
        }
        return self.nextSlow(from, core, address);
    }

    /// Lookup or form a block at `address` for direct block execution.
    pub fn acquireBlock(self: *BlockCache, from: bus.Bus, core: decode.profile.Profile, address: u32) ?*block.Block {
        if (self.lines.dirty) self.drop();
        const set = setIndex(address);
        const way = self.lookupOrForm(from, core, set, address) orelse return null;
        return self.blockPtr(set, way);
    }

    /// Follow an already-linked epoch-guarded chain hint without forming a new
    /// block on a miss.
    pub inline fn followHint(self: *BlockCache, prev: *const block.Block, address: u32) ?*block.Block {
        if (self.lines.dirty) self.drop();
        const hint = if (address == prev.end_addr) prev.next_fallthrough else prev.next_branch;
        if (hint.valid and hint.epoch == self.epoch) {
            const target = self.blockPtr(hint.set, hint.way);
            if (target.len != 0 and target.start == address) {
                self.sets[hint.set].touch(hint.way);
                self.reused += 1;
                return target;
            }
        }
        return null;
    }

    /// Follow an epoch-guarded chain hint from `prev` to `address`, falling
    /// back to set-associative lookup/formation and refreshing the chain hint.
    pub inline fn chainBlock(
        self: *BlockCache,
        prev: *block.Block,
        address: u32,
        from: bus.Bus,
        core: decode.profile.Profile,
    ) ?*block.Block {
        if (self.followHint(prev, address)) |target| return target;
        return self.chainSlow(prev, address, from, core);
    }

    fn chainSlow(
        self: *BlockCache,
        prev: *block.Block,
        address: u32,
        from: bus.Bus,
        core: decode.profile.Profile,
    ) ?*block.Block {
        const prev_start = prev.start;
        const set = setIndex(address);
        const way = self.lookupOrForm(from, core, set, address) orelse return null;
        linkChain(prev, prev_start, address, self.epoch, set, way);
        return self.blockPtr(set, way);
    }

    /// Lookup an already-formed block in any way of `address`'s set without
    /// forming a new one.
    pub fn find(self: *BlockCache, address: u32) ?*block.Block {
        if (self.lines.dirty) self.drop();
        const set = setIndex(address);
        const way = self.sets[set].find(address) orelse return null;
        const found = self.blockPtr(set, way);
        return if (found.len != 0 and found.start == address) found else null;
    }

    inline fn followChain(self: *BlockCache, prev: *const block.Block, address: u32) ?*block.Block {
        const hint = if (address == prev.end_addr) prev.next_fallthrough else prev.next_branch;
        if (!hint.valid or hint.epoch != self.epoch) return null;
        const target = self.blockPtr(hint.set, hint.way);
        if (target.len == 0 or target.start != address) return null;
        self.sets[hint.set].touch(hint.way);
        self.reused += 1;
        self.current = target;
        self.current_set = hint.set;
        self.current_way = hint.way;
        self.index = 0;
        return target;
    }

    fn nextSlow(self: *BlockCache, from: bus.Bus, core: decode.profile.Profile, address: u32) ?block.Entry {
        const prev = self.exitedBlock();
        const prev_start = if (prev) |p| p.start else 0;
        const set = setIndex(address);
        const way = self.lookupOrForm(from, core, set, address) orelse return self.leave();
        const found = self.blockPtr(set, way);
        if (prev) |p| {
            linkChain(p, prev_start, address, self.epoch, set, way);
        }
        self.current = found;
        self.current_set = set;
        self.current_way = way;
        self.index = 0;
        return self.take(from, found);
    }

    fn exitedBlock(self: *const BlockCache) ?*block.Block {
        const walking = self.current orelse return null;
        return if (self.index == walking.len and walking.len != 0) walking else null;
    }

    fn lookupOrForm(self: *BlockCache, from: bus.Bus, core: decode.profile.Profile, set: u16, address: u32) ?u8 {
        if (self.sets[set].find(address)) |way| {
            const hit = self.blockPtr(set, way);
            if (hit.len != 0 and hit.start == address) {
                self.sets[set].touch(way);
                self.reused += 1;
                return way;
            }
            self.sets[set].evict(way);
        }
        return self.formInto(from, core, set, address);
    }

    fn formInto(self: *BlockCache, from: bus.Bus, core: decode.profile.Profile, set: u16, address: u32) ?u8 {
        var formed = block.Block.form(from, &self.decoded, core, address);
        self.formed += 1;
        if (formed.len == 0) return null;
        formed.tracked = self.lines.layout.covers(formed.start, formed.end_addr);
        self.assignLines(&formed);
        self.lines.mark(formed.start, formed.end_addr);
        const way = self.sets[set].victim();
        self.blockPtr(set, way).* = formed;
        self.sets[set].place(way, address);
        return way;
    }

    fn assignLines(self: *const BlockCache, blk: *block.Block) void {
        const first = self.lines.layout.line(blk.start) orelse {
            blk.has_lines = false;
            return;
        };
        const last = self.lines.layout.line(blk.end_addr -% 1) orelse first;
        blk.has_lines = true;
        blk.first_line = @intCast(first);
        blk.last_line = @intCast(last);
    }

    inline fn take(self: *BlockCache, from: bus.Bus, walking: *block.Block) ?block.Entry {
        if (self.index >= walking.len) return self.leave();
        const kept = walking.entries[self.index];
        if (walking.tracked) {
            self.index += 1;
            return kept;
        }
        return self.takeUntracked(from, walking, kept);
    }

    fn takeUntracked(self: *BlockCache, from: bus.Bus, walking: *block.Block, kept: block.Entry) ?block.Entry {
        const now = Instr.fetch(from, kept.instr.address) catch return self.leave();
        if (now.size != kept.instr.size or now.hw1 != kept.instr.hw1 or now.hw2 != kept.instr.hw2) {
            walking.len = 0;
            self.sets[self.current_set].evict(self.current_way);
            self.stale += 1;
            self.bumpEpoch();
            return self.leave();
        }
        self.index += 1;
        return kept;
    }

    /// Invalidate formed blocks and cached decodes overlapping `[start, start + len)`,
    /// including untracked regions and any 32-bit instruction straddling `start`.
    pub fn invalidateRange(self: *BlockCache, start: u32, len: usize) void {
        if (len == 0) return;
        const lo: u32 = start -| 2;
        const span: usize = len + @as(usize, start - lo);
        const hi: u64 = std.math.add(u64, lo, span) catch std.math.maxInt(u64);
        self.decoded.invalidateRange(start, len);
        self.lines.stored(lo, span);
        var dropped_any = false;
        for (&self.sets, 0..) |*meta, set_idx| {
            var mask = meta.occupied;
            while (mask != 0) {
                const way: u8 = @intCast(@ctz(mask));
                mask &= mask - 1;
                const one = self.blockPtr(@intCast(set_idx), way);
                if (one.len == 0 or one.end_addr <= lo or one.start >= hi) continue;
                one.len = 0;
                meta.evict(way);
                self.dropped += 1;
                dropped_any = true;
            }
        }
        if (dropped_any) {
            self.bumpEpoch();
            if (self.current) |walking| {
                if (walking.len == 0) self.current = null;
            }
        }
    }

    /// Drop every block on a line a store has written since the last drop and
    /// bump the epoch so no chain hint survives past code modification.
    fn drop(self: *BlockCache) void {
        const low = self.lines.low;
        const high = self.lines.high;
        self.lines.dirty = false;
        self.bumpEpoch();
        for (&self.sets, 0..) |*meta, set_idx| {
            if (meta.occupied == 0) continue;
            self.dropSet(meta, @intCast(set_idx), low, high);
        }
        if (self.current) |walking| {
            if (walking.len == 0) self.current = null;
        }
    }

    fn dropSet(self: *BlockCache, meta: *SetMeta, set: u16, low: usize, high: usize) void {
        var mask = meta.occupied;
        while (mask != 0) {
            const way: u8 = @intCast(@ctz(mask));
            mask &= mask - 1;
            const one = self.blockPtr(set, way);
            if (one.len == 0 or !one.has_lines) continue;
            if (one.last_line < low or one.first_line > high) continue;
            one.len = 0;
            meta.evict(way);
            self.dropped += 1;
        }
    }

    inline fn blockPtr(self: *BlockCache, set: u16, way: u8) *block.Block {
        if (way == 0) return &self.blocks[set];
        return &self.extra[way - 1][set];
    }

    inline fn setIndex(address: u32) u16 {
        return @intCast((address >> 1) & (slots - 1));
    }

    fn bumpEpoch(self: *BlockCache) void {
        self.epoch +%= 1;
        if (self.epoch == 0) self.epoch = 1;
    }

    fn leave(self: *BlockCache) ?block.Entry {
        self.current = null;
        return null;
    }
};

fn linkChain(prev: *block.Block, prev_start: u32, target_pc: u32, epoch: u32, set: u16, way: u8) void {
    if (prev.len == 0 or prev.start != prev_start) return;
    const hint: block.ChainHint = .{ .epoch = epoch, .set = set, .way = way, .valid = true };
    if (target_pc == prev.end_addr) {
        prev.next_fallthrough = hint;
    } else {
        prev.next_branch = hint;
    }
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
    bytes: [12288]u8 = @splat(0),
    const base = chip_root.core.memmap.sram_base;

    fn view(self: *SramRam) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn put(self: *SramRam, off: u32, half: u16) void {
        std.mem.writeInt(u16, self.bytes[off..][0..2], half, .little);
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
    ram.put(0, 0x2001); // movs r0,#1
    ram.put(2, 0x2102); // movs r1,#2
    ram.put(4, 0xE7FE); // b .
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
    ram.put(0, 0x2001); // movs r0,#1
    ram.put(2, 0xE7FE); // b .
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    var fan: test_decode.code_lines.Fanout = .{};
    try fan.attach(&cache.lines);
    defer fan.detach(&cache.lines);
    _ = cache.next(ram.view(), m85, SramRam.base).?;
    ram.put(0, 0x2309); // movs r3,#9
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
    ram.put(0, 0x2001); // movs r0,#1
    ram.put(2, 0xE7FE); // b .
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    _ = cache.next(ram.view(), m85, SramRam.base).?;
    try std.testing.expect(cache.current.?.tracked);
    ram.put(0, 0x2309);
    cache.current = null;
    const kept = cache.next(ram.view(), m85, SramRam.base).?;
    try std.testing.expectEqual(@as(u16, 0x2001), kept.instr.hw1);
    try std.testing.expectEqual(@as(u64, 0), cache.stale);

    var low: Ram = .{};
    straightRun(&low);
    _ = cache.next(low.view(), m85, 0).?;
    try std.testing.expect(!cache.current.?.tracked);
}

test "four blocks colliding on the same set stay resident without re-forming" {
    var ram: SramRam = .{};
    const stride: u32 = @intCast(slots * 2);
    const addrs = [_]u32{
        SramRam.base + 0 * stride,
        SramRam.base + 1 * stride,
        SramRam.base + 2 * stride,
        SramRam.base + 3 * stride,
    };
    for (addrs, 0..) |addr, idx| {
        const off = addr - SramRam.base;
        ram.put(off, 0x2000 | @as(u16, @intCast(idx + 1))); // movs r0, #(idx+1)
        ram.put(off + 2, 0xE7FE); // b .
    }
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    for (0..4) |_| {
        for (addrs, 0..) |addr, idx| {
            const first = cache.next(ram.view(), m85, addr).?;
            try std.testing.expectEqual(@as(u16, 0x2000 | @as(u16, @intCast(idx + 1))), first.instr.hw1);
            _ = cache.next(ram.view(), m85, addr + 2).?;
        }
    }
    try std.testing.expectEqual(@as(u64, 4), cache.formed);
    try std.testing.expectEqual(@as(u64, 12), cache.reused);
}

test "direct block chaining links fallthrough and branch and invalidates on store" {
    var ram: SramRam = .{};
    const blk_a = SramRam.base + 0x0000;
    const blk_fall = SramRam.base + 0x0004;
    const blk_br = SramRam.base + 0x0080;
    ram.put(0x0000, 0x2001); // movs r0,#1
    ram.put(0x0002, 0xD13D); // bne blk_br
    ram.put(0x0004, 0x2102); // movs r1,#2 (fallthrough)
    ram.put(0x0006, 0xE7FE); // b .
    ram.put(0x0080, 0x2203); // movs r2,#3 (branch, separate 64B line)
    ram.put(0x0082, 0xE7FE); // b .

    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    var fan: test_decode.code_lines.Fanout = .{};
    try fan.attach(&cache.lines);
    defer fan.detach(&cache.lines);
    var view = ram.view();
    view.lines = &fan;

    // Walk A -> fallthrough, then A -> branch.
    _ = cache.next(view, m85, blk_a).?;
    _ = cache.next(view, m85, blk_a + 2).?;
    _ = cache.next(view, m85, blk_fall).?;
    _ = cache.next(view, m85, blk_fall + 2).?;
    _ = cache.next(view, m85, blk_a).?;
    _ = cache.next(view, m85, blk_a + 2).?;
    _ = cache.next(view, m85, blk_br).?;
    _ = cache.next(view, m85, blk_br + 2).?;

    const a_ptr = cache.find(blk_a).?;
    try std.testing.expect(a_ptr.next_fallthrough.valid);
    try std.testing.expect(a_ptr.next_branch.valid);
    const epoch_before = cache.epoch;

    // Rewrite branch target via bus; epoch bumps and chain hint must not run stale code.
    var patch: [2]u8 = undefined;
    std.mem.writeInt(u16, &patch, 0x2209, .little); // movs r2,#9
    try view.write(blk_br, &patch);
    _ = cache.next(view, m85, blk_a).?;
    _ = cache.next(view, m85, blk_a + 2).?;
    const fresh_br = cache.next(view, m85, blk_br).?;
    try std.testing.expect(cache.epoch != epoch_before);
    try std.testing.expectEqual(@as(u16, 0x2209), fresh_br.instr.hw1);
    try std.testing.expectEqual(@as(u64, 1), cache.dropped);
}

test {
    _ = block;
    _ = code_lines;
}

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

test "invalidateRange drops overlapping blocks and bumps epoch" {
    var ram: Ram = .{};
    straightRun(&ram);
    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    _ = cache.next(ram.view(), .m85, 0).?;
    const before_epoch = cache.epoch;
    try std.testing.expect(cache.find(0) != null);
    cache.invalidateRange(0, 4096);
    try std.testing.expect(cache.epoch != before_epoch);
    try std.testing.expect(cache.find(0) == null);
    try std.testing.expect(cache.current == null);
}

test "chainBlock refreshes PLRU so a hot chained way resists eviction" {
    var ram: SramRam = .{};
    const stride: u32 = @as(u32, @intCast(slots)) * 2;
    const prev_addr = SramRam.base + 0x0002;
    const hot_addr = SramRam.base + 0x0000;
    const cold1 = hot_addr + stride;
    const cold2 = hot_addr + stride * 2;
    const cold3 = hot_addr + stride * 3;
    const cold4 = hot_addr + stride * 4;
    ram.put(prev_addr - SramRam.base, 0xE7FD); // b hot_addr
    for ([_]u32{ hot_addr, cold1, cold2, cold3, cold4 }, 0..) |addr, idx| {
        const off = addr - SramRam.base;
        ram.put(off, 0x2000 | @as(u16, @intCast(idx + 1)));
        ram.put(off + 2, 0xE7FE);
    }

    const cache = try freshCache();
    defer std.testing.allocator.destroy(cache);
    const view = ram.view();

    const prev = cache.acquireBlock(view, m85, prev_addr).?;
    const hot = cache.chainBlock(prev, hot_addr, view, m85).?; // way 0, links chain hint
    try std.testing.expectEqual(hot_addr, hot.start);
    _ = cache.acquireBlock(view, m85, cold1).?; // way 1
    _ = cache.acquireBlock(view, m85, cold2).?; // way 2
    _ = cache.acquireBlock(view, m85, cold3).?; // way 3 (now way 0 would be PLRU victim)

    // Hitting hot_addr via chainBlock must touch way 0 so cold1/cold2 is evicted instead of hot_addr.
    const hot_again = cache.chainBlock(prev, hot_addr, view, m85).?;
    try std.testing.expectEqual(hot_addr, hot_again.start);
    _ = cache.acquireBlock(view, m85, cold4).?;
    try std.testing.expect(cache.find(hot_addr) != null);
}
