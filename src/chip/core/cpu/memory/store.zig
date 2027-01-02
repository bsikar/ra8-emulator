//! The Zig core's host-backed memory store. Region ownership, aliases, and
//! permissions come from the machine's `MemoryMap` (RA8EMU-1343); off-chip
//! SDRAM and OSPI sit behind the external port when attached (RA8EMU-1041).
const builtin = @import("builtin");
const std = @import("std");

const code_lines = @import("../code_lines.zig");
const code_mram = @import("code_mram.zig");
const external_port = @import("external_port.zig");
const extra = @import("extra.zig");
const Initiator = @import("initiator.zig").Initiator;
const memmap = @import("../../memmap.zig");
const memory_map = @import("../../machine/memory.zig");
const observer = @import("observer.zig");
const option_window = @import("../../../periph/mram/window.zig");
const sram_ecc = @import("sram_ecc.zig");
const touched_api = @import("touched.zig");

pub const Error = error{OutOfMemory};
const AccessError = error{Unmapped} || Error;
const MapError = extra.Error;
const Located = struct { base: u32, offset: usize, bytes: []const u8 };
const LocatedMut = struct { base: u32, offset: usize, bytes: []u8 };
pub const SdramSet = std.StaticBitSet(128 * 1024 * 1024 / 4096);
pub const Store = struct {
    map_desc: *const memory_map.MemoryMap = &memory_map.ra8,
    touched: touched_api.Tracker = .{},
    sdram_resident: SdramSet = .empty,
    sdram_demand_zero: bool = false,
    pages: [memory_map.max_regions]?[]u8 = @splat(null),
    alias_pages: [memory_map.max_aliases]?[]u8 = @splat(null),
    owned: [memory_map.max_regions]bool = @splat(false),
    extra: extra.Extra = .{},
    port: ?external_port.Port = null,
    owns_port: bool = false,
    observer: ?*const observer.Observer = null,
    sram_ecc: ?sram_ecc.Hook = null,
    code_mram: ?code_mram.Hook = null,
    fanout: code_lines.Fanout = .{},
    lender: ?*Store = null,
    tlb_epoch: u32 = 1,

    /// Combined TLB invalidation epoch incorporating the lender store (CPU0)
    /// when this store borrows shared RAM/external memory (RA8EMU-1637).
    pub fn effectiveTlbEpoch(self: *const Store) u64 {
        const lender_epoch: u64 = if (self.lender) |first| first.tlb_epoch else 0;
        return (lender_epoch << 32) | @as(u64, self.tlb_epoch);
    }
    pub fn init(lender: ?*Store) Error!Store {
        return initFor(lender, if (lender) |first| first.map_desc else &memory_map.ra8);
    }
    pub fn initFor(lender: ?*Store, desc: *const memory_map.MemoryMap) Error!Store {
        var self: Store = .{
            .map_desc = desc,
            .touched = .{ .sram_base = desc.sramBase(), .sdram_base = desc.sdramBase() },
            .fanout = .{ .layout = code_lines.Layout.fromMap(desc) },
        };
        errdefer self.deinit();
        const count = @min(desc.regions.len, memory_map.max_regions);
        for (desc.regions[0..count], 0..) |entry, index| {
            if (lender) |first| if (entry.shared) {
                self.pages[index] = first.pages[index];
                continue;
            };
            self.pages[index] = try allocate(entry.size);
            self.owned[index] = true;
        }
        if (lender) |first| {
            self.port = first.port;
            self.sdram_demand_zero = first.sdram_demand_zero;
            self.sram_ecc = first.sram_ecc;
            self.code_mram = first.code_mram;
        }
        self.lender = lender;
        self.syncAliases();
        return self;
    }
    pub fn attachExternal(self: *Store, port: external_port.Port) void {
        if (self.sdramIndex()) |idx| {
            if (self.owned[idx]) if (self.pages[idx]) |old| unmapPage(old);
            self.pages[idx] = port.sdram;
            self.owned[idx] = false;
        }
        self.syncAliases();
        self.port = port;
        self.owns_port = true;
        self.sdram_demand_zero = port.demand_zero;
        self.sdram_resident = .empty;
        self.barrier(.attach_external);
    }
    fn syncAliases(self: *Store) void {
        const count = @min(self.map_desc.aliases.len, memory_map.max_aliases);
        for (self.map_desc.aliases[0..count], 0..) |alias, idx| {
            self.alias_pages[idx] = if (self.map_desc.indexOf(alias.of)) |target| self.pages[target] else null;
        }
    }
    pub fn deinit(self: *Store) void {
        if (self.owns_port) if (self.sdramIndex()) |idx| {
            self.pages[idx] = null;
        };
        for (&self.pages, &self.owned) |*held, *mine| {
            if (mine.*) if (held.*) |bytes| unmapPage(bytes);
            held.* = null;
            mine.* = false;
        }
        @memset(&self.alias_pages, null);
        self.extra.deinit();
        self.port = null;
        self.owns_port = false;
        self.observer = null;
        self.sram_ecc = null;
        self.code_mram = null;
        self.lender = null;
        self.tlb_epoch +%= 1;
    }
    pub fn wipe(self: *Store) void {
        if (self.owns_port) self.wipeSdram();
        self.touched = .{ .sram_base = self.map_desc.sramBase(), .sdram_base = self.map_desc.sdramBase() };
        self.barrier(.wipe);
        for (self.pages, self.owned) |held, mine| {
            if (mine and held != null) @memset(held.?, 0);
        }
        self.extra.deinit();
        self.notifyCodeRanges();
    }
    fn wipeSdram(self: *Store) void {
        const sdram = self.port.?.sdram;
        if (self.sdram_demand_zero and sdram.len <= 128 * 1024 * 1024) {
            var it = self.sdram_resident.iterator(.{});
            while (it.next()) |page| {
                const off = page * 4096;
                if (off < sdram.len) @memset(sdram[off..@min(off + 4096, sdram.len)], 0);
            }
            self.sdram_resident = .empty;
        } else @memset(sdram, 0);
    }
    pub fn sdramResident(self: *const Store) *const SdramSet {
        return if (self.lender) |first| first.sdramResident() else &self.sdram_resident;
    }
    pub fn noteSdramResident(self: *Store, offset: usize, len: usize) void {
        if (len == 0) return;
        if (self.lender) |first| return first.noteSdramResident(offset, len);
        const end = @min((offset + len - 1) / 4096 + 1, self.sdram_resident.capacity());
        var page = offset / 4096;
        while (page < end) : (page += 1) {
            self.sdram_resident.set(page);
        }
    }
    pub fn touches(self: *const Store) *const touched_api.Tracker {
        return if (self.lender) |first| first.touches() else &self.touched;
    }
    pub fn touchesMut(self: *Store) *touched_api.Tracker {
        return if (self.lender) |first| first.touchesMut() else &self.touched;
    }
    pub fn region(self: *const Store, base: u32) ?[]const u8 {
        return self.pages[self.canonicalIndex(base) orelse return null];
    }
    pub fn span(self: *const Store, address: u32, len: usize) ?[]const u8 {
        return (self.locate(address, len) orelse return null).bytes;
    }
    pub fn locate(self: *const Store, address: u32, len: usize) ?Located {
        if (self.map_desc.enforce_extra_mram_holes and option_window.isHoleAccess(address, len)) return null;
        if (self.port) |*port| {
            if (port.geometry.locate(address, len)) |hit| {
                if (hit.kind == .sdram) return .{
                    .base = self.sdramBase(),
                    .offset = hit.offset,
                    .bytes = port.sdram[hit.offset..][0..len],
                };
                return null;
            }
            if (port.geometry.overlaps(address, len)) return null;
        }
        if (self.locateFixedRead(address, len)) |hit| return hit;
        const hit = self.extra.locate(address, len) orelse return null;
        return .{ .base = hit.base, .offset = hit.offset, .bytes = hit.bytes };
    }
    fn locateFixedRead(self: *const Store, address: u32, len: usize) ?Located {
        const regions = self.map_desc.regions[0..@min(self.map_desc.regions.len, memory_map.max_regions)];
        for (regions, 0..) |entry, idx| {
            if (!entry.covers(address, len)) continue;
            if (!entry.perms.read) return null;
            const off = address - entry.base;
            const bytes = sliceOf([]const u8, self.pages[idx] orelse return null, off, len) orelse return null;
            return .{ .base = entry.base, .offset = off, .bytes = bytes };
        }
        const aliases = self.map_desc.aliases[0..@min(self.map_desc.aliases.len, memory_map.max_aliases)];
        for (aliases, 0..) |alias, idx| {
            if (!alias.covers(address, len)) continue;
            if (!alias.perms.read) return null;
            const off = address - alias.view;
            if (self.alias_pages[idx]) |b| {
                const bytes = sliceOf([]const u8, b, off, len) orelse return null;
                return .{ .base = alias.of, .offset = off, .bytes = bytes };
            }
            const hit = self.extra.locate(alias.of + off, len) orelse return null;
            return .{ .base = hit.base, .offset = hit.offset, .bytes = hit.bytes };
        }
        return null;
    }
    pub fn locateMut(self: *Store, address: u32, len: usize) ?LocatedMut {
        return self.locateWritable(address, len, false);
    }
    fn locateWritable(self: *Store, address: u32, len: usize, check_perm: bool) ?LocatedMut {
        if (self.map_desc.enforce_extra_mram_holes and option_window.isHoleAccess(address, len)) return null;
        if (self.port) |*port| {
            if (port.geometry.locate(address, len)) |hit| {
                if (hit.kind == .sdram) return .{
                    .base = self.sdramBase(),
                    .offset = hit.offset,
                    .bytes = port.sdram[hit.offset..][0..len],
                };
                return null;
            }
            if (port.geometry.overlaps(address, len)) return null;
        }
        if (self.locateFixedMut(address, len, check_perm)) |hit| return hit;
        const hit = self.extra.locateMut(address, len) orelse return null;
        return .{ .base = hit.base, .offset = hit.offset, .bytes = hit.bytes };
    }
    fn locateFixedMut(self: *Store, address: u32, len: usize, check_perm: bool) ?LocatedMut {
        const regions = self.map_desc.regions[0..@min(self.map_desc.regions.len, memory_map.max_regions)];
        for (regions, 0..) |entry, idx| {
            if (!entry.covers(address, len)) continue;
            if (check_perm and !entry.perms.write) return null;
            const off = address - entry.base;
            const bytes = sliceOf([]u8, self.pages[idx] orelse return null, off, len) orelse return null;
            return .{ .base = entry.base, .offset = off, .bytes = bytes };
        }
        const aliases = self.map_desc.aliases[0..@min(self.map_desc.aliases.len, memory_map.max_aliases)];
        for (aliases, 0..) |alias, idx| {
            if (!alias.covers(address, len)) continue;
            if (check_perm and !alias.perms.write) return null;
            const off = address - alias.view;
            if (self.alias_pages[idx]) |b| {
                return .{ .base = alias.of, .offset = off, .bytes = sliceOf([]u8, b, off, len) orelse return null };
            }
            const hit = self.extra.locateMut(alias.of + off, len) orelse return null;
            return .{ .base = hit.base, .offset = hit.offset, .bytes = hit.bytes };
        }
        return null;
    }
    pub fn read(self: *Store, initiator: Initiator, address: u32, into: []u8) AccessError!void {
        if (into.len == 0) return;
        if (self.port) |*port| if (port.geometry.locate(address, into.len)) |hit| {
            if (!port.readExternal(initiator, hit, into)) return AccessError.Unmapped;
            return;
        };
        const hit = self.locate(address, into.len) orelse return AccessError.Unmapped;
        if (sram_ecc.onRead(self, initiator, hit.base, hit.offset, into)) return;
        @memcpy(into, hit.bytes);
    }
    pub fn write(self: *Store, initiator: Initiator, address: u32, bytes: []const u8) AccessError!void {
        return self.writeMode(initiator, address, bytes, true);
    }
    pub fn program(self: *Store, initiator: Initiator, address: u32, bytes: []const u8) AccessError!void {
        return self.writeMode(initiator, address, bytes, false);
    }
    fn writeMode(self: *Store, init_by: Initiator, address: u32, bytes: []const u8, check_perm: bool) AccessError!void {
        if (bytes.len == 0) return;
        if (self.port) |*port| if (port.geometry.locate(address, bytes.len)) |hit| {
            return self.writeExternal(port, init_by, hit, bytes);
        };
        const target = self.locateWritable(address, bytes.len, check_perm) orelse return AccessError.Unmapped;
        if (check_perm and !code_mram.allowWrite(self, init_by, target.base, address, bytes.len)) return;
        if (sram_ecc.onWrite(self, init_by, target.base, target.offset, bytes)) return;
        self.hookBytes(init_by, target.base, target.offset, target.bytes, bytes);
        @memcpy(target.bytes, bytes);
    }
    fn writeExternal(
        self: *Store,
        port: *external_port.Port,
        initiator: Initiator,
        hit: external_port.Hit,
        bytes: []const u8,
    ) AccessError!void {
        switch (hit.kind) {
            .ospi => if (!(try port.flash.write(hit.offset, bytes))) return AccessError.Unmapped,
            .sdram => {
                if (!port.sdramOpen(initiator)) return;
                const dest = port.sdram[hit.offset..][0..bytes.len];
                self.hookBytes(initiator, self.sdramBase(), hit.offset, dest, bytes);
                @memcpy(dest, bytes);
            },
        }
        port.meter.note(initiator, hit, .write, bytes.len);
    }
    pub fn rawWrite(self: *Store, address: u32, bytes: []const u8) AccessError!void {
        try self.rawWriteInner(address, bytes, true);
    }
    /// Restore a CoW golden page without firing observers, ECC hooks, or full-range fanout.
    pub fn restorePage(self: *Store, address: u32, bytes: []const u8) AccessError!void {
        try self.rawWriteInner(address, bytes, false);
    }
    fn rawWriteInner(self: *Store, address: u32, bytes: []const u8, notify_all: bool) AccessError!void {
        if (bytes.len == 0) return;
        self.tlb_epoch +%= 1;
        self.touchesMut().invalidate();
        if (self.port) |*port| if (port.geometry.locate(address, bytes.len)) |hit| {
            switch (hit.kind) {
                .ospi => port.flash.rawWrite(hit.offset, bytes),
                .sdram => {
                    self.noteSdramResident(hit.offset, bytes.len);
                    @memcpy(port.sdram[hit.offset..][0..bytes.len], bytes);
                },
            }
            return;
        };
        const target = self.locateMut(address, bytes.len) orelse return AccessError.Unmapped;
        @memcpy(target.bytes, bytes);
        if (notify_all) {
            self.notifyCodeRanges();
        } else {
            self.fan().notify(address -| 2, bytes.len + @min(@as(usize, 2), address));
        }
    }
    pub fn barrier(self: *Store, event: observer.Barrier) void {
        self.tlb_epoch +%= 1;
        if (event == .snapshot_load) self.touchesMut().invalidate();
        if (self.trail()) |o| o.barrier(event);
    }
    pub fn backed(self: *const Store, address: u32, len: usize) bool {
        if (self.port) |*port| if (port.geometry.locate(address, len) != null) return true;
        return self.span(address, len) != null;
    }
    pub fn allowsExec(self: *const Store, address: u32, len: usize) bool {
        return self.map_desc.allowsExec(address, len) orelse self.backed(address, len);
    }
    pub fn map(self: *Store, base: u32, size: u32) MapError!void {
        if (self.map_desc.overlapsFixed(base, size) or self.span(base, 1) != null) return MapError.Mapped;
        if (self.map_desc.has_external and external_port.supportedOverlap(base, size)) return MapError.Mapped;
        try self.extra.map(base, size);
        self.barrier(.{ .mapped = .{ .base = base, .size = size } });
    }
    pub fn hasExtra(self: *const Store, base: u32) bool {
        return self.extra.locateRaw(base, 1) != null;
    }
    pub fn setExtraEnabled(self: *Store, base: u32, enabled: bool) void {
        if (self.extra.setEnabled(base, enabled)) {
            self.tlb_epoch +%= 1;
        }
    }
    pub fn fan(self: *const Store) *const code_lines.Fanout {
        return if (self.lender) |first| first.fan() else &self.fanout;
    }
    pub fn fanMut(self: *Store) *code_lines.Fanout {
        return if (self.lender) |first| first.fanMut() else &self.fanout;
    }
    pub fn trail(self: *const Store) ?*const observer.Observer {
        return self.observer orelse if (self.lender) |first| first.trail() else null;
    }
    pub fn ownsBase(self: *const Store, base: u32) bool {
        if (self.canonicalIndex(base)) |idx| return self.owned[idx];
        return (self.owns_port and base == self.sdramBase()) or self.extra.locate(base, 1) != null;
    }
    pub fn sramEcc(self: *const Store) ?sram_ecc.Hook {
        return if (self.lender) |first| first.sramEcc() else self.sram_ecc;
    }
    pub fn codeMram(self: *const Store) ?code_mram.Hook {
        return if (self.lender) |first| first.codeMram() else self.code_mram;
    }
    pub fn notifyCodeRanges(self: *const Store) void {
        const count = @min(self.map_desc.regions.len, memory_map.max_regions);
        for (self.map_desc.regions[0..count], self.owned[0..count]) |entry, mine| {
            if (mine and entry.track_code) self.fan().notify(entry.base, entry.size);
        }
    }
    pub fn mutRegion(self: *Store, base: u32) ?[]u8 {
        return self.pages[self.canonicalIndex(base) orelse return null];
    }
    fn canonicalIndex(self: *const Store, base: u32) ?usize {
        return self.map_desc.indexOf(self.map_desc.targetOf(base) orelse base);
    }
    fn sdramIndex(self: *const Store) ?usize {
        return self.map_desc.indexOf((self.map_desc.regionByRole(.sdram) orelse return null).base);
    }
    pub fn sdramBase(self: *const Store) u32 {
        return self.map_desc.sdramBase();
    }
    inline fn hookBytes(
        self: *Store,
        initiator: Initiator,
        base: u32,
        offset: usize,
        pre: []const u8,
        new: []const u8,
    ) void {
        if (base == self.sdramBase()) self.noteSdramResident(offset, new.len);
        self.touchesMut().note(base, offset, new.len);
        if (self.trail()) |o| {
            o.bytes(.{ .base = base, .offset = offset, .initiator = initiator, .pre = pre, .new = new });
        }
    }
};
fn allocate(size: u32) Error![]u8 {
    if (builtin.os.tag == .freestanding) {
        const bytes = std.heap.page_allocator.alloc(u8, size) catch return Error.OutOfMemory;
        @memset(bytes, 0);
        return bytes;
    }
    const ptr = std.heap.PageAllocator.map(size, .fromByteUnits(std.heap.page_size_min)) orelse
        return Error.OutOfMemory;
    return ptr[0..size];
}
fn unmapPage(bytes: []u8) void {
    if (builtin.os.tag == .freestanding) return std.heap.page_allocator.free(bytes);
    std.heap.PageAllocator.unmap(@alignCast(bytes));
}
fn sliceOf(comptime T: type, bytes: T, offset: usize, len: usize) ?T {
    if (offset > bytes.len or len > bytes.len - offset) return null;
    return bytes[offset..][0..len];
}
test "written page accounting includes zero bytes, boundaries and aliases but ignores reads" {
    var store = try Store.init(null);
    defer store.deinit();
    const zero = [_]u8{ 0, 0 };
    try store.write(.cpu0, memmap.sram_base + 4095, &zero);
    try std.testing.expectEqual(@as(usize, 2), store.touches().sram.count());
    try store.write(.cpu1, memmap.ns_sram_base + 4095, &zero);
    try std.testing.expectEqual(@as(usize, 2), store.touches().sram.count());
    var bytes: [2]u8 = undefined;
    try store.read(.none, memmap.sram_base + 8192, &bytes);
    try std.testing.expectEqual(@as(usize, 2), store.touches().sram.count());
    store.wipe();
    try std.testing.expectEqual(@as(usize, 0), store.touches().sram.count());
}

