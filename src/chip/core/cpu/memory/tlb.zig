//! Fast-path direct-access TLB and bus wrapper for aligned unguarded
//! DTCM, SRAM, and MRAM accesses (RA8EMU-1418).
//!
//! Strictly respects MPU (`mpu_armed`), TrustZone SAU/IDAU (`bus.Bus.gate`),
//! watchpoints (`watch_active`), SRAM ECC hooks (`sram_ecc_active`), write
//! observers, touched-page tracking, and `CodeLines` invalidation. Any guarded,
//! unaligned, cross-page, non-RAM, or read-only-write access falls back cleanly
//! to the slow bus path.
const std = @import("std");

const bus = @import("../bus.zig");
const Initiator = @import("initiator.zig").Initiator;
const memory_bus = @import("bus.zig");
const memory_map = @import("../../machine/memory.zig");
const Store = @import("store.zig").Store;

const chip_root = @import("../../../root.zig");

const page_shift: u5 = 12;
pub const page_size: u32 = 1 << page_shift;
const page_mask: u32 = page_size - 1;
pub const entries: usize = 64;

const invalid_tag: u32 = 0xFFFF_FFFF;

pub const Entry = struct {
    /// 4 KiB-aligned guest page base address, or `invalid_tag` when empty.
    tag: u32 = invalid_tag,
    /// Canonical region base for `touched` / `observer` accounting.
    canonical_base: u32 = 0,
    /// Byte offset of this page within the canonical backing region.
    region_offset: u32 = 0,
    /// Host pointer to the start of this backing page.
    host: [*]u8 = undefined,
    /// Valid bytes within this page (at most `page_size`).
    limit: u16 = 0,
    writable: bool = false,
    is_sram: bool = false,
    track_code: bool = false,
};

pub const FastTlb = struct {
    table: [entries]Entry = @splat(.{}),
    store_epoch: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn invalidate(self: *FastTlb) void {
        for (&self.table) |*slot| {
            slot.tag = invalid_tag;
        }
    }

    inline fn syncEpoch(self: *FastTlb, store: *Store) void {
        const epoch = store.effectiveTlbEpoch();
        if (self.store_epoch != epoch) {
            self.invalidate();
            self.store_epoch = epoch;
        }
    }

    inline fn lookup(self: *FastTlb, store: *Store, address: u32) ?*const Entry {
        self.syncEpoch(store);
        const page = address & ~page_mask;
        const slot = &self.table[(address >> page_shift) & (entries - 1)];
        if (slot.tag == page) {
            self.hits += 1;
            return slot;
        }
        return self.refill(store, slot, page);
    }

    fn refill(self: *FastTlb, store: *Store, slot: *Entry, page: u32) ?*const Entry {
        self.misses += 1;
        const resolved = resolvePage(store, page) orelse return null;
        slot.* = resolved;
        return slot;
    }

    /// Fast-path aligned read of 1, 2, or 4 bytes from DTCM/SRAM/MRAM.
    /// Returns false to fall back to the slow path.
    pub inline fn tryRead(
        self: *FastTlb,
        store: *Store,
        sram_ecc_active: ?*const bool,
        address: u32,
        into: []u8,
    ) bool {
        if (!isAlignedFast(address, into.len)) return false;
        const entry = self.lookup(store, address) orelse return false;
        if (eccActive(entry, sram_ecc_active)) return false;
        const off: usize = address & page_mask;
        if (off + into.len > entry.limit) return false;
        copyFast(into, entry.host[off..][0..into.len]);
        return true;
    }

    /// Fast-path aligned write of 1, 2, or 4 bytes to writable DTCM/SRAM/MRAM.
    /// Returns false to fall back to the slow path.
    pub inline fn tryWrite(
        self: *FastTlb,
        store: *Store,
        initiator: Initiator,
        sram_ecc_active: ?*const bool,
        notify_lines: bool,
        address: u32,
        bytes: []const u8,
    ) bool {
        if (!isAlignedFast(address, bytes.len)) return false;
        const entry = self.lookup(store, address) orelse return false;
        if (!entry.writable or eccActive(entry, sram_ecc_active)) return false;
        const off: usize = address & page_mask;
        if (off + bytes.len > entry.limit) return false;
        const dest = entry.host[off..][0..bytes.len];
        recordWrite(store, initiator, entry, off, dest, bytes);
        copyFast(dest, bytes);
        if (notify_lines and entry.track_code) store.fan().notify(address, bytes.len);
        return true;
    }
};

inline fn eccActive(entry: *const Entry, sram_ecc_active: ?*const bool) bool {
    if (!entry.is_sram) return false;
    const active = sram_ecc_active orelse return false;
    return active.*;
}

