//! The SCB cache and MEMSYSCTL.MSCR window: the geometry the firmware reads,
//! the maintenance it asks for, and the Cortex-M85 cache-active gates.
//!
//! `ra8_hal/cache.zig` drives the SCB cache registers at `0xE000_Exxx` plus
//! `MEMSYSCTL.MSCR` at `0xE001_E000`:
//!
//!   CTR      0xE000ED7C  read-only, primed to 32-byte lines, stores refused
//!   CCSIDR   0xE000ED80  read-only, dynamically selected by CSSELR (L1 D/I 16 KiB)
//!   CSSELR   0xE000ED84  read/write, picks which cache CCSIDR describes
//!   CCR      0xE000ED14  read/write, watched for IC[17] and DC[16]
//!   MSCR     0xE001E000  read/write, resets to ICACTIVE|DCACTIVE (0x3000)
//!   ICIALLU  0xE000EF50  write-only, I-cache invalidate all
//!   DCIMVAC  0xE000EF5C  write-only, D-cache invalidate by address
//!   DCISW    0xE000EF60  write-only, D-cache invalidate by set/way
//!   DCCMVAC  0xE000EF68  write-only, D-cache clean by address
//!   DCCIMVAC 0xE000EF70  write-only, D-cache clean and invalidate by address
//!   DCCISW   0xE000EF74  write-only, D-cache clean+invalidate by set/way
//!
//! Live PPB stores through `scs_files.zig` update `CSSELR` -> `CCSIDR`, `CCR`,
//! and `MEMSYSCTL.MSCR` immediately so same-chunk `setwayAll()` walks and
//! `SYSC.VSCR` cache-active hazard checks observe exact silicon state; chunk
//! boundary `poll()` keeps plain-RAM tests and direct writes synchronized too.
const std = @import("std");

const memmap = @import("../../core/memmap.zig");

const chip_root = @import("../../root.zig");

pub const geometry = @import("geometry.zig");

/// The word primed into every maintenance register, and what one still
/// reading it means: nothing was written to it this chunk.
pub const idle: u32 = 0xFFFF_FFFF;

/// The maintenance operations, in the order they are reported.
pub const Op = enum(u3) {
    icache_all,
    invalidate,
    invalidate_set_way,
    clean,
    clean_invalidate,
    clean_invalidate_set_way,

    pub fn address(self: Op) u32 {
        return switch (self) {
            .icache_all => memmap.cache.iciallu,
            .invalidate => memmap.cache.dcimvac,
            .invalidate_set_way => memmap.cache.dcisw,
            .clean => memmap.cache.dccmvac,
            .clean_invalidate => memmap.cache.dccimvac,
            .clean_invalidate_set_way => memmap.cache.dccisw,
        };
    }

    pub fn name(self: Op) []const u8 {
        return switch (self) {
            .icache_all => "I-cache invalidate all",
            .invalidate => "D-cache invalidate by address",
            .invalidate_set_way => "D-cache invalidate by set/way",
            .clean => "D-cache clean by address",
            .clean_invalidate => "D-cache clean and invalidate by address",
            .clean_invalidate_set_way => "D-cache clean and invalidate by set/way",
        };
    }
};

pub const op_count = @typeInfo(Op).@"enum".field_names.len;

