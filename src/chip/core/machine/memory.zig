//! Memory, alias, MMIO, and security attribution map of a machine (RA8EMU-1343).
//!
//! Replaces hardcoded RA8D2/RA8P1 region, alias, and peripheral-window tables
//! across the store, direct fast path, block-cache line tracker, peripheral
//! bus, and ELF loader so each machine carries only the regions it actually
//! maps and faults at the first unmapped or disallowed byte.
const std = @import("std");

const idau = @import("../../periph/idau.zig");
const memmap = @import("../memmap.zig");
const registry = @import("../../periph/registry.zig");

const Perms = memmap.Region.Perms;

pub const Role = enum {
    other,
    flash,
    sram,
    sdram,
    ppb,
};

/// Canonical backing region owned (or borrowed across cores when `shared`) by
/// a core's `Store`.
pub const Region = struct {
    name: []const u8,
    base: u32,
    size: u32,
    perms: Perms = .{},
    shared: bool = false,
    track_code: bool = false,
    role: Role = .other,

    pub fn end(self: Region) u64 {
        return @as(u64, self.base) + self.size;
    }

    pub fn covers(self: Region, address: u32, len: usize) bool {
        if (address < self.base) return false;
        const offset = address - self.base;
        return offset <= self.size and len <= self.size - offset;
    }
};

/// Alternate address view sharing the backing bytes of the canonical region at
/// `of` (for example a Secure/Non-secure alias).
pub const Alias = struct {
    name: []const u8,
    view: u32,
    of: u32,
    size: u32,
    perms: Perms = .{},

    pub fn end(self: Alias) u64 {
        return @as(u64, self.view) + self.size;
    }

    pub fn covers(self: Alias, address: u32, len: usize) bool {
        if (address < self.view) return false;
        const offset = address - self.view;
        return offset <= self.size and len <= self.size - offset;
    }
};

const ResolvedMmio = registry.ResolvedMmio;
pub const MmioWindow = registry.MmioWindow;
pub const UnknownMmio = registry.UnknownPolicy;
pub const PeripheralSet = enum { none, ra8_dual, ra8e1, ra4t1, hx6538 };

/// Pluggable vendor IDAU attribution callback.
const IdauCallback = idau.Callback;

/// Maximum canonical regions and aliases one `Store` allocates.
pub const max_regions: usize = 16;
pub const max_aliases: usize = 16;