inline fn recordWrite(
    store: *Store,
    initiator: Initiator,
    entry: *const Entry,
    page_off: usize,
    dest: []const u8,
    bytes: []const u8,
) void {
    const canonical_off = @as(usize, entry.region_offset) + page_off;
    if (entry.is_sram) memory_bus.noteTouched(store, entry.canonical_base, canonical_off, bytes.len);
    if (store.trail()) |o| {
        o.bytes(.{
            .base = entry.canonical_base,
            .offset = canonical_off,
            .initiator = initiator,
            .pre = dest,
            .new = bytes,
        });
    }
}

/// Direct-access bus wrapper sitting in front of `BoardBus` / slow bus for
/// aligned unguarded DTCM/SRAM/MRAM accesses (RA8EMU-1418).
pub const FastBus = struct {
    inner: bus.Bus = undefined,
    store: *Store = undefined,
    initiator: Initiator = .none,
    mpu_armed: ?*const bool = null,
    watch_active: ?*const bool = null,
    tlb: FastTlb = .{},

    pub fn init(
        inner: bus.Bus,
        store: *Store,
        initiator: Initiator,
        mpu_armed: ?*const bool,
        watch_active: ?*const bool,
    ) FastBus {
        return .{
            .inner = inner,
            .store = store,
            .initiator = initiator,
            .mpu_armed = mpu_armed,
            .watch_active = watch_active,
        };
    }

    pub fn view(self: *FastBus) bus.Bus {
        return .{
            .ctx = self,
            .vtable = &.{
                .read = read,
                .write = write,
                .latch = latch,
                .repeat = repeat,
                .peek = peek,
                .allowsExec = allowsExec,
                .touchesPeriph = touchesPeriph,
            },
            .direct = self.inner.direct,
            .gate = self.inner.gate,
            .miss = self.inner.miss,
            .tally = self.inner.tally,
            .peer = self.inner.peer,
            .lines = self.inner.lines,
            .register_state = self.inner.register_state,
        };
    }

    inline fn guarded(self: *const FastBus) bool {
        if (self.mpu_armed) |armed| {
            if (armed.*) return true;
        }
        if (self.watch_active) |active| {
            if (active.*) return true;
        }
        return false;
    }

    inline fn liveSramEcc(self: *const FastBus) ?*const bool {
        return if (self.store.sramEcc()) |hook| hook.active else null;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        if (!self.guarded()) {
            if (self.tlb.tryRead(self.store, self.liveSramEcc(), address, into)) return;
        }
        return self.inner.vtable.read(self.inner.ctx, address, into);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        if (!self.guarded()) {
            // `Bus.write` already notified `self.inner.lines` before calling vtable.write.
            const notify_lines = self.inner.lines == null;
            if (self.tlb.tryWrite(
                self.store,
                self.initiator,
                self.liveSramEcc(),
                notify_lines,
                address,
                bytes,
            )) return;
        }
        return self.inner.vtable.write(self.inner.ctx, address, bytes);
    }

    fn latch(ctx: *anyopaque, address: u32, bits: u32) bus.Error!void {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        return self.inner.latch(address, bits);
    }

    fn repeat(ctx: *anyopaque, address: u32, len: usize, times: u64) bool {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        return self.inner.repeat(address, len, times);
    }

    fn peek(ctx: *anyopaque, address: u32, into: []u8) bool {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        return self.inner.peek(address, into);
    }

    fn allowsExec(ctx: *anyopaque, address: u32, len: usize) bool {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        return self.inner.allowsExec(address, len);
    }

    fn touchesPeriph(ctx: *anyopaque, address: u32, len: usize) ?bool {
        const self: *FastBus = @ptrCast(@alignCast(ctx));
        return self.inner.touchesPeriph(address, len);
    }
};

inline fn isAlignedFast(address: u32, len: usize) bool {
    return switch (len) {
        1 => true,
        2 => (address & 1) == 0,
        4 => (address & 3) == 0,
        else => false,
    };
}

inline fn copyFast(dst: []u8, src: []const u8) void {
    switch (src.len) {
        1 => dst[0] = src[0],
        2 => dst[0..2].* = src[0..2].*,
        4 => dst[0..4].* = src[0..4].*,
        else => @memcpy(dst, src),
    }
}