/// What the cache window holds and what the firmware has asked it for.
pub const Cache = struct {
    /// The read-only geometry, as primed and updated by CSSELR.
    ctr: u32 = geometry.reportedCtr(),
    ccsidr: u32 = geometry.ccsidr.dcache,
    /// CSSELR: which cache a walk last selected (reset 0 = L1 D-cache).
    selected: u32 = geometry.csselr.dcache_l1,
    /// Boundaries at which each operation was seen, one counter per Op.
    seen: [op_count]u32 = @splat(0),
    /// Stores to CTR or CCSIDR, which are read-only on silicon.
    refused: u32 = 0,
    /// CCR.IC and CCR.DC as last read, and how often that changed.
    enables: u32 = 0,
    changes: u32 = 0,
    /// MEMSYSCTL.MSCR (0xE001_E000) as last observed (reset ICACTIVE|DCACTIVE).
    mscr: u32 = geometry.mscr.reset,
    /// Number of observed updates to MEMSYSCTL.MSCR.
    mscr_changes: u32 = 0,

    pub fn init() Cache {
        return .{};
    }

    /// A run whose firmware never touched the cache stays out of the report.
    pub fn quiet(self: *const Cache) bool {
        return self.total() == 0 and self.refused == 0 and self.changes == 0 and self.mscr_changes == 0;
    }

    /// Every maintenance boundary counted, whatever the operation.
    pub fn total(self: *const Cache) u32 {
        var sum: u32 = 0;
        for (self.seen) |boundaries| {
            sum +%= boundaries;
        }
        return sum;
    }

    pub fn count(self: *const Cache, which: Op) u32 {
        return self.seen[@backingInt(which)];
    }

    /// Boundaries at which a whole-cache set/way walk was asked for, either
    /// spelling of it.
    pub fn setWayAsked(self: *const Cache) u32 {
        return self.count(.invalidate_set_way) +% self.count(.clean_invalidate_set_way);
    }

    /// The line size the firmware reads out of this window, in bytes.
    pub fn lineBytes(self: *const Cache) u32 {
        return geometry.lineBytes(self.ctr);
    }

    /// Whether the currently selected cache level lacks geometry in CCSIDR.
    pub fn walkDeclined(self: *const Cache) bool {
        return geometry.unavailable(self.ccsidr);
    }

    pub fn icacheOn(self: *const Cache) bool {
        return self.enables & geometry.ccr.icache != 0;
    }

    pub fn dcacheOn(self: *const Cache) bool {
        return self.enables & geometry.ccr.dcache != 0;
    }

    pub fn mscrDcacheActive(self: *const Cache) bool {
        return self.mscr & geometry.mscr.dcactive != 0;
    }

    pub fn mscrIcacheActive(self: *const Cache) bool {
        return self.mscr & geometry.mscr.icactive != 0;
    }

    pub fn mscrActiveBits(self: *const Cache) u32 {
        return self.mscr & geometry.mscr.cache_active_mask;
    }

    /// True if any L1 cache enable (`CCR.{IC,DC}`) or Cortex-M85 lookup gate
    /// (`MEMSYSCTL.MSCR.{ICACTIVE,DCACTIVE}`) is still set, making a
    /// `SYSC.VSCR.VSCM` voltage-scaling transition unsafe (`TN-RA*-A0151B/E`).
    pub fn activeForVoltageScaling(self: *const Cache) bool {
        return (self.enables & geometry.ccr.both) != 0 or self.mscrActiveBits() != 0;
    }

    /// Select a cache via CSSELR and compute its architectural CCSIDR value.
    pub fn select(self: *Cache, csselr_val: u32) u32 {
        self.selected = csselr_val;
        self.ccsidr = geometry.ccsidrFor(csselr_val);
        return self.ccsidr;
    }

    /// Track a live or polled update to SCB.CCR.
    pub fn observeCcr(self: *Cache, ccr_word: u32) void {
        const next = ccr_word & geometry.ccr.both;
        if (next != self.enables) {
            self.enables = next;
            self.changes +%= 1;
        }
    }

    /// Track a live or polled update to MEMSYSCTL.MSCR.
    pub fn observeMscr(self: *Cache, mscr_word: u32) void {
        if (mscr_word != self.mscr) {
            self.mscr = mscr_word;
            self.mscr_changes +%= 1;
        }
    }

    /// Put the read-only geometry, MSCR reset gates, and maintenance sentinels
    /// in place before execution begins.
    pub fn prime(self: *Cache, core: anytype) !void {
        self.ccsidr = geometry.ccsidrFor(self.selected);
        try core.writeWord(memmap.cache.ctr, self.ctr);
        try core.writeWord(memmap.cache.csselr, self.selected);
        try core.writeWord(memmap.cache.ccsidr, self.ccsidr);
        try core.writeWord(memmap.memsysctl.mscr, self.mscr);
        inline for (@typeInfo(Op).@"enum".field_values) |value| {
            try core.writeWord((@as(Op, @fromBackingInt(@intCast(value)))).address(), idle);
        }
    }

    /// Live PPB store observer invoked by `scs_files.zig` so same-chunk
    /// `CSSELR` -> `CCSIDR` reads, read-only refusals, and `CCR`/`MSCR`
    /// updates take effect immediately.
    pub fn observeStore(self: *Cache, core: anytype, address: u32, word: u32) !void {
        switch (address) {
            memmap.cache.ctr => {
                if (word != self.ctr) self.refused +%= 1;
                try core.writeWord(memmap.cache.ctr, self.ctr);
            },
            memmap.cache.ccsidr => {
                if (word != self.ccsidr) self.refused +%= 1;
                try core.writeWord(memmap.cache.ccsidr, self.ccsidr);
            },
            memmap.cache.csselr => {
                const next = self.select(word);
                try core.writeWord(memmap.cache.ccsidr, next);
            },
            memmap.scb.ccr => self.observeCcr(word),
            memmap.memsysctl.mscr => self.observeMscr(word),
            else => {},
        }
    }

    /// Read the window, count what the firmware did to it, and leave every
    /// register reading the way silicon would leave it.
    pub fn poll(self: *Cache, core: anytype) !void {
        try self.readOnly(core, memmap.cache.ctr, self.ctr);
        const sel = try core.readWord(memmap.cache.csselr);
        if (sel != self.selected) {
            const next = self.select(sel);
            try core.writeWord(memmap.cache.ccsidr, next);
        } else {
            try self.readOnly(core, memmap.cache.ccsidr, self.ccsidr);
        }
        self.observeCcr(try core.readWord(memmap.scb.ccr));
        self.observeMscr(try core.readWord(memmap.memsysctl.mscr));
        inline for (@typeInfo(Op).@"enum".field_values) |value| {
            const which: Op = @fromBackingInt(@intCast(value));
            if (try core.readWord(which.address()) != idle) {
                self.seen[value] +%= 1;
                try core.writeWord(which.address(), idle);
            }
        }
    }

    /// One read-only register: a firmware store to it is turned away and the
    /// architectural value put back.
    fn readOnly(self: *Cache, core: anytype, at: u32, value: u32) !void {
        if (try core.readWord(at) == value) return;
        self.refused +%= 1;
        try core.writeWord(at, value);
    }
};

