//! FAT32 BPB parser, `SectorStore` abstraction over RAM `Image` or sparse
//! `DiskCard`, and single-sector cached FAT1/FAT2 cluster allocator with FSInfo
//! updates (`ra8.components.sd_card.fat_bpb`, RA8EMU-1607).
const std = @import("std");

const disk_card = @import("disk_card.zig");
const sd_fat = @import("fat.zig");
const sd_image = @import("image.zig");

pub const SectorStore = union(enum) {
    mem_ro: *const sd_image.Image,
    mem_rw: *sd_image.Image,
    disk: *disk_card.DiskCard,

    pub fn capacityBlocks(self: SectorStore) u32 {
        return switch (self) {
            .mem_ro => |img| img.capacity_blocks,
            .mem_rw => |img| img.capacity_blocks,
            .disk => |dc| dc.capacity_blocks,
        };
    }

    pub fn readBlock(self: SectorStore, lba: u32, out: *sd_image.Block) bool {
        return switch (self) {
            .mem_ro => |img| img.read(lba, out),
            .mem_rw => |img| img.read(lba, out),
            .disk => |dc| dc.readBlock(lba, out),
        };
    }

    pub fn writeBlock(self: SectorStore, lba: u32, data: *const sd_image.Block) bool {
        return switch (self) {
            .mem_ro => false,
            .mem_rw => |img| img.write(lba, data),
            .disk => |dc| dc.writeBlock(lba, data),
        };
    }

    pub fn writeSpan(self: SectorStore, start_lba: u32, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if ((bytes.len % 512) != 0) return false;
        return switch (self) {
            .mem_ro => false,
            .disk => |dc| dc.writeSpan(start_lba, bytes),
            .mem_rw => |img| writeMemSpan(img, start_lba, bytes),
        };
    }

    pub fn sync(self: SectorStore) void {
        if (self == .disk) self.disk.sync();
    }
};

fn writeMemSpan(img: *sd_image.Image, start_lba: u32, bytes: []const u8) bool {
    for (0..bytes.len / 512) |i| {
        const blk: *const sd_image.Block = @ptrCast(bytes[i * 512 ..][0..512]);
        if (!img.write(start_lba + @as(u32, @intCast(i)), blk)) return false;
    }
    return true;
}

pub const Fat32Bpb = struct {
    part_lba: u32 = 0,
    spc: u32,
    rsvd: u32,
    num_fats: u32,
    fat_sz: u32,
    root_clus: u32,
    data_start_lba: u32,
    capacity_blocks: u32,
    fsinfo_lba: u32 = 0,
    backup_boot_lba: u32 = 0,
    total_clusters: u32 = 0,
    max_cluster: u32 = 2,

    pub fn parseStore(store: SectorStore) error{InvalidFat32Image}!?Fat32Bpb {
        const cap = store.capacityBlocks();
        var b0: sd_image.Block = undefined;
        if (!store.readBlock(0, &b0) or b0[510] != 0x55 or b0[511] != 0xAA) return null;
        const part_lba = try resolvePartitionBoot(store, cap, &b0);
        return try decodeBpb(&b0, part_lba, cap);
    }

    pub fn nextClusterStore(self: Fat32Bpb, store: SectorStore, clus: u32) ?u32 {
        if (clus < 2 or clus / 128 >= self.fat_sz) return null;
        const fat_off = std.math.add(u32, self.rsvd, clus / 128) catch return null;
        const fat_lba = std.math.add(u32, self.part_lba, fat_off) catch return null;
        if (fat_lba >= self.capacity_blocks) return null;
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(fat_lba, &blk)) return null;
        const raw = std.mem.readInt(u32, blk[@intCast((clus % 128) * 4)..][0..4], .little) & 0x0FFF_FFFF;
        return if (raw >= 2 and raw < 0x0FFF_FFF8) raw else null;
    }

    pub fn clusterLba(self: Fat32Bpb, clus: u32) ?u32 {
        if (clus < 2) return null;
        const rel = std.math.mul(u32, clus - 2, self.spc) catch return null;
        const base = std.math.add(u32, self.data_start_lba, rel) catch return null;
        return if (base < self.capacity_blocks and self.spc <= self.capacity_blocks - base) base else null;
    }
};

