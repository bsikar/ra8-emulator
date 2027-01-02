//! The Zig core's bus over its store, retaining the Guest initiator identity,
//! caching direct flash/SRAM bindings, and accelerating DTCM/SRAM/MRAM via a
//! per-bus fast-path TLB (RA8EMU-1343, RA8EMU-1418).
const std = @import("std");

const bus = @import("../bus.zig");
const Initiator = @import("initiator.zig").Initiator;
const memory_map = @import("../../machine/memory.zig");
const Store = @import("store.zig").Store;
const tlb_mod = @import("tlb.zig");

const chip_root = @import("../../../root.zig");

const Bound = struct {
    bytes: ?[]u8 = null,
    base: u32 = 0,
    size: u32 = 0,
    alias_base: ?u32 = null,
    writable: bool = false,
};

pub const MemoryBus = struct {
    store: *Store,
    initiator: Initiator = .none,
    fast_enabled: bool = false,
    direct: bus.DirectMemory = .{},
    tlb: tlb_mod.FastTlb = .{},
    bound_epoch: u64 = 0,
    flash_bound: Bound = .{},
    sram_bound: Bound = .{},
    dtcm_bound: Bound = .{},

    pub fn view(self: *MemoryBus) bus.Bus {
        const epoch = self.store.effectiveTlbEpoch();
        if (self.bound_epoch != epoch) {
            self.flash_bound = bindRole(self.store, .flash);
            self.sram_bound = bindRole(self.store, .sram);
            self.dtcm_bound = bindDtcm(self.store);
            self.bound_epoch = epoch;
        }
        const flash = self.flash_bound;
        const sram = self.sram_bound;
        const dtcm = self.dtcm_bound;
        self.direct = .{
            .touched = self.store.touchesMut(),
            .flash = flash.bytes,
            .flash_base = flash.base,
            .flash_size = flash.size,
            .ns_flash_base = flash.alias_base,
            .flash_writable = flash.writable and self.store.codeMram() == null,
            .sram = sram.bytes,
            .sram_base = sram.base,
            .sram_size = sram.size,
            .ns_sram_base = sram.alias_base,
            .sram_writable = sram.writable,
            .dtcm = dtcm.bytes,
            .dtcm_base = dtcm.base,
            .dtcm_size = dtcm.size,
            .ns_dtcm_base = dtcm.alias_base,
            .dtcm_writable = dtcm.writable,
            .enabled = self.fast_enabled,
            .checking = self.direct.checking,
            .sram_ecc_active = if (self.store.sramEcc()) |hook| hook.active else null,
            .observer = self.store.trail(),
            .initiator = self.initiator,
            .lines = self.store.fan(),
        };
        return .{
            .ctx = self,
            .vtable = &.{ .read = read, .write = write, .allowsExec = allowsExec },
            .direct = &self.direct,
            .lines = self.store.fanMut(),
        };
    }

    pub inline fn readDirect(self: *MemoryBus, address: u32, into: []u8) bus.Error!void {
        const ecc = if (self.store.sramEcc()) |hook| hook.active else null;
        if (self.tlb.tryRead(self.store, ecc, address, into)) return;
        self.store.read(self.initiator, address, into) catch return bus.Error.Unmapped;
    }

    pub inline fn writeDirect(self: *MemoryBus, address: u32, bytes: []const u8) bus.Error!void {
        const ecc = if (self.store.sramEcc()) |hook| hook.active else null;
        if (self.tlb.tryWrite(self.store, self.initiator, ecc, false, address, bytes)) return;
        self.store.write(self.initiator, address, bytes) catch return bus.Error.Unmapped;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *MemoryBus = @ptrCast(@alignCast(ctx));
        return self.readDirect(address, into);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *MemoryBus = @ptrCast(@alignCast(ctx));
        return self.writeDirect(address, bytes);
    }

    fn allowsExec(ctx: *anyopaque, address: u32, len: usize) bool {
        const self: *MemoryBus = @ptrCast(@alignCast(ctx));
        return self.store.allowsExec(address, len);
    }
};

