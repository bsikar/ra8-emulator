//! Per-space page bitmaps tracking 4 KiB dirty pages for content-addressed checkpoints.
//!
//! Subscribes to the H1-H6 write observer contract (Store.write, DirectMemory.write,
//! NOR flash program/erase, mapped windows, and barriers). Bitmaps are tested and
//! cleared per checkpoint so clean pages can reuse their previous manifest identity
//! without rehashing.
const std = @import("std");

const Initiator = @import("ra8_chip").core.cpu.memory.initiator.Initiator;
const memmap = @import("ra8_chip").core.memmap;
const observer_mod = @import("ra8_chip").core.cpu.memory.observer;
const SpaceId = @import("manifest.zig").SpaceId;
const test_ra8_chip = @import("ra8_chip");

pub const page_size: usize = 0x1000; // 4096 bytes
pub const space_count: usize = 12;

pub const SpaceMap = struct {
    pub const tracked = [_]SpaceId{
        .cpu0_mram,
        .cpu0_dtcm,
        .cpu0_sram,
        .cpu0_sdram,
        .cpu0_ppb,
        .cpu1_mram,
        .cpu1_dtcm,
        .cpu1_ppb,
        .store_extra,
        .nor_flash,
        .sd_card,
        .eink_buffer,
    };

    pub inline fn indexOf(space: SpaceId) ?usize {
        comptime {
            for (tracked, 0..) |s, i| {
                if (@backingInt(s) != i) @compileError("SpaceMap.tracked order mismatch");
            }
        }
        const idx = @backingInt(space);
        return if (idx < space_count) idx else null;
    }
};