const test_cache = @This();

const test_memmap = chip_root.core.memmap;

/// A stand-in for the machine: the handful of PPB words this block touches,
/// answering reads and taking writes the way the plain-RAM mapping does.
const Ppb = struct {
    words: std.AutoHashMap(u32, u32),

    fn init(allocator: std.mem.Allocator) Ppb {
        return .{ .words = std.AutoHashMap(u32, u32).init(allocator) };
    }

    fn deinit(self: *Ppb) void {
        self.words.deinit();
    }

    pub fn readWord(self: *Ppb, at: u32) !u32 {
        return self.words.get(at) orelse 0;
    }

    pub fn writeWord(self: *Ppb, at: u32, value: u32) !void {
        try self.words.put(at, value);
    }
};

fn primed(ppb: *Ppb) !test_cache.Cache {
    var unit = test_cache.Cache.init();
    try unit.prime(ppb);
    return unit;
}

test "a fresh window is quiet, reports 32-byte line, L1 D-cache CCSIDR, and MSCR reset active" {
    const unit = test_cache.Cache.init();
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 32), unit.lineBytes());
    try std.testing.expectEqual(geometry.ccsidr.dcache, unit.ccsidr);
    try std.testing.expect(!unit.walkDeclined());
    try std.testing.expectEqual(geometry.mscr.reset, unit.mscr);
    try std.testing.expect(unit.mscrIcacheActive());
    try std.testing.expect(unit.mscrDcacheActive());
    try std.testing.expect(unit.activeForVoltageScaling());
}

test "priming puts CTR, L1 D-cache CCSIDR, and MEMSYSCTL.MSCR reset where firmware reads them" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try std.testing.expectEqual(@as(u32, 32), geometry.lineBytes(try ppb.readWord(test_memmap.cache.ctr)));
    try std.testing.expectEqual(geometry.ccsidr.dcache, try ppb.readWord(test_memmap.cache.ccsidr));
    try std.testing.expectEqual(geometry.mscr.reset, try ppb.readWord(test_memmap.memsysctl.mscr));
    _ = &unit;
}

