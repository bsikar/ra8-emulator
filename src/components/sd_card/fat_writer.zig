//! Streaming FAT32 volume formatter, 64 KiB chunked file upserter, path
//! traversal validator, and directory summary helpers
//! (`ra8.components.sd_card.fat_writer`, RA8EMU-1607).
const std = @import("std");

const disk_card = @import("disk_card.zig");
const fat_bpb = @import("fat_bpb.zig");
const fat_dir = @import("fat_dir.zig");
const sd_dirent = @import("dirent.zig");
const sd_fat = @import("fat.zig");
const sd_format = @import("format/format.zig");
const sd_image = @import("image.zig");

pub const SectorStore = fat_bpb.SectorStore;
pub const Fat32Bpb = fat_bpb.Fat32Bpb;
pub const FatCache = fat_bpb.FatCache;
pub const SdListItem = fat_dir.SdListItem;
pub const DirEntryView = fat_dir.DirEntryView;
pub const FoundDirEntry = fat_dir.FoundDirEntry;
pub const scanDir = fat_dir.scanDir;
pub const findDirMatch = fat_dir.findDirMatch;
pub const walkFat32Dir = fat_dir.walkFat32Dir;

pub const max_sd_file_bytes: usize = disk_card.max_ram_file_bytes;
pub const max_disk_sd_file_bytes: u64 = disk_card.max_disk_file_bytes;
pub const stream_chunk_bytes: usize = 64 * 1024;
pub const max_sd_path_len: usize = 256;
pub const default_volume_label = "RA8";

pub const StreamReadError = error{
    TruncatedBody,
    ReadTimeout,
    ReadFailed,
};

pub const StreamReadFn = *const fn (ctx: *anyopaque, buf: []u8) StreamReadError!usize;

pub const LockHooks = struct {
    ctx: *anyopaque,
    lock: *const fn (*anyopaque) void,
    unlock: *const fn (*anyopaque) void,
};

pub const SdSummary = struct {
    file_count: usize = 0,
    total_bytes: u64 = 0,
};

/// Format a sparse disk or RAM store with a clean FAT32 volume.
pub fn formatStoreFat32(store: SectorStore, label: []const u8) !void {
    const layout = try sd_format.solve(.fat32, store.capacityBlocks());
    const boot = try sd_fat.bootSector32(layout, sd_format.rule.fats, label);
    const info = sd_fat.fsInfoSector(layout.clusters);
    const head = sd_fat.fatHead32();
    const zero_blk: sd_image.Block = @splat(0);
    if (!store.writeBlock(0, &boot) or !store.writeBlock(sd_fat.fsinfo_sector, &info) or
        !store.writeBlock(sd_fat.backup_sector, &boot) or
        !store.writeBlock(sd_fat.backup_sector + sd_fat.fsinfo_sector, &info))
    {
        return error.SdIoError;
    }
    for (0..sd_format.rule.fats) |copy| {
        const lba = layout.reserved_sectors + @as(u32, @intCast(copy)) * layout.fat_sectors;
        if (!store.writeBlock(lba, &head)) return error.SdIoError;
    }
    const data_start = layout.reserved_sectors + sd_format.rule.fats * layout.fat_sectors;
    for (0..layout.sectors_per_cluster) |s| {
        if (!store.writeBlock(data_start + @as(u32, @intCast(s)), &zero_blk)) return error.SdIoError;
    }
}

/// Format an all-zero `DiskCard` as FAT32 on first writable open.
pub fn ensureFormatted(dc: *disk_card.DiskCard, label: []const u8) !void {
    if (!dc.writable) return;
    var b0: sd_image.Block = @splat(0);
    if (dc.readBlock(0, &b0) and std.mem.allEqual(u8, &b0, 0)) {
        try formatStoreFat32(.{ .disk = dc }, label);
        dc.sync();
    }
}