/// Resolve a 4 KiB page inside fixed on-chip DTCM, SRAM, or MRAM (and their
/// Non-secure aliases when backed by fixed pages). Off-chip SDRAM, OSPI, PPB,
/// MMIO, and extra option windows return null so they stay on the slow path.
pub fn resolvePage(store: *Store, page: u32) ?Entry {
    if (store.port) |*port| {
        if (port.geometry.overlaps(page, page_size)) return null;
    }
    const desc = store.map_desc;
    const regions = desc.regions[0..@min(desc.regions.len, memory_map.max_regions)];
    for (regions) |reg| {
        if (!isFastRegion(reg) or !reg.covers(page, 1)) continue;
        const backing = memory_bus.fastBacking(store, reg.base) orelse return null;
        const writable = reg.perms.write and !(reg.role == .flash and store.codeMram() != null);
        return buildEntry(page, reg.base, page - reg.base, backing, writable, reg.role == .sram, reg.track_code);
    }
    return resolveAliasPage(store, desc, page);
}

fn resolveAliasPage(store: *Store, desc: *const memory_map.MemoryMap, page: u32) ?Entry {
    const aliases = desc.aliases[0..@min(desc.aliases.len, memory_map.max_aliases)];
    for (aliases, 0..) |alias, idx| {
        if (!alias.perms.read or !alias.covers(page, 1)) continue;
        const backing = store.alias_pages[idx] orelse return null;
        const target_idx = desc.indexOf(alias.of) orelse return null;
        const target = desc.regions[target_idx];
        if (!isFastRegion(target)) return null;
        return buildEntry(
            page,
            alias.of,
            page - alias.view,
            backing,
            alias.perms.write and target.perms.write and !(target.role == .flash and store.codeMram() != null),
            target.role == .sram,
            target.track_code,
        );
    }
    return null;
}

fn isFastRegion(reg: memory_map.Region) bool {
    if (!reg.perms.read) return false;
    return switch (reg.role) {
        .flash, .sram => true,
        .other => reg.track_code,
        .sdram, .ppb => false,
    };
}

fn buildEntry(
    page: u32,
    canonical_base: u32,
    region_offset: u32,
    backing: []u8,
    writable: bool,
    is_sram: bool,
    track_code: bool,
) ?Entry {
    if (region_offset >= backing.len) return null;
    const avail = @min(backing.len - region_offset, page_size);
    return .{
        .tag = page,
        .canonical_base = canonical_base,
        .region_offset = region_offset,
        .host = backing.ptr + region_offset,
        .limit = @intCast(avail),
        .writable = writable,
        .is_sram = is_sram,
        .track_code = track_code,
    };
}

test "FastBus bypasses slow dispatch for aligned DTCM, SRAM, and MRAM accesses" {
    var store = try Store.init(null);
    defer store.deinit();
    var spy: SlowSpy = .{ .store = &store };
    var fast = FastBus.init(spy.view(), &store, .cpu0, null, null);
    const view = fast.view();

    try view.writeWord(test_memmap.dtcm_base + 0x100, 0x1122_3344);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try view.readWord(test_memmap.dtcm_base + 0x100));
    try view.writeWord(test_memmap.sram_base + 0x200, 0xCAFE_BABE);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try view.readWord(test_memmap.ns_sram_base + 0x200));
    try view.writeWord(test_memmap.mram_base + 0x300, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try view.readWord(test_memmap.ns_mram_base + 0x300));
    try std.testing.expectEqual(@as(usize, 0), spy.reads);
    try std.testing.expectEqual(@as(usize, 0), spy.writes);
    try std.testing.expect(fast.tlb.hits > 0);
}

test "FastBus falls back to slow path when MPU, watchpoint, or unaligned access triggers" {
    var store = try Store.init(null);
    defer store.deinit();
    var spy: SlowSpy = .{ .store = &store };
    var mpu_armed = false;
    var watch_active = false;
    var fast = FastBus.init(spy.view(), &store, .cpu0, &mpu_armed, &watch_active);
    const view = fast.view();

    // Unaligned word falls back to slow bus.
    try view.writeWord(test_memmap.dtcm_base + 2, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(usize, 1), spy.writes);
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), try view.readWord(test_memmap.dtcm_base + 2));
    try std.testing.expectEqual(@as(usize, 1), spy.reads);

    // MPU armed forces slow path.
    mpu_armed = true;
    try view.writeWord(test_memmap.dtcm_base + 0x40, 0x5555_6666);
    try std.testing.expectEqual(@as(usize, 2), spy.writes);
    mpu_armed = false;

    // Watchpoint active forces slow path.
    watch_active = true;
    _ = try view.readWord(test_memmap.dtcm_base + 0x40);
    try std.testing.expectEqual(@as(usize, 2), spy.reads);
    watch_active = false;

    // PPB / unmapped falls back to slow path.
    try std.testing.expectError(bus.Error.Unmapped, view.readWord(0x4000_0000));
    try std.testing.expectEqual(@as(usize, 3), spy.reads);
}

