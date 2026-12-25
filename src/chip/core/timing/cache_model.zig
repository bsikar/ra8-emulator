//! Cortex-M85 L1 I-Cache and D-Cache tag hit/miss timing model (RA8EMU-1464).
//!
//! Geometry matches `src/chip/core/part/map.zig` (16 KiB I-Cache + 16 KiB
//! D-Cache on RA8D2/RA8P1 CPU0) and `src/chip/periph/cache/geometry.zig`
//! (32-byte cache line):
//! - L1 I-Cache: 16 KiB, 2-way set-associative, 256 sets, 32-byte lines.
//! - L1 D-Cache: 16 KiB, 4-way set-associative, 128 sets, 32-byte lines,
//!   write-back / write-allocate.
//!
//! ITCM, DTCM, Peripheral MMIO, and PPB accesses bypass L1 tags cleanly.
const std = @import("std");

const wait_state = @import("wait_state.zig");

pub const line_bytes: u32 = 32;
pub const line_shift: u5 = 5;
const icache_sets: usize = 256;
const icache_ways: usize = 2;
const dcache_sets: usize = 128;
const dcache_ways: usize = 4;

/// SCB CCR bits matching `src/chip/periph/cache/geometry.zig`.
const ccr_dc_bit: u32 = 1 << 16;
const ccr_ic_bit: u32 = 1 << 17;

pub const Outcome = enum(u2) {
    hit,
    miss,
    miss_writeback,
    bypass,
};

const AccessResult = struct {
    outcome: Outcome,
    stall_cycles: u32,
};

const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    bypasses: u64 = 0,
    writebacks: u64 = 0,
    maintenance_ops: u64 = 0,

    fn totalLookups(self: CacheStats) u64 {
        return self.hits +| self.misses;
    }

    /// Hit rate in basis points (0..10_000, i.e. 9950 = 99.50%).
    pub fn hitRateBps(self: CacheStats) u32 {
        if (self.totalLookups() == 0) return 0;
        const total: u128 = @as(u128, self.hits) + @as(u128, self.misses);
        return @intCast((@as(u128, self.hits) * 10_000) / total);
    }
};

const TagResult = struct {
    outcome: Outcome,
    evicted_addr: u32 = 0,
};

/// Pure tag array for a set-associative cache with deterministic per-set
/// round-robin replacement (zero heap allocation).
fn TagArray(comptime num_sets: usize, comptime num_ways: usize) type {
    const set_bits: u5 = @intCast(std.math.log2_int(usize, num_sets));
    const set_mask: u32 = @intCast(num_sets - 1);

    return struct {
        const Self = @This();
        tags: [num_sets][num_ways]u32 = @splat(@splat(0)),
        valid: [num_sets][num_ways]bool = @splat(@splat(false)),
        dirty: [num_sets][num_ways]bool = @splat(@splat(false)),
        next_victim: [num_sets]u8 = @splat(0),

        pub fn invalidateAll(self: *Self) void {
            self.valid = @splat(@splat(false));
            self.dirty = @splat(@splat(false));
            self.next_victim = @splat(0);
        }

        fn lookupAndFill(self: *Self, addr: u32, is_write: bool) TagResult {
            return tagLookupFill(num_sets, num_ways, set_bits, set_mask, self, addr, is_write);
        }

        fn invalidateLine(self: *Self, addr: u32) void {
            _ = tagMaintain(num_sets, num_ways, set_bits, set_mask, self, addr, true, false);
        }

        fn cleanLine(self: *Self, addr: u32, also_invalidate: bool) bool {
            return tagMaintain(num_sets, num_ways, set_bits, set_mask, self, addr, also_invalidate, true);
        }
    };
}

fn tagLookupFill(
    comptime num_sets: usize,
    comptime num_ways: usize,
    comptime set_bits: u5,
    comptime set_mask: u32,
    arr: *TagArray(num_sets, num_ways),
    addr: u32,
    is_write: bool,
) TagResult {
    const set_idx: usize = @intCast((addr >> line_shift) & set_mask);
    const tag: u32 = addr >> (line_shift + set_bits);

    for (0..num_ways) |way| {
        if (arr.valid[set_idx][way] and arr.tags[set_idx][way] == tag) {
            if (is_write) arr.dirty[set_idx][way] = true;
            return .{ .outcome = .hit };
        }
    }

    var victim_way: usize = arr.next_victim[set_idx];
    var found_empty = false;
    for (0..num_ways) |way| {
        if (!arr.valid[set_idx][way]) {
            victim_way = way;
            found_empty = true;
            break;
        }
    }
    if (!found_empty) arr.next_victim[set_idx] = @intCast((victim_way + 1) % num_ways);

    const was_dirty = arr.valid[set_idx][victim_way] and arr.dirty[set_idx][victim_way];
    const evicted_addr = if (was_dirty)
        (arr.tags[set_idx][victim_way] << (line_shift + set_bits)) |
            (@as(u32, @intCast(set_idx)) << line_shift)
    else
        0;

    arr.tags[set_idx][victim_way] = tag;
    arr.valid[set_idx][victim_way] = true;
    arr.dirty[set_idx][victim_way] = is_write;
    return .{
        .outcome = if (was_dirty) .miss_writeback else .miss,
        .evicted_addr = evicted_addr,
    };
}