pub const DirtyPages = struct {
    allocator: std.mem.Allocator,
    masks: [space_count][]u64,
    prev_observer: ?*const observer_mod.Observer = null,
    overflowed: bool = false,

    pub fn init(allocator: std.mem.Allocator) !DirtyPages {
        var self: DirtyPages = .{
            .allocator = allocator,
            .masks = undefined,
        };
        var allocated: usize = 0;
        errdefer for (self.masks[0..allocated]) |m| {
            allocator.free(m);
        };
        for (0..space_count) |i| {
            const pages: usize = switch (SpaceMap.tracked[i]) {
                .cpu0_mram, .cpu1_mram => 512,
                .cpu0_dtcm, .cpu1_dtcm => 32,
                .cpu0_sram => 512,
                .cpu0_sdram, .sd_card => 32768,
                .cpu0_ppb, .cpu1_ppb => 256,
                .store_extra, .nor_flash => 16384,
                .eink_buffer => 1024,
                else => 512,
            };
            const words = (pages + 63) / 64;
            self.masks[i] = try allocator.alloc(u64, words);
            allocated += 1;
            @memset(self.masks[i], 0);
        }
        return self;
    }

    pub fn deinit(self: *DirtyPages) void {
        for (0..space_count) |i| {
            self.allocator.free(self.masks[i]);
        }
        self.* = undefined;
    }

    fn ensureCapacity(self: *DirtyPages, s_idx: usize, needed_words: usize) !void {
        if (needed_words <= self.masks[s_idx].len) return;
        const new_len = @max(needed_words, self.masks[s_idx].len * 2);
        const new_slice = try self.allocator.realloc(self.masks[s_idx], new_len);
        @memset(new_slice[self.masks[s_idx].len..], 0);
        self.masks[s_idx] = new_slice;
    }

    pub fn markDirty(self: *DirtyPages, space: SpaceId, page_index: u32) void {
        const s_idx = SpaceMap.indexOf(space) orelse return;
        const word_idx = page_index / 64;
        self.ensureCapacity(s_idx, word_idx + 1) catch {
            self.overflowed = true;
            return;
        };
        self.masks[s_idx][word_idx] |= @as(u64, 1) << @intCast(page_index % 64);
    }

    pub fn markRangeDirty(self: *DirtyPages, space: SpaceId, offset: u64, size: u64) void {
        if (size == 0) return;
        const end = std.math.add(u64, offset, size - 1) catch {
            self.overflowed = true;
            return;
        };
        const start = std.math.cast(u32, offset >> 12) orelse {
            self.overflowed = true;
            return;
        };
        const last = std.math.cast(u32, end >> 12) orelse {
            self.overflowed = true;
            return;
        };
        if (start == last) {
            const s_idx = SpaceMap.indexOf(space) orelse return;
            const word_idx = start >> 6;
            if (word_idx < self.masks[s_idx].len) {
                self.masks[s_idx][word_idx] |= @as(u64, 1) << @intCast(start & 63);
                return;
            }
        }
        var p = start;
        while (true) {
            self.markDirty(space, p);
            if (p == last) break;
            p += 1;
        }
    }

    pub fn markAllDirty(self: *DirtyPages, space: SpaceId) void {
        const s_idx = SpaceMap.indexOf(space) orelse return;
        for (self.masks[s_idx]) |*w| {
            w.* = ~@as(u64, 0);
        }
    }

    pub fn markAllSpacesDirty(self: *DirtyPages) void {
        for (0..space_count) |i| {
            for (self.masks[i]) |*w| {
                w.* = ~@as(u64, 0);
            }
        }
    }

    pub fn isDirty(self: *const DirtyPages, space: SpaceId, page_index: u32) bool {
        const s_idx = SpaceMap.indexOf(space) orelse return false;
        const word_idx = page_index / 64;
        if (word_idx >= self.masks[s_idx].len) return false;
        return (self.masks[s_idx][word_idx] & (@as(u64, 1) << @intCast(page_index % 64))) != 0;
    }

    pub fn clearDirty(self: *DirtyPages, space: SpaceId, page_index: u32) void {
        const s_idx = SpaceMap.indexOf(space) orelse return;
        const word_idx = page_index / 64;
        if (word_idx >= self.masks[s_idx].len) return;
        self.masks[s_idx][word_idx] &= ~(@as(u64, 1) << @intCast(page_index % 64));
    }

    pub fn testAndClear(self: *DirtyPages, space: SpaceId, page_index: u32) bool {
        const s_idx = SpaceMap.indexOf(space) orelse return false;
        const word_idx = page_index / 64;
        if (word_idx >= self.masks[s_idx].len) return false;
        const bit = @as(u64, 1) << @intCast(page_index % 64);
        const was_set = (self.masks[s_idx][word_idx] & bit) != 0;
        self.masks[s_idx][word_idx] &= ~bit;
        return was_set;
    }

    pub fn clearAll(self: *DirtyPages) void {
        for (0..space_count) |i| {
            @memset(self.masks[i], 0);
        }
    }

    pub fn dirtyCount(self: *const DirtyPages, space: SpaceId) usize {
        const s_idx = SpaceMap.indexOf(space) orelse return 0;
        var count: usize = 0;
        for (self.masks[s_idx]) |w| {
            count += @popCount(w);
        }
        return count;
    }

    pub fn storeObserver(self: *DirtyPages) observer_mod.Observer {
        return .{ .ctx = self, .vtable = &store_vtable };
    }

    pub fn componentObserver(self: *DirtyPages, node: *ComponentNode) observer_mod.Observer {
        node.* = .{ .dirty = self, .space = node.space };
        return .{ .ctx = node, .vtable = &ComponentNode.vtable };
    }
};

fn spaceOfBase(base: u32, initiator: Initiator) SpaceId {
    const is_cpu1 = initiator == .cpu1;
    if (base == memmap.mram_base or base == memmap.ns_mram_base) {
        return if (is_cpu1) .cpu1_mram else .cpu0_mram;
    }
    if (base == memmap.dtcm_base) {
        return if (is_cpu1) .cpu1_dtcm else .cpu0_dtcm;
    }
    if (base == memmap.sram_base or base == memmap.ns_sram_base) {
        return .cpu0_sram;
    }
    if (base == memmap.sdram_base or base == memmap.ns_sdram_base) {
        return .cpu0_sdram;
    }
    if (base == memmap.ppb_base) {
        return if (is_cpu1) .cpu1_ppb else .cpu0_ppb;
    }
    return .store_extra;
}