fn resolvePartitionBoot(store: SectorStore, cap: u32, b0: *sd_image.Block) error{InvalidFat32Image}!u32 {
    if (std.mem.readInt(u16, b0[11..13], .little) == 512 or b0[0] == 0xEB or b0[0] == 0xE9) return 0;
    const plba = std.mem.readInt(u32, b0[454..458], .little);
    const is_fat32 = b0[450] == 0x0B or b0[450] == 0x0C;
    if (!is_fat32 or plba == 0 or plba >= cap) return 0;
    if (!store.readBlock(plba, b0) or b0[510] != 0x55 or b0[511] != 0xAA) return error.InvalidFat32Image;
    return plba;
}

fn decodeBpb(b0: *const sd_image.Block, part_lba: u32, cap: u32) error{InvalidFat32Image}!Fat32Bpb {
    const spc: u32 = b0[13];
    const rsvd: u32 = std.mem.readInt(u16, b0[14..16], .little);
    const num_fats: u32 = b0[16];
    const fat_sz: u32 = std.mem.readInt(u32, b0[36..40], .little);
    const root_clus: u32 = std.mem.readInt(u32, b0[44..48], .little);
    const bad_geom = std.mem.readInt(u16, b0[11..13], .little) != 512 or spc == 0 or (spc & (spc - 1)) != 0 or
        spc > 128 or rsvd == 0 or num_fats == 0 or fat_sz == 0 or root_clus < 2;
    if (bad_geom) return error.InvalidFat32Image;
    const fat_blocks = std.math.mul(u32, num_fats, fat_sz) catch return error.InvalidFat32Image;
    const rsvd_fat = std.math.add(u32, rsvd, fat_blocks) catch return error.InvalidFat32Image;
    const data_start = std.math.add(u32, part_lba, rsvd_fat) catch return error.InvalidFat32Image;
    if (data_start >= cap) return error.InvalidFat32Image;
    const fsinfo_raw: u32 = std.mem.readInt(u16, b0[48..50], .little);
    const backup_raw: u32 = std.mem.readInt(u16, b0[50..52], .little);
    const cap_clus = @as(u64, cap - data_start) / spc;
    const fat_clus = (@as(u64, fat_sz) * 128) -| 2;
    const usable: u32 = @intCast(@min(cap_clus, @min(fat_clus, 0x0FFF_FFF5)));
    const bpb: Fat32Bpb = .{
        .part_lba = part_lba,
        .spc = spc,
        .rsvd = rsvd,
        .num_fats = num_fats,
        .fat_sz = fat_sz,
        .root_clus = root_clus,
        .data_start_lba = data_start,
        .capacity_blocks = cap,
        .fsinfo_lba = if (fsinfo_raw > 0 and fsinfo_raw < rsvd) fsinfo_raw else 0,
        .backup_boot_lba = if (backup_raw > 0 and backup_raw < rsvd) backup_raw else 0,
        .total_clusters = usable,
        .max_cluster = if (usable > 0) 1 + usable else 2,
    };
    if (bpb.clusterLba(root_clus) == null) return error.InvalidFat32Image;
    return bpb;
}