fn tagMaintain(
    comptime num_sets: usize,
    comptime num_ways: usize,
    comptime set_bits: u5,
    comptime set_mask: u32,
    arr: *TagArray(num_sets, num_ways),
    addr: u32,
    invalidate: bool,
    clean: bool,
) bool {
    const set_idx: usize = @intCast((addr >> line_shift) & set_mask);
    const tag: u32 = addr >> (line_shift + set_bits);
    for (0..num_ways) |way| {
        if (arr.valid[set_idx][way] and arr.tags[set_idx][way] == tag) {
            const was_dirty = arr.dirty[set_idx][way];
            if (clean or invalidate) arr.dirty[set_idx][way] = false;
            if (invalidate) arr.valid[set_idx][way] = false;
            return clean and was_dirty;
        }
    }
    return false;
}

/// Combined Cortex-M85 L1 I-Cache + D-Cache timing model.
pub const L1CacheModel = struct {
    icache_enabled: bool = true,
    dcache_enabled: bool = true,
    icache: TagArray(icache_sets, icache_ways) = .{},
    dcache: TagArray(dcache_sets, dcache_ways) = .{},
    i_stats: CacheStats = .{},
    d_stats: CacheStats = .{},

    /// Mirror SCB CCR.IC and CCR.DC enable bits.
    fn syncCcr(self: *L1CacheModel, ccr: u32) void {
        self.icache_enabled = (ccr & ccr_ic_bit) != 0;
        self.dcache_enabled = (ccr & ccr_dc_bit) != 0;
    }

    pub fn reset(self: *L1CacheModel) void {
        self.icache.invalidateAll();
        self.dcache.invalidateAll();
        self.i_stats = .{};
        self.d_stats = .{};
    }

    /// Charge an instruction fetch at `addr`, returning hit/miss outcome and
    /// stall cycles (0 on I-Cache hit or ITCM access).
    pub fn fetch(self: *L1CacheModel, addr: u32, ws: *wait_state.WaitStateModel) AccessResult {
        const region = wait_state.classify(addr);
        if (!self.icache_enabled or !region.cacheable()) {
            self.i_stats.bypasses += 1;
            return .{ .outcome = .bypass, .stall_cycles = ws.accessStall(addr, .fetch, 4) };
        }
        const res = self.icache.lookupAndFill(addr, false);
        switch (res.outcome) {
            .hit => {
                self.i_stats.hits += 1;
                return .{ .outcome = .hit, .stall_cycles = 0 };
            },
            .miss, .miss_writeback => {
                self.i_stats.misses += 1;
                return .{ .outcome = .miss, .stall_cycles = ws.lineFillCycles(addr, line_bytes) };
            },
            .bypass => {
                self.i_stats.bypasses += 1;
                return .{ .outcome = .bypass, .stall_cycles = ws.accessStall(addr, .fetch, 4) };
            },
        }
    }

    /// Charge a data load or store at `addr`, returning hit/miss/writeback
    /// outcome and stall cycles.
    pub fn data(
        self: *L1CacheModel,
        addr: u32,
        is_write: bool,
        bytes: u16,
        ws: *wait_state.WaitStateModel,
    ) AccessResult {
        const region = wait_state.classify(addr);
        if (!self.dcache_enabled or !region.cacheable()) {
            self.d_stats.bypasses += 1;
            const kind: wait_state.AccessKind = if (is_write) .store else .load;
            return .{ .outcome = .bypass, .stall_cycles = ws.accessStall(addr, kind, bytes) };
        }
        const res = self.dcache.lookupAndFill(addr, is_write);
        switch (res.outcome) {
            .hit => {
                self.d_stats.hits += 1;
                return .{ .outcome = .hit, .stall_cycles = 0 };
            },
            .miss => {
                self.d_stats.misses += 1;
                return .{ .outcome = .miss, .stall_cycles = ws.lineFillCycles(addr, line_bytes) };
            },
            .miss_writeback => {
                self.d_stats.misses += 1;
                self.d_stats.writebacks += 1;
                const fill = ws.lineFillCycles(addr, line_bytes);
                const wb = ws.lineFillCycles(res.evicted_addr, line_bytes);
                return .{ .outcome = .miss_writeback, .stall_cycles = fill +| wb };
            },
            .bypass => {
                self.d_stats.bypasses += 1;
                const kind: wait_state.AccessKind = if (is_write) .store else .load;
                return .{ .outcome = .bypass, .stall_cycles = ws.accessStall(addr, kind, bytes) };
            },
        }
    }

    pub fn invalidateAllI(self: *L1CacheModel) void {
        self.icache.invalidateAll();
        self.i_stats.maintenance_ops += 1;
    }

    pub fn invalidateAllD(self: *L1CacheModel) void {
        self.dcache.invalidateAll();
        self.d_stats.maintenance_ops += 1;
    }

    fn invalidateDByAddr(self: *L1CacheModel, addr: u32) void {
        self.dcache.invalidateLine(addr);
        self.d_stats.maintenance_ops += 1;
    }

    fn cleanDByAddr(self: *L1CacheModel, addr: u32, ws: *wait_state.WaitStateModel) u32 {
        self.d_stats.maintenance_ops += 1;
        if (self.dcache.cleanLine(addr, false)) {
            self.d_stats.writebacks += 1;
            return ws.lineFillCycles(addr, line_bytes);
        }
        return 0;
    }

    pub fn cleanInvalidateDByAddr(self: *L1CacheModel, addr: u32, ws: *wait_state.WaitStateModel) u32 {
        self.d_stats.maintenance_ops += 1;
        if (self.dcache.cleanLine(addr, true)) {
            self.d_stats.writebacks += 1;
            return ws.lineFillCycles(addr, line_bytes);
        }
        return 0;
    }
};