test "FastBus respects TrustZone SAU/IDAU gate and invalidates CodeLines on fast writes" {
    var store = try Store.init(null);
    defer store.deinit();
    var spy: SlowSpy = .{ .store = &store };

    const attr_fn = struct {
        fn state(_: *anyopaque, address: u32) chip_root.core.cpu.cpu.attribution.State {
            return if (address >= test_memmap.ns_sram_base) .non_secure else .secure;
        }
    }.state;
    var dummy: u8 = 0;
    var cur_state: test_Banked = .non_secure;
    var gate: test_Gate = .{
        .source = .{ .context = &dummy, .stateFn = attr_fn },
        .current = &cur_state,
        .armed = true,
    };
    var inner = spy.view();
    inner.gate = &gate;
    var fast = FastBus.init(inner, &store, .cpu0, null, null);
    const view = fast.view();

    // Non-secure core refused access to Secure DTCM.
    try std.testing.expectError(bus.Error.SecurityViolation, view.readWord(test_memmap.dtcm_base));
    try std.testing.expectError(bus.Error.SecurityViolation, view.writeWord(test_memmap.dtcm_base, 1));
    // Non-secure core allowed access to NS SRAM via fast path.
    try view.writeWord(test_memmap.ns_sram_base + 0x80, 0x1234_5678);
    try std.testing.expectEqual(@as(usize, 0), spy.writes);

    // CodeLines invalidation fires when writing over marked DTCM code line.
    cur_state = .secure;
    const cache = try std.testing.allocator.create(test_BlockCache);
    defer std.testing.allocator.destroy(cache);
    cache.init();
    try store.fanMut().attach(&cache.lines);
    defer store.fanMut().detach(&cache.lines);
    try view.writeWord(test_memmap.dtcm_base + 0x100, 0xE7FE_2001);
    _ = cache.next(view, chip_root.core.cpu.decode.profile.Profile.m85, test_memmap.dtcm_base + 0x100).?;
    try view.writeWord(test_memmap.dtcm_base + 0x100, 0xE7FE_2009);
    try std.testing.expect(cache.lines.dirty);
    const after = cache.next(view, chip_root.core.cpu.decode.profile.Profile.m85, test_memmap.dtcm_base + 0x100).?;
    try std.testing.expectEqual(@as(u16, 0x2009), after.instr.hw1);
    try std.testing.expectEqual(@as(u64, 1), cache.dropped);

    // Store.wipe bumps tlb_epoch and invalidates cached entries.
    const epoch_before = fast.tlb.store_epoch;
    store.wipe();
    try std.testing.expectEqual(@as(u32, 0), try view.readWord(test_memmap.dtcm_base + 0x100));
    try std.testing.expect(fast.tlb.store_epoch != epoch_before);
}

const test_memmap = chip_root.core.memmap;
const test_BlockCache = chip_root.core.cpu.block_cache.BlockCache;
const test_Gate = chip_root.core.cpu.cpu.data_gate.Gate;
const test_Banked = chip_root.core.banked.State;

const SlowSpy = struct {
    store: *Store,
    reads: usize = 0,
    writes: usize = 0,

    fn view(self: *SlowSpy) bus.Bus {
        return .{
            .ctx = self,
            .vtable = &.{ .read = read, .write = write },
            .lines = self.store.fanMut(),
        };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *SlowSpy = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        self.store.read(.cpu0, address, into) catch return bus.Error.Unmapped;
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *SlowSpy = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        self.store.write(.cpu0, address, bytes) catch return bus.Error.Unmapped;
    }
};

test "FastBus observes SRAM ECC hooks attached after FastBus.init" {
    var store = try Store.init(null);
    defer store.deinit();
    var spy: SlowSpy = .{ .store = &store };
    var fast = FastBus.init(spy.view(), &store, .cpu0, null, null);
    const view = fast.view();

    try view.writeWord(test_memmap.sram_base + 0x40, 0x1122_3344);
    try std.testing.expectEqual(@as(usize, 0), spy.writes);

    var ecc_active = true;
    const dummy_hook = struct {
        fn onRead(_: *anyopaque, _: []const u8, _: usize, _: []u8) bool {
            return false;
        }
        fn onWrite(_: *anyopaque, _: []const u8, _: usize, _: []const u8) bool {
            return false;
        }
    };
    store.sram_ecc = .{
        .context = &ecc_active,
        .active = &ecc_active,
        .onRead = dummy_hook.onRead,
        .onWrite = dummy_hook.onWrite,
    };
    try view.writeWord(test_memmap.sram_base + 0x40, 0x5566_7788);
    try std.testing.expectEqual(@as(usize, 1), spy.writes);
    // DTCM stays on the fast path while SRAM ECC is active.
    try view.writeWord(test_memmap.dtcm_base + 0x40, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(usize, 1), spy.writes);
}