pub fn validateSdRelPath(rel_path: []const u8) error{InvalidSdPath}!void {
    if (rel_path.len == 0 or rel_path.len > max_sd_path_len) return error.InvalidSdPath;
    if (rel_path[0] == '/' or rel_path[rel_path.len - 1] == '/') return error.InvalidSdPath;
    for (rel_path) |c| {
        if (isInvalidPathChar(c)) return error.InvalidSdPath;
    }
    var seg_count: usize = 0;
    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |seg| {
        if (!isValidPathSegment(seg)) return error.InvalidSdPath;
        seg_count += 1;
        if (seg_count > 8) return error.InvalidSdPath;
    }
    if (seg_count == 0) return error.InvalidSdPath;
}

fn isValidPathSegment(seg: []const u8) bool {
    if (seg.len == 0 or seg.len > 120) return false;
    return seg[0] != '.' and seg[seg.len - 1] != ' ' and seg[seg.len - 1] != '.';
}

fn isInvalidPathChar(c: u8) bool {
    if (c == 0 or c == '\\' or c < 0x20 or c >= 0x7F) return true;
    return switch (c) {
        ':', '*', '?', '"', '<', '>', '|' => true,
        else => false,
    };
}

pub fn upsertFileIntoImage(
    allocator: std.mem.Allocator,
    img: *sd_image.Image,
    rel_path: []const u8,
    bytes: []const u8,
) !void {
    _ = allocator;
    try validateSdRelPath(rel_path);
    if (bytes.len > max_sd_file_bytes) return error.SdFileTooLarge;
    if (img.held() == 0 and img.capacity_blocks < 128 * 1024) _ = img.resize(128 * 1024);
    var sr: SliceStream = .{ .data = bytes };
    try upsertFileStreaming(.{ .mem_rw = img }, rel_path, bytes.len, &sr, SliceStream.read, null);
}

pub fn upsertFile(store: SectorStore, rel_path: []const u8, bytes: []const u8) !void {
    var sr: SliceStream = .{ .data = bytes };
    try upsertFileStreaming(store, rel_path, bytes.len, &sr, SliceStream.read, null);
}

const SliceStream = struct {
    data: []const u8,
    off: usize = 0,

    fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.off >= self.data.len) return 0;
        const n = @min(dst.len, self.data.len - self.off);
        @memcpy(dst[0..n], self.data[self.off .. self.off + n]);
        self.off += n;
        return n;
    }
};

const LockGuard = struct {
    hooks: ?LockHooks,
    held: bool = false,

    fn set(self: *LockGuard, want: bool) void {
        const lk = self.hooks orelse return;
        if (want and !self.held) {
            lk.lock(lk.ctx);
            self.held = true;
        } else if (!want and self.held) {
            self.held = false;
            lk.unlock(lk.ctx);
        }
    }
};

/// Stream a file of `content_len` bytes into a FAT32 `SectorStore` in 64 KiB
/// chunks (updating FAT1/FAT2, FSInfo, and VFAT LFN/8.3 directory entries).
pub fn upsertFileStreaming(
    store: SectorStore,
    rel_path: []const u8,
    content_len: u64,
    reader_ctx: *anyopaque,
    read_fn: StreamReadFn,
    locks: ?LockHooks,
) !void {
    try validateSdRelPath(rel_path);
    if (content_len > std.math.maxInt(u32)) return error.SdFileTooLarge;

    var guard: LockGuard = .{ .hooks = locks };
    defer guard.set(false);

    guard.set(true);
    const bpb = try prepareVolumeBpb(store, content_len);
    const clus_bytes: usize = @as(usize, bpb.spc) * 512;
    var fat: FatCache = .{ .store = store, .bpb = bpb };
    fat.loadFsInfoHint();
    guard.set(false);

    var first_clus: u32 = 0;
    errdefer rollbackChain(store, &fat, &guard, first_clus);

    try streamFileClusters(store, bpb, &fat, &guard, clus_bytes, content_len, reader_ctx, read_fn, &first_clus);
    try commitFileEntry(store, bpb, &fat, &guard, rel_path, first_clus, @intCast(content_len));
}