pub const MemoryMap = struct {
    regions: []const Region,
    aliases: []const Alias = &.{},
    mmio: []const MmioWindow = &.{},
    unknown_mmio: UnknownMmio = .fault,
    attach_ra8_blocks: bool = false,
    peripheral_set: ?PeripheralSet = null,
    has_external: bool = false,
    allow_extra_pages: bool = false,
    enforce_extra_mram_holes: bool = false,
    idau: ?IdauCallback = null,

    pub fn resolvedPeripherals(self: *const MemoryMap) PeripheralSet {
        return self.peripheral_set orelse if (self.attach_ra8_blocks) .ra8_dual else .none;
    }

    pub fn indexOf(self: *const MemoryMap, base: u32) ?usize {
        for (self.regions, 0..) |entry, index| {
            if (entry.base == base) return index;
        }
        return null;
    }

    pub fn aliasIndexOf(self: *const MemoryMap, view_base: u32) ?usize {
        for (self.aliases, 0..) |entry, index| {
            if (entry.view == view_base) return index;
        }
        return null;
    }

    pub fn targetOf(self: *const MemoryMap, view_base: u32) ?u32 {
        for (self.aliases) |entry| {
            if (entry.view == view_base) return entry.of;
        }
        return null;
    }

    pub fn regionByRole(self: *const MemoryMap, role: Role) ?Region {
        for (self.regions) |entry| {
            if (entry.role == role) return entry;
        }
        return null;
    }

    pub fn aliasForTarget(self: *const MemoryMap, target_base: u32) ?Alias {
        for (self.aliases) |entry| {
            if (entry.of == target_base) return entry;
        }
        return null;
    }

    pub fn inMmio(self: *const MemoryMap, address: u32, len: usize) bool {
        for (self.mmio) |window| {
            if (window.covers(address, len)) return true;
        }
        return false;
    }

    fn touchesMmio(self: *const MemoryMap, address: u32, len: usize) bool {
        for (self.mmio) |window| {
            if (window.touches(address, len)) return true;
        }
        return false;
    }

    pub fn resolveMmio(self: *const MemoryMap, address: u32) ?ResolvedMmio {
        for (self.mmio) |window| {
            if (window.resolve(address)) |hit| return hit;
        }
        return null;
    }

    pub fn validStack(self: *const MemoryMap, sp: u32) bool {
        if (sp & 7 != 0) return false;
        for (self.regions) |entry| {
            if (entry.role == .ppb or !entry.perms.write) continue;
            if (sp > entry.base and @as(u64, sp) <= entry.end()) return true;
        }
        for (self.aliases) |entry| {
            if (!entry.perms.write) continue;
            if (sp > entry.view and @as(u64, sp) <= entry.end()) return true;
        }
        return false;
    }

    pub fn allowsExec(self: *const MemoryMap, address: u32, len: usize) ?bool {
        if (self.touchesMmio(address, len)) return false;
        for (self.regions) |entry| {
            if (entry.covers(address, len)) return entry.perms.exec;
        }
        for (self.aliases) |entry| {
            if (entry.covers(address, len)) return entry.perms.exec;
        }
        return null;
    }

    pub fn sdramBase(self: *const MemoryMap) u32 {
        return if (self.regionByRole(.sdram)) |entry| entry.base else memmap.sdram_base;
    }

    pub fn flashBase(self: *const MemoryMap) u32 {
        return if (self.regionByRole(.flash)) |entry| entry.base else memmap.mram_base;
    }

    pub fn sramBase(self: *const MemoryMap) u32 {
        return if (self.regionByRole(.sram)) |entry| entry.base else memmap.sram_base;
    }

    pub fn overlapsFixed(self: *const MemoryMap, base: u32, size: u32) bool {
        if (size == 0) return false;
        const stop = @as(u64, base) + size;
        for (self.regions) |entry| {
            if (entry.size != 0 and base < entry.end() and entry.base < stop) return true;
        }
        for (self.aliases) |alias| {
            if (alias.size != 0 and base < alias.end() and alias.view < stop) return true;
        }
        return false;
    }
};

const ra8_regions = [_]Region{
    .{
        .name = "MRAM",
        .base = memmap.mram_base,
        .size = memmap.mram_end - memmap.mram_base,
        .track_code = true,
        .role = .flash,
    },
    .{
        .name = "DTCM",
        .base = memmap.dtcm_base,
        .size = memmap.dtcm_end - memmap.dtcm_base,
        .track_code = true,
    },
    .{
        .name = "SRAM",
        .base = memmap.sram_base,
        .size = memmap.sram_end - memmap.sram_base,
        .shared = true,
        .track_code = true,
        .role = .sram,
    },
    .{
        .name = "SDRAM",
        .base = memmap.sdram_base,
        .size = memmap.sdram_end - memmap.sdram_base,
        .shared = true,
        .role = .sdram,
    },
    .{
        .name = "PPB",
        .base = memmap.ppb_base,
        .size = memmap.ppb_size,
        .perms = .{ .exec = false },
        .role = .ppb,
    },
};

const ra8_aliases = [_]Alias{
    .{
        .name = "NS MRAM",
        .view = memmap.ns_mram_base,
        .of = memmap.mram_base,
        .size = memmap.ns_mram_end - memmap.ns_mram_base,
    },
    .{
        .name = "NS SRAM",
        .view = memmap.ns_sram_base,
        .of = memmap.sram_base,
        .size = memmap.ns_sram_end - memmap.ns_sram_base,
    },
    .{
        .name = "NS SDRAM",
        .view = memmap.ns_sdram_base,
        .of = memmap.sdram_base,
        .size = memmap.ns_sdram_end - memmap.ns_sdram_base,
    },
    .{
        .name = "NS PBPS",
        .view = 0x12E1_7780,
        .of = 0x02E1_7780,
        .size = 0x80,
        .perms = .{ .read = true, .write = false, .exec = false },
    },
};