test "priming leaves every maintenance port on the idle sentinel" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    _ = &unit;
    for (0..test_cache.op_count) |index| {
        const which: test_cache.Op = @fromBackingInt(@intCast(index));
        try std.testing.expectEqual(test_cache.idle, try ppb.readWord(which.address()));
    }
}

test "an untouched window counts nothing at the boundary" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 0), unit.total());
    try std.testing.expect(unit.quiet());
}

test "an ICIALLU written with zero is still seen, which the sentinel is for" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.cache.iciallu, 0);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.count(.icache_all));
    try std.testing.expectEqual(test_cache.idle, try ppb.readWord(test_memmap.cache.iciallu));
}

test "a clean by address is counted against its own register" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.cache.dccmvac, 0x2200_0000);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.count(.clean));
    try std.testing.expectEqual(@as(u32, 0), unit.count(.invalidate));
    try std.testing.expectEqual(@as(u32, 1), unit.total());
}

test "many stores inside one chunk are one boundary, and the report says so" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    for (0..128) |line| {
        try ppb.writeWord(test_memmap.cache.dccmvac, 0x2200_0000 + @as(u32, @intCast(line)) * 32);
    }
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.count(.clean));
}

test "a second chunk of maintenance is a second boundary" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.cache.dcimvac, 0x2200_0000);
    try unit.poll(&ppb);
    try ppb.writeWord(test_memmap.cache.dcimvac, 0x2200_0020);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 2), unit.count(.invalidate));
}

test "both set/way spellings land under one question and walk real L1 D-cache geometry" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.cache.dcisw, 0);
    try unit.poll(&ppb);
    try ppb.writeWord(test_memmap.cache.dccisw, 0);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 2), unit.setWayAsked());
    try std.testing.expect(!unit.walkDeclined());
}

test "CTR is read-only, so a store to it is turned away and put back" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.cache.ctr, 0xDEAD_BEEF);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.refused);
    try std.testing.expectEqual(@as(u32, 32), geometry.lineBytes(try ppb.readWord(test_memmap.cache.ctr)));
}

test "CCSIDR is read-only too, and a firmware geometry does not stick" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.cache.ccsidr, 0x0001_0032);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.refused);
    try std.testing.expectEqual(geometry.ccsidr.dcache, try ppb.readWord(test_memmap.cache.ccsidr));
}

test "CSSELR dynamically switches CCSIDR between L1 D-cache, L1 I-cache, and absent L2" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);

    // Select L1 I-cache via live store observer.
    try ppb.writeWord(test_memmap.cache.csselr, geometry.csselr.icache_l1);
    try unit.observeStore(&ppb, test_memmap.cache.csselr, geometry.csselr.icache_l1);
    try std.testing.expectEqual(geometry.ccsidr.icache, try ppb.readWord(test_memmap.cache.ccsidr));
    try std.testing.expectEqual(@as(u32, 256), geometry.sets(unit.ccsidr));
    try std.testing.expectEqual(@as(u32, 2), geometry.ways(unit.ccsidr));
    try std.testing.expectEqual(@as(u32, 0), unit.refused);

    // Select L2 (absent) via poll.
    try ppb.writeWord(test_memmap.cache.csselr, 1 << geometry.csselr.level_shift);
    try unit.poll(&ppb);
    try std.testing.expectEqual(geometry.ccsidr.unavailable, try ppb.readWord(test_memmap.cache.ccsidr));
    try std.testing.expect(unit.walkDeclined());

    // Select L1 D-cache back and walk all sets/ways as ra8_hal setwayAll() does.
    try ppb.writeWord(test_memmap.cache.csselr, geometry.csselr.dcache_l1);
    try unit.observeStore(&ppb, test_memmap.cache.csselr, geometry.csselr.dcache_l1);
    const id = try ppb.readWord(test_memmap.cache.ccsidr);
    try std.testing.expectEqual(geometry.ccsidr.dcache, id);
    const line_shift: u5 = @intCast((id & 0x7) + 4);
    const max_way: u32 = (id >> 3) & 0x3FF;
    const way_shift: u5 = @intCast(@clz(max_way));
    var sets_rem: u32 = (id >> 13) & 0x7FFF;
    var stores: u32 = 0;
    while (true) {
        var ways_rem: u32 = max_way;
        while (true) {
            const sw = (sets_rem << line_shift) | (ways_rem << way_shift);
            try std.testing.expect(sw != test_cache.idle);
            try ppb.writeWord(test_memmap.cache.dccisw, sw);
            stores += 1;
            if (ways_rem == 0) break;
            ways_rem -= 1;
        }
        if (sets_rem == 0) break;
        sets_rem -= 1;
    }
    try std.testing.expectEqual(@as(u32, 512), stores);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.count(.clean_invalidate_set_way));
}