fn prepareVolumeBpb(store: SectorStore, content_len: u64) !Fat32Bpb {
    const bpb = (try Fat32Bpb.parseStore(store)) orelse blk: {
        try formatStoreFat32(store, default_volume_label);
        break :blk (try Fat32Bpb.parseStore(store)) orelse return error.InvalidFat32Image;
    };
    const clus_bytes: usize = @as(usize, bpb.spc) * 512;
    if (clus_bytes == 0 or clus_bytes > stream_chunk_bytes) return error.InvalidFat32Image;
    if (content_len > 0 and (content_len + clus_bytes - 1) / clus_bytes > bpb.total_clusters) {
        return error.SdFileTooLarge;
    }
    return bpb;
}

fn rollbackChain(store: SectorStore, fat: *FatCache, guard: *LockGuard, first_clus: u32) void {
    if (first_clus < 2) return;
    guard.set(true);
    fat.invalidate();
    fat.freeChain(first_clus) catch |err| std.log.warn("fat rollback freeChain: {s}", .{@errorName(err)});
    fat.flush() catch |err| std.log.warn("fat rollback flush: {s}", .{@errorName(err)});
    fat.updateFsInfo();
    store.sync();
    guard.set(false);
}

fn streamFileClusters(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    guard: *LockGuard,
    clus_bytes: usize,
    content_len: u64,
    reader_ctx: *anyopaque,
    read_fn: StreamReadFn,
    first_clus: *u32,
) !void {
    var chunk_buf: [stream_chunk_bytes]u8 = undefined;
    var run_clus: [stream_chunk_bytes / 512]u32 = undefined;
    var prev_tail: u32 = 0;
    var written: u64 = 0;
    while (written < content_len) {
        const want: usize = @intCast(@min(@as(u64, stream_chunk_bytes), content_len - written));
        try readChunkAll(reader_ctx, read_fn, chunk_buf[0..want]);
        const need_c = (want + clus_bytes - 1) / clus_bytes;
        if (need_c * clus_bytes > want) @memset(chunk_buf[want .. need_c * clus_bytes], 0);
        try writeClusterBatch(
            store,
            bpb,
            fat,
            guard,
            clus_bytes,
            &chunk_buf,
            &run_clus,
            need_c,
            first_clus,
            &prev_tail,
        );
        written += want;
    }
}

fn readChunkAll(reader_ctx: *anyopaque, read_fn: StreamReadFn, dst: []u8) StreamReadError!void {
    var got: usize = 0;
    while (got < dst.len) {
        const n = try read_fn(reader_ctx, dst[got..]);
        if (n == 0) return StreamReadError.TruncatedBody;
        got += n;
    }
}

fn writeClusterBatch(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    guard: *LockGuard,
    clus_bytes: usize,
    chunk_buf: *[stream_chunk_bytes]u8,
    run_clus: *[stream_chunk_bytes / 512]u32,
    need_c: usize,
    first_clus: *u32,
    prev_tail: *u32,
) !void {
    guard.set(true);
    fat.invalidate();
    for (0..need_c) |ci| {
        const c = try fat.allocCluster();
        run_clus[ci] = c;
        if (first_clus.* == 0) first_clus.* = c else try fat.writeEntry(prev_tail.*, c);
        prev_tail.* = c;
    }
    try fat.flush();
    var s0: usize = 0;
    while (s0 < need_c) {
        var s1 = s0 + 1;
        while (s1 < need_c and run_clus[s1] == run_clus[s1 - 1] + 1) : (s1 += 1) {}
        const base_lba = bpb.clusterLba(run_clus[s0]) orelse return error.InvalidFat32Image;
        if (!store.writeSpan(base_lba, chunk_buf[s0 * clus_bytes .. s1 * clus_bytes])) return error.SdIoError;
        s0 = s1;
    }
    guard.set(false);
}