const store_vtable: observer_mod.Observer.VTable = .{
    .bytes = &storeBytes,
    .barrier = &storeBarrier,
};

fn storeBytes(ctx: *anyopaque, write: observer_mod.Write) void {
    const self: *DirtyPages = @ptrCast(@alignCast(ctx));
    const space = spaceOfBase(write.base, write.initiator);
    self.markRangeDirty(space, write.offset, write.pre.len);
    if (self.prev_observer) |prev| prev.bytes(write);
}

fn storeBarrier(ctx: *anyopaque, event: observer_mod.Barrier) void {
    const self: *DirtyPages = @ptrCast(@alignCast(ctx));
    switch (event) {
        .wipe, .snapshot_load => self.markAllSpacesDirty(),
        .attach_external => self.markAllDirty(.cpu0_sdram),
        .mapped => |m| self.markRangeDirty(.store_extra, 0, m.size),
        .component => self.markAllSpacesDirty(),
    }
    if (self.prev_observer) |prev| prev.barrier(event);
}

const ComponentNode = struct {
    dirty: *DirtyPages,
    space: SpaceId,

    pub const vtable: observer_mod.Observer.VTable = .{
        .bytes = &componentBytes,
        .barrier = &componentBarrier,
    };

    fn componentBytes(ctx: *anyopaque, write: observer_mod.Write) void {
        const self: *ComponentNode = @ptrCast(@alignCast(ctx));
        self.dirty.markRangeDirty(self.space, write.offset, write.pre.len);
    }

    fn componentBarrier(ctx: *anyopaque, event: observer_mod.Barrier) void {
        const self: *ComponentNode = @ptrCast(@alignCast(ctx));
        _ = event;
        self.dirty.markAllDirty(self.space);
    }
};

const test_self = @This();

const test_DirtyPages = test_self.DirtyPages;
const test_ComponentNode = test_self.ComponentNode;
const test_memmap = test_ra8_chip.core.memmap;

test "DirtyPages init, mark, isDirty, clear, and testAndClear" {
    var dirty = try test_DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();

    try std.testing.expect(!dirty.isDirty(.cpu0_mram, 0));
    try std.testing.expect(!dirty.isDirty(.cpu0_mram, 5));

    dirty.markDirty(.cpu0_mram, 5);
    try std.testing.expect(dirty.isDirty(.cpu0_mram, 5));
    try std.testing.expect(!dirty.isDirty(.cpu0_mram, 4));
    try std.testing.expect(!dirty.isDirty(.cpu0_mram, 6));

    try std.testing.expect(dirty.testAndClear(.cpu0_mram, 5));
    try std.testing.expect(!dirty.isDirty(.cpu0_mram, 5));
    try std.testing.expect(!dirty.testAndClear(.cpu0_mram, 5));
}

test "DirtyPages markRangeDirty spans across page boundaries" {
    var dirty = try test_DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();

    // Mark 4000 to 8200: covers page 0, page 1, and page 2.
    dirty.markRangeDirty(.cpu0_sram, 4000, 4200);
    try std.testing.expect(dirty.isDirty(.cpu0_sram, 0));
    try std.testing.expect(dirty.isDirty(.cpu0_sram, 1));
    try std.testing.expect(dirty.isDirty(.cpu0_sram, 2));
    try std.testing.expect(!dirty.isDirty(.cpu0_sram, 3));
    try std.testing.expectEqual(@as(usize, 3), dirty.dirtyCount(.cpu0_sram));
}

test "DirtyPages ensureCapacity expands for large page index" {
    var dirty = try test_DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();

    // Page 20000 requires 313 u64 words
    dirty.markDirty(.sd_card, 20000);
    try std.testing.expect(dirty.isDirty(.sd_card, 20000));
    try std.testing.expect(!dirty.isDirty(.sd_card, 19999));
    try std.testing.expect(dirty.testAndClear(.sd_card, 20000));
    try std.testing.expect(!dirty.isDirty(.sd_card, 20000));
}