test "MEMSYSCTL.MSCR tracks cache-active gate clearing and restoration alongside CCR" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);

    try std.testing.expect(unit.activeForVoltageScaling());

    // Turn on CCR.{IC,DC}.
    try ppb.writeWord(test_memmap.scb.ccr, geometry.ccr.both);
    try unit.observeStore(&ppb, test_memmap.scb.ccr, geometry.ccr.both);
    try std.testing.expect(unit.icacheOn());
    try std.testing.expect(unit.dcacheOn());
    try std.testing.expect(unit.activeForVoltageScaling());

    // Clearing CCR.{IC,DC} alone is NOT enough because MSCR.{ICACTIVE,DCACTIVE} are still 1.
    try ppb.writeWord(test_memmap.scb.ccr, 0);
    try unit.observeStore(&ppb, test_memmap.scb.ccr, 0);
    try std.testing.expect(!unit.icacheOn());
    try std.testing.expect(!unit.dcacheOn());
    try std.testing.expect(unit.activeForVoltageScaling());

    // Clearing MSCR.{ICACTIVE,DCACTIVE} while preserving other MSCR bits makes VSCR safe.
    const mscr_quiesced: u32 = 0x0A;
    try ppb.writeWord(test_memmap.memsysctl.mscr, mscr_quiesced);
    try unit.observeStore(&ppb, test_memmap.memsysctl.mscr, mscr_quiesced);
    try std.testing.expect(!unit.activeForVoltageScaling());
    try std.testing.expectEqual(@as(u32, 1), unit.mscr_changes);

    // Restoring MSCR.{ICACTIVE,DCACTIVE} marks active again.
    const mscr_restored = mscr_quiesced | geometry.mscr.cache_active_mask;
    try ppb.writeWord(test_memmap.memsysctl.mscr, mscr_restored);
    try unit.observeStore(&ppb, test_memmap.memsysctl.mscr, mscr_restored);
    try std.testing.expect(unit.activeForVoltageScaling());
    try std.testing.expectEqual(mscr_restored, unit.mscr);
}

test "turning a cache on is noticed once, not on every boundary" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.scb.ccr, geometry.ccr.icache);
    try unit.poll(&ppb);
    try unit.poll(&ppb);
    try std.testing.expect(unit.icacheOn());
    try std.testing.expect(!unit.dcacheOn());
    try std.testing.expectEqual(@as(u32, 1), unit.changes);
}

test "both caches on reads as both, and the run is no longer quiet" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = try primed(&ppb);
    try ppb.writeWord(test_memmap.scb.ccr, geometry.ccr.both);
    try unit.poll(&ppb);
    try std.testing.expect(unit.icacheOn());
    try std.testing.expect(unit.dcacheOn());
    try std.testing.expect(!unit.quiet());
}

test "every operation names itself and its own register" {
    var seen = std.AutoHashMap(u32, void).init(std.testing.allocator);
    defer seen.deinit();
    for (0..test_cache.op_count) |index| {
        const which: test_cache.Op = @fromBackingInt(@intCast(index));
        try std.testing.expect(which.name().len != 0);
        try std.testing.expect(!seen.contains(which.address()));
        try seen.put(which.address(), {});
    }
}

test {
    _ = geometry;
}