fn commitFileEntry(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    guard: *LockGuard,
    rel_path: []const u8,
    first_clus: u32,
    size_u32: u32,
) !void {
    guard.set(true);
    fat.invalidate();
    var cur_dir = bpb.root_clus;
    var it = std.mem.splitScalar(u8, rel_path, '/');
    var prev_seg = it.next() orelse return error.InvalidSdPath;
    while (it.next()) |next_seg| {
        cur_dir = try fat_dir.ensureDirCluster(store, bpb, fat, cur_dir, prev_seg);
        prev_seg = next_seg;
    }
    if (try findDirMatch(store, bpb, cur_dir, prev_seg, null)) |existing| {
        if (existing.is_dir) return error.InvalidSdPath;
        try updateExistingFileEntry(store, fat, existing, first_clus, size_u32);
    } else {
        try fat_dir.insertDirEntry(store, bpb, fat, cur_dir, prev_seg, sd_dirent.attr.archive, first_clus, size_u32);
    }
    try fat.flush();
    fat.updateFsInfo();
    store.sync();
    guard.set(false);
}

fn updateExistingFileEntry(
    store: SectorStore,
    fat: *FatCache,
    existing: FoundDirEntry,
    first_clus: u32,
    size_u32: u32,
) !void {
    var blk: sd_image.Block = undefined;
    if (!store.readBlock(existing.short_lba, &blk)) return error.SdIoError;
    std.mem.writeInt(u16, blk[existing.short_off + 20 ..][0..2], @truncate(first_clus >> 16), .little);
    std.mem.writeInt(u16, blk[existing.short_off + 26 ..][0..2], @truncate(first_clus), .little);
    std.mem.writeInt(u32, blk[existing.short_off + 28 ..][0..4], size_u32, .little);
    if (!store.writeBlock(existing.short_lba, &blk)) return error.SdIoError;
    if (existing.first_cluster >= 2 and existing.first_cluster != first_clus) {
        try fat.freeChain(existing.first_cluster);
    }
}

pub fn listStoreFiles(allocator: std.mem.Allocator, store: SectorStore) !std.ArrayList(SdListItem) {
    var items: std.ArrayList(SdListItem) = .empty;
    errdefer freeSdList(allocator, &items);
    const bpb = (try Fat32Bpb.parseStore(store)) orelse return items;
    try walkFat32Dir(allocator, store, bpb, bpb.root_clus, "", 0, &items);
    return items;
}

pub fn freeSdList(allocator: std.mem.Allocator, items: *std.ArrayList(SdListItem)) void {
    for (items.items) |it| {
        allocator.free(it.path);
    }
    items.deinit(allocator);
}

pub fn summarizeStore(allocator: std.mem.Allocator, store: SectorStore) SdSummary {
    var out: SdSummary = .{};
    var items = listStoreFiles(allocator, store) catch return out;
    defer freeSdList(allocator, &items);
    for (items.items) |it| {
        if (it.is_dir) continue;
        out.file_count += 1;
        out.total_bytes += it.size;
    }
    return out;
}

pub fn summarizeImage(allocator: std.mem.Allocator, img: *const sd_image.Image) SdSummary {
    return summarizeStore(allocator, .{ .mem_ro = img });
}