test "DirtyPages storeObserver routes memory regions and initiators" {
    var dirty = try test_DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();

    const obs = dirty.storeObserver();
    var pre: [4]u8 = @splat(0);

    // CPU0 MRAM write
    obs.bytes(.{ .base = test_memmap.mram_base, .offset = 0x2000, .initiator = .cpu0, .pre = &pre });
    try std.testing.expect(dirty.isDirty(.cpu0_mram, 2));
    try std.testing.expect(!dirty.isDirty(.cpu1_mram, 2));

    // CPU1 MRAM write
    obs.bytes(.{ .base = test_memmap.mram_base, .offset = 0x3000, .initiator = .cpu1, .pre = &pre });
    try std.testing.expect(dirty.isDirty(.cpu1_mram, 3));

    // CPU0 DTCM vs CPU1 DTCM
    obs.bytes(.{ .base = test_memmap.dtcm_base, .offset = 0x1000, .initiator = .cpu0, .pre = &pre });
    obs.bytes(.{ .base = test_memmap.dtcm_base, .offset = 0x4000, .initiator = .cpu1, .pre = &pre });
    try std.testing.expect(dirty.isDirty(.cpu0_dtcm, 1));
    try std.testing.expect(dirty.isDirty(.cpu1_dtcm, 4));

    // Non-secure alias for SRAM
    obs.bytes(.{ .base = test_memmap.ns_sram_base, .offset = 0x5000, .initiator = .cpu0, .pre = &pre });
    try std.testing.expect(dirty.isDirty(.cpu0_sram, 5));
}

test "DirtyPages barrier handling marks expected spaces" {
    var dirty = try test_DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();

    const obs = dirty.storeObserver();

    // Attach external marks SDRAM dirty
    obs.barrier(.attach_external);
    try std.testing.expect(dirty.isDirty(.cpu0_sdram, 0));
    try std.testing.expect(!dirty.isDirty(.cpu0_sram, 0));

    dirty.clearAll();
    try std.testing.expect(!dirty.isDirty(.cpu0_sdram, 0));

    // Wipe marks all spaces dirty
    obs.barrier(.wipe);
    try std.testing.expect(dirty.isDirty(.cpu0_mram, 0));
    try std.testing.expect(dirty.isDirty(.cpu0_sram, 0));
    try std.testing.expect(dirty.isDirty(.cpu1_dtcm, 0));
    try std.testing.expect(dirty.isDirty(.sd_card, 0));
}

test "DirtyPages componentObserver marks component spaces" {
    var dirty = try test_DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();

    var nor_node: test_ComponentNode = .{ .dirty = &dirty, .space = .nor_flash };
    const nor_obs = dirty.componentObserver(&nor_node);
    var pre: [16]u8 = @splat(0xFF);

    nor_obs.bytes(.{ .base = 0, .offset = 0x8000, .initiator = .none, .pre = &pre });
    try std.testing.expect(dirty.isDirty(.nor_flash, 8));
    try std.testing.expect(!dirty.isDirty(.nor_flash, 7));

    var dummy: u8 = 0;
    nor_obs.barrier(.{ .component = .{ .owner = &dummy, .what = .reset } });
    try std.testing.expect(dirty.isDirty(.nor_flash, 0));
    try std.testing.expect(dirty.isDirty(.nor_flash, 100));
}

fn testDirtyPagesInitAllocFailure(allocator: std.mem.Allocator) !void {
    var dp = try test_DirtyPages.init(allocator);
    defer dp.deinit();
}

test "DirtyPages init cleans up allocated masks on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testDirtyPagesInitAllocFailure, .{});
}

test "DirtyPages markRangeDirty latches overflowed on u64 or u32 page overflow" {
    var dp = try DirtyPages.init(std.testing.allocator);
    defer dp.deinit();
    dp.markRangeDirty(.cpu0_sram, std.math.maxInt(u64) - 4, 16);
    try std.testing.expect(dp.overflowed);
    dp.overflowed = false;
    dp.markRangeDirty(.cpu0_sram, @as(u64, std.math.maxInt(u32) + 1) << 12, 4);
    try std.testing.expect(dp.overflowed);
}