pub const FatCache = struct {
    store: SectorStore,
    bpb: Fat32Bpb,
    cached_sec: ?u32 = null,
    dirty: bool = false,
    buf: sd_image.Block = @splat(0),
    next_hint: u32 = 3,
    allocated: u32 = 0,
    freed: u32 = 0,

    pub fn invalidate(self: *FatCache) void {
        self.cached_sec = null;
        self.dirty = false;
    }

    pub fn flush(self: *FatCache) !void {
        const sec = self.cached_sec orelse return;
        if (!self.dirty) return;
        for (0..self.bpb.num_fats) |copy| {
            const copy_off = @as(u32, @intCast(copy)) * self.bpb.fat_sz;
            const lba = self.bpb.part_lba + self.bpb.rsvd + copy_off + sec;
            if (!self.store.writeBlock(lba, &self.buf)) return error.SdIoError;
        }
        self.dirty = false;
    }

    fn loadSector(self: *FatCache, sec: u32) !void {
        if (self.cached_sec == sec) return;
        try self.flush();
        if (sec >= self.bpb.fat_sz) return error.InvalidFat32Image;
        if (!self.store.readBlock(self.bpb.part_lba + self.bpb.rsvd + sec, &self.buf)) return error.SdIoError;
        self.cached_sec = sec;
    }

    pub fn readEntry(self: *FatCache, clus: u32) !u32 {
        try self.loadSector(clus / 128);
        return std.mem.readInt(u32, self.buf[@intCast((clus % 128) * 4)..][0..4], .little) & 0x0FFF_FFFF;
    }

    pub fn writeEntry(self: *FatCache, clus: u32, val: u32) !void {
        try self.loadSector(clus / 128);
        const off: usize = @intCast((clus % 128) * 4);
        const prev = std.mem.readInt(u32, self.buf[off..][0..4], .little);
        std.mem.writeInt(u32, self.buf[off..][0..4], (prev & 0xF000_0000) | (val & 0x0FFF_FFFF), .little);
        self.dirty = true;
    }

    pub fn allocCluster(self: *FatCache) !u32 {
        if (self.bpb.max_cluster < 2) return error.NoSpaceLeft;
        const start = if (self.next_hint >= 2 and self.next_hint <= self.bpb.max_cluster) self.next_hint else 2;
        if (try self.allocInRange(start, self.bpb.max_cluster + 1)) |c| return c;
        if (try self.allocInRange(2, start)) |c| return c;
        return error.NoSpaceLeft;
    }

    fn allocInRange(self: *FatCache, start: u32, end: u32) !?u32 {
        var c: u32 = start;
        while (c < end) : (c += 1) {
            if (try self.readEntry(c) != 0) continue;
            try self.writeEntry(c, sd_fat.value.fat32_end_of_chain);
            self.allocated +|= 1;
            self.next_hint = if (c < self.bpb.max_cluster) c + 1 else 2;
            return c;
        }
        return null;
    }

    pub fn freeChain(self: *FatCache, start_clus: u32) !void {
        var cur: u32 = start_clus;
        var guard: u32 = 0;
        while (cur >= 2 and cur <= self.bpb.max_cluster and guard <= self.bpb.total_clusters) : (guard += 1) {
            const next = try self.readEntry(cur);
            try self.writeEntry(cur, 0);
            self.freed +|= 1;
            if (next < 2 or next >= 0x0FFF_FFF8) break;
            cur = next;
        }
    }

    fn fsInfoOk(blk: *const sd_image.Block) bool {
        return std.mem.readInt(u32, blk[0..4], .little) == sd_fat.value.fsinfo_lead and
            std.mem.readInt(u32, blk[484..488], .little) == sd_fat.value.fsinfo_structure and
            std.mem.readInt(u32, blk[508..512], .little) == sd_fat.value.fsinfo_trail;
    }

    pub fn loadFsInfoHint(self: *FatCache) void {
        if (self.bpb.fsinfo_lba == 0) return;
        var blk: sd_image.Block = undefined;
        if (!self.store.readBlock(self.bpb.part_lba + self.bpb.fsinfo_lba, &blk) or !fsInfoOk(&blk)) return;
        const hint = std.mem.readInt(u32, blk[492..496], .little);
        if (hint >= 2 and hint <= self.bpb.max_cluster) self.next_hint = hint;
    }

    pub fn updateFsInfo(self: *FatCache) void {
        if (self.bpb.fsinfo_lba == 0) return;
        var blk: sd_image.Block = undefined;
        const lba = self.bpb.part_lba + self.bpb.fsinfo_lba;
        if (!self.store.readBlock(lba, &blk) or !fsInfoOk(&blk)) return;
        const prev_free = std.mem.readInt(u32, blk[488..492], .little);
        if (prev_free != 0xFFFF_FFFF) {
            const next_cnt: u64 = (@as(u64, prev_free) + self.freed) -| self.allocated;
            std.mem.writeInt(u32, blk[488..492], @intCast(@min(next_cnt, self.bpb.total_clusters)), .little);
        }
        std.mem.writeInt(u32, blk[492..496], self.next_hint, .little);
        _ = self.store.writeBlock(lba, &blk);
        if (self.bpb.backup_boot_lba > 0 and self.bpb.backup_boot_lba + 1 < self.bpb.rsvd) {
            _ = self.store.writeBlock(self.bpb.part_lba + self.bpb.backup_boot_lba + 1, &blk);
        }
    }
};

test "Fat32Bpb rejects crafted overflow BPB and out-of-bounds clusters" {
    const gpa = std.testing.allocator;
    var img = sd_image.Image.init(gpa);
    defer img.deinit();
    _ = img.resize(2048);
    var b0: sd_image.Block = @splat(0);
    std.mem.writeInt(u16, b0[11..13], 512, .little);
    b0[13] = 8;
    std.mem.writeInt(u16, b0[14..16], 32, .little);
    b0[16] = 2;
    std.mem.writeInt(u32, b0[36..40], 0x8000_0001, .little);
    std.mem.writeInt(u32, b0[44..48], 2, .little);
    b0[510] = 0x55;
    b0[511] = 0xAA;
    try std.testing.expect(img.write(0, &b0));
    try std.testing.expectError(error.InvalidFat32Image, Fat32Bpb.parseStore(.{ .mem_ro = &img }));
}