test "fat_writer upserts, overwrites, and lists FAT32 files while rejecting traversal" {
    const gpa = std.testing.allocator;
    var img = sd_image.Image.init(gpa);
    defer img.deinit();

    try std.testing.expectError(error.InvalidSdPath, upsertFileIntoImage(gpa, &img, "../bad.txt", "x"));
    try std.testing.expectError(error.InvalidSdPath, upsertFileIntoImage(gpa, &img, "/abs.txt", "x"));
    try upsertFileIntoImage(gpa, &img, "BOOKS/alice.epub", "epb-v1");
    try upsertFileIntoImage(gpa, &img, "MUSIC/track01.flac", "flac-bytes");
    try upsertFileIntoImage(gpa, &img, "BOOKS/alice.epub", "epb-v2-longer");

    const sum = summarizeImage(gpa, &img);
    try std.testing.expectEqual(@as(usize, 2), sum.file_count);
    try std.testing.expectEqual(@as(u64, "epb-v2-longer".len + "flac-bytes".len), sum.total_bytes);

    var items = try listStoreFiles(gpa, .{ .mem_ro = &img });
    defer freeSdList(gpa, &items);
    var saw_alice = false;
    var saw_flac = false;
    for (items.items) |it| {
        if (std.mem.eql(u8, it.path, "BOOKS/alice.epub")) saw_alice = true;
        if (std.mem.eql(u8, it.path, "MUSIC/track01.flac")) saw_flac = true;
    }
    try std.testing.expect(saw_alice and saw_flac);
}

test "fat_writer formats and streams into 4 GiB sparse DiskCard with VFAT LFN readback" {
    const gpa = std.testing.allocator;
    var mem = SparseTestBacking.init(gpa, 4 * 1024 * 1024 * 1024);
    const dc = try disk_card.DiskCard.init(gpa, disk_card.backingFrom(SparseTestBacking, &mem), true);
    defer dc.deinit();

    try ensureFormatted(dc, "TEST4G");
    const store: SectorStore = .{ .disk = dc };
    const payload = "hello-sparse-4g-vfat-long-file-name";
    try upsertFile(store, "BOOKS/Manga/Volume 01 Long Name.epub", payload);
    const sum = summarizeStore(gpa, store);
    try std.testing.expectEqual(@as(usize, 1), sum.file_count);
    try std.testing.expectEqual(@as(u64, payload.len), sum.total_bytes);
}

const SparseTestBacking = struct {
    allocator: std.mem.Allocator,
    total_bytes: u64,
    sectors: std.AutoHashMap(u64, *sd_image.Block),

    fn init(allocator: std.mem.Allocator, total_bytes: u64) SparseTestBacking {
        return .{
            .allocator = allocator,
            .total_bytes = total_bytes,
            .sectors = std.AutoHashMap(u64, *sd_image.Block).init(allocator),
        };
    }

    pub fn sizeBytes(self: *const SparseTestBacking) u64 {
        return self.total_bytes;
    }

    pub fn readAt(self: *SparseTestBacking, offset: u64, out: []u8) disk_card.BackingError!usize {
        if (offset >= self.total_bytes) return error.OutOfRange;
        @memset(out, 0);
        if ((offset % 512) == 0 and out.len == 512) {
            if (self.sectors.get(offset / 512)) |blk| @memcpy(out, blk);
        }
        return out.len;
    }

    pub fn writeAt(self: *SparseTestBacking, offset: u64, data: []const u8) disk_card.BackingError!void {
        if (offset + data.len > self.total_bytes) return error.OutOfRange;
        var pos: usize = 0;
        while (pos + 512 <= data.len) : (pos += 512) {
            const lba = (offset + pos) / 512;
            const entry = self.sectors.getOrPut(lba) catch return error.IoFailed;
            if (!entry.found_existing) {
                entry.value_ptr.* = self.allocator.create(sd_image.Block) catch {
                    _ = self.sectors.remove(lba);
                    return error.IoFailed;
                };
            }
            @memcpy(entry.value_ptr.*, data[pos .. pos + 512]);
        }
    }

    pub fn sync(_: *SparseTestBacking) disk_card.BackingError!void {}

    pub fn close(self: *SparseTestBacking) void {
        var it = self.sectors.valueIterator();
        while (it.next()) |blk| {
            self.allocator.destroy(blk.*);
        }
        self.sectors.deinit();
    }
};