/// Allowlisted backing-slice lookup for `tlb.zig` (RA8EMU-1234, RA8EMU-1418).
pub fn fastBacking(store: *Store, base: u32) ?[]u8 {
    return store.mutRegion(base);
}

/// Allowlisted touched-page hook for `tlb.zig` (RA8EMU-1234, RA8EMU-1418).
pub inline fn noteTouched(store: *Store, base: u32, offset: usize, len: usize) void {
    store.touchesMut().note(base, offset, len);
}

fn bindDtcm(store: *Store) Bound {
    const desc = store.map_desc;
    for (desc.regions) |region| {
        if (region.role != .other or !region.track_code or !region.perms.read) continue;
        if (!std.mem.eql(u8, region.name, "DTCM")) continue;
        return .{
            .bytes = store.mutRegion(region.base),
            .base = region.base,
            .size = region.size,
            .alias_base = fastAliasBase(desc, region),
            .writable = region.perms.write,
        };
    }
    return .{};
}

fn bindRole(store: *Store, role: memory_map.Role) Bound {
    const desc = store.map_desc;
    const region = desc.regionByRole(role) orelse return .{};
    if (!region.perms.read) return .{};
    return .{
        .bytes = store.mutRegion(region.base),
        .base = region.base,
        .size = region.size,
        .alias_base = fastAliasBase(desc, region),
        .writable = region.perms.write,
    };
}

fn fastAliasBase(desc: *const memory_map.MemoryMap, target: memory_map.Region) ?u32 {
    for (desc.aliases) |alias| {
        if (alias.of != target.base) continue;
        if (alias.size == target.size and alias.perms.read and alias.perms.write == target.perms.write) {
            return alias.view;
        }
    }
    return null;
}

test "the Zig core reads and writes its own memory with no engine open" {
    var store = try test_Store.init(null);
    defer store.deinit();
    var memory: MemoryBus = .{ .store = &store };
    const view = memory.view();
    try view.write(memmap.sram_base + 8, &.{ 0x0D, 0xF0, 0xAD, 0x0B });
    try std.testing.expectEqual(@as(u32, 0x0BAD_F00D), try view.readWord(memmap.sram_base + 8));
    try std.testing.expectEqual(@as(u32, 0x0BAD_F00D), try view.readWord(memmap.ns_sram_base + 8));
    try std.testing.expect(!view.direct.?.enabled);
}

test "the direct path, when on, is the store's own MRAM and SRAM pages" {
    var store = try test_Store.init(null);
    defer store.deinit();
    var memory: MemoryBus = .{ .store = &store, .fast_enabled = true };
    const view = memory.view();
    try std.testing.expect(view.direct.?.enabled);
    try view.write(memmap.mram_base + 0x20, &.{ 0x12, 0x34, 0x56, 0x78 });
    try std.testing.expectEqual(@as(u8, 0x12), store.span(memmap.mram_base + 0x20, 1).?[0]);
    try view.write(memmap.ns_sram_base, &.{0x99});
    try std.testing.expectEqual(@as(u8, 0x99), store.span(memmap.sram_base, 1).?[0]);
    try std.testing.expect(view.direct.?.dtcm != null);
    try view.write(memmap.dtcm_base + 0x40, &.{ 0xDE, 0xAD, 0xBE, 0xEF });
    try std.testing.expectEqual(@as(u8, 0xDE), store.span(memmap.dtcm_base + 0x40, 1).?[0]);
}

test "an access off the memory map, or across a region's end, is unmapped" {
    var store = try test_Store.init(null);
    defer store.deinit();
    var memory: MemoryBus = .{ .store = &store };
    const view = memory.view();
    try std.testing.expectError(test_bus.Error.Unmapped, view.readWord(0x4000_0000));
    try std.testing.expectError(test_bus.Error.Unmapped, view.readWord(memmap.dtcm_end - 2));
    try std.testing.expectError(test_bus.Error.Unmapped, view.write(0x4000_0000, &.{0}));
}

const memmap = chip_root.core.memmap;

const test_bus = chip_root.core.cpu.bus;

const test_Store = chip_root.core.cpu.memory.store.Store;