test "I-Cache misses once per 32-byte MRAM line then hits for remaining words" {
    var ws: wait_state.WaitStateModel = .{ .enabled = true, .profile = wait_state.Profile.ra8d2_1ghz };
    var cache: L1CacheModel = .{};

    const first = cache.fetch(0x0200_0000, &ws);
    try std.testing.expectEqual(Outcome.miss, first.outcome);
    try std.testing.expect(first.stall_cycles > 0);

    for (1..8) |word| {
        const hit = cache.fetch(0x0200_0000 + @as(u32, @intCast(word * 4)), &ws);
        try std.testing.expectEqual(Outcome.hit, hit.outcome);
        try std.testing.expectEqual(@as(u32, 0), hit.stall_cycles);
    }
    try std.testing.expectEqual(@as(u64, 1), cache.i_stats.misses);
    try std.testing.expectEqual(@as(u64, 7), cache.i_stats.hits);
}

test "ITCM, DTCM, and peripheral accesses bypass L1 tags" {
    var ws: wait_state.WaitStateModel = .{ .enabled = true, .profile = wait_state.Profile.ra8d2_1ghz };
    var cache: L1CacheModel = .{};

    const itcm = cache.fetch(0x0000_0010, &ws);
    try std.testing.expectEqual(Outcome.bypass, itcm.outcome);
    try std.testing.expectEqual(@as(u32, 0), itcm.stall_cycles);

    const dtcm = cache.data(0x2000_0010, true, 4, &ws);
    try std.testing.expectEqual(Outcome.bypass, dtcm.outcome);
    try std.testing.expectEqual(@as(u32, 0), dtcm.stall_cycles);

    const mmio = cache.data(0x4000_0010, false, 4, &ws);
    try std.testing.expectEqual(Outcome.bypass, mmio.outcome);
    try std.testing.expect(mmio.stall_cycles > 0);
}

test "D-Cache 4-way conflict triggers dirty writeback on 5th colliding line" {
    var ws: wait_state.WaitStateModel = .{ .enabled = true, .profile = wait_state.Profile.ra8d2_1ghz };
    var cache: L1CacheModel = .{};
    const stride: u32 = dcache_sets * line_bytes;
    const base: u32 = 0x2200_0000;

    for (0..dcache_ways) |i| {
        const res = cache.data(base + @as(u32, @intCast(i)) * stride, true, 4, &ws);
        try std.testing.expectEqual(Outcome.miss, res.outcome);
    }
    const fifth = cache.data(base + dcache_ways * stride, false, 4, &ws);
    try std.testing.expectEqual(Outcome.miss_writeback, fifth.outcome);
    try std.testing.expectEqual(@as(u64, 1), cache.d_stats.writebacks);
    try std.testing.expectEqual(ws.lineFillCycles(base, line_bytes) * 2, fifth.stall_cycles);
}

test "cache maintenance cleans dirty lines and invalidation forces re-miss" {
    var ws: wait_state.WaitStateModel = .{ .enabled = true, .profile = wait_state.Profile.ra8d2_1ghz };
    var cache: L1CacheModel = .{};

    _ = cache.data(0x2200_1000, true, 4, &ws);
    const clean_cost = cache.cleanDByAddr(0x2200_1000, &ws);
    try std.testing.expect(clean_cost > 0);
    try std.testing.expectEqual(@as(u32, 0), cache.cleanDByAddr(0x2200_1000, &ws));

    cache.invalidateDByAddr(0x2200_1000);
    const after_inv = cache.data(0x2200_1000, false, 4, &ws);
    try std.testing.expectEqual(Outcome.miss, after_inv.outcome);

    cache.syncCcr(0);
    try std.testing.expect(!cache.icache_enabled);
    try std.testing.expect(!cache.dcache_enabled);
}

test "CacheStats.hitRateBps avoids u64 overflow on large hit counts" {
    const big: CacheStats = .{ .hits = std.math.maxInt(u64) / 2, .misses = std.math.maxInt(u64) / 2 };
    try std.testing.expectEqual(@as(u32, 5_000), big.hitRateBps());
}