test "snapshot and undo restoration mark page provenance unavailable until wipe" {
    var store = try Store.init(null);
    defer store.deinit();
    try store.write(.cpu0, memmap.sram_base, &.{0});
    try std.testing.expect(store.touches().valid);
    store.barrier(.snapshot_load);
    try std.testing.expect(!store.touches().valid);
    store.wipe();
    try std.testing.expect(store.touches().valid);
    try store.rawWrite(memmap.sram_base, &.{0});
    try std.testing.expect(!store.touches().valid);
}

test "CPU1 borrowed store effectiveTlbEpoch changes when lender store bumps tlb_epoch" {
    var cpu0 = try Store.init(null);
    defer cpu0.deinit();
    var cpu1 = try Store.init(&cpu0);
    defer cpu1.deinit();

    const before = cpu1.effectiveTlbEpoch();
    cpu0.barrier(.snapshot_load);
    const after_barrier = cpu1.effectiveTlbEpoch();
    try std.testing.expect(after_barrier != before);

    try cpu0.rawWrite(memmap.sram_base, &.{0x5A});
    const after_raw = cpu1.effectiveTlbEpoch();
    try std.testing.expect(after_raw != after_barrier);

    cpu0.wipe();
    try std.testing.expect(cpu1.effectiveTlbEpoch() != after_raw);
}