const ra8_mmio = [_]MmioWindow{
    .{ .base = registry.base, .size = registry.size, .ns_alias = registry.ns_base },
};

/// The default RA8D2/RA8P1 address map.
pub const ra8: MemoryMap = .{
    .regions = &ra8_regions,
    .aliases = &ra8_aliases,
    .mmio = &ra8_mmio,
    .unknown_mmio = .shadow_alternating,
    .attach_ra8_blocks = true,
    .has_external = true,
    .allow_extra_pages = true,
    .enforce_extra_mram_holes = true,
};

test "MemoryMap covers handles overflowing len and overlapsFixed ignores zero-size spans" {
    const sram = ra8.regionByRole(.sram) orelse return error.MissingRegion;
    try std.testing.expect(sram.covers(sram.base, 4));
    try std.testing.expect(!sram.covers(sram.base + 4, std.math.maxInt(usize)));
    const ns_sram = ra8.aliasForTarget(sram.base) orelse return error.MissingAlias;
    try std.testing.expect(!ns_sram.covers(ns_sram.view + 4, std.math.maxInt(usize)));
    try std.testing.expect(!ra8.overlapsFixed(sram.base + 16, 0));
    try std.testing.expect(ra8.overlapsFixed(sram.base + 16, 4));

    const empty_reg = [_]Region{.{ .name = "empty", .base = 0x2000_0000, .size = 0 }};
    const empty_alias = [_]Alias{.{ .name = "empty_a", .view = 0x3000_0000, .of = 0x2000_0000, .size = 0 }};
    const tiny_map: MemoryMap = .{ .regions = &empty_reg, .aliases = &empty_alias };
    try std.testing.expect(!tiny_map.overlapsFixed(0x1FFF_F000, 0x2000));
    try std.testing.expect(!tiny_map.overlapsFixed(0x2FFF_F000, 0x2000));
}

test "MemoryMap validStack, allowsExec, lookup helpers, and resolvedPeripherals" {
    const sram = ra8.regionByRole(.sram) orelse return error.MissingRegion;
    const ns_sram = ra8.aliasForTarget(sram.base) orelse return error.MissingAlias;
    try std.testing.expectEqual(PeripheralSet.ra8_dual, ra8.resolvedPeripherals());
    try std.testing.expect(ra8.indexOf(sram.base) != null);
    try std.testing.expectEqual(@as(?usize, null), ra8.indexOf(0xDEAD_0000));
    try std.testing.expect(ra8.aliasIndexOf(ns_sram.view) != null);
    try std.testing.expectEqual(@as(?u32, sram.base), ra8.targetOf(ns_sram.view));
    try std.testing.expectEqual(@as(?u32, null), ra8.targetOf(0xDEAD_0000));
    try std.testing.expect(!ra8.validStack(sram.base));
    try std.testing.expect(!ra8.validStack(sram.base + 4));
    try std.testing.expect(ra8.validStack(sram.base + 8));
    try std.testing.expect(ra8.validStack(sram.base + sram.size));
    try std.testing.expect(ra8.validStack(ns_sram.view + 16));
    try std.testing.expect(!ra8.validStack(memmap.ppb_base + 16));
    try std.testing.expectEqual(@as(?bool, false), ra8.allowsExec(registry.base, 4));
    try std.testing.expectEqual(@as(?bool, false), ra8.allowsExec(memmap.ppb_base, 4));
    try std.testing.expectEqual(@as(?bool, true), ra8.allowsExec(sram.base, 4));
    try std.testing.expectEqual(@as(?bool, null), ra8.allowsExec(0xF000_0000, 4));
    try std.testing.expect(ra8.inMmio(registry.base, 4));
    try std.testing.expect(ra8.resolveMmio(registry.ns_base) != null);
}
