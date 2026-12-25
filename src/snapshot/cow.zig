//! Dirty-page copy-on-write snapshot restore for sub-millisecond fuzzing resets
//! (RA8EMU-1436).
//!
//! Tracks guest memory writes at 4 KiB page granularity. The first time a page
//! is written after snapshot capture, its pre-write golden image is saved into
//! a warm page pool. Subsequent resets restore only the pages dirtied during
//! the iteration and keep golden copies cached, avoiding per-iteration
//! allocation and avoiding full-RAM copies.
const std = @import("std");

/// Hardware-aligned CoW page size (4 KiB).
pub const page_size: usize = 4096;
pub const page_shift: u6 = 12;
pub const Page = [page_size]u8;

pub const Error = error{
    NeedsFullRestore,
    OutOfMemory,
};

/// Canonical identity of one 4 KiB page inside a backing memory region.
pub const PageKey = struct {
    base: u32,
    page_index: u32,
};

/// Telemetry for snapshot reset throughput and dirty-set size.
pub const Stats = struct {
    cached_pages: usize = 0,
    dirty_pages: usize = 0,
    restores: u64 = 0,
    pages_restored: u64 = 0,
    bytes_restored: u64 = 0,
    full_fallbacks: u64 = 0,
};

/// Callback used on first touch of a page to read its pre-write 4 KiB image.
pub const PageReader = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, base: u32, offset: u64, into: []u8) bool,

    pub fn read(self: PageReader, base: u32, offset: u64, into: []u8) bool {
        return self.readFn(self.context, base, offset, into);
    }
};

/// Callback used during restore to write a saved 4 KiB golden page back.
pub const PageWriter = struct {
    context: *anyopaque,
    writeFn: *const fn (context: *anyopaque, base: u32, offset: u64, bytes: []const u8) anyerror!void,

    pub fn write(self: PageWriter, base: u32, offset: u64, bytes: []const u8) anyerror!void {
        return self.writeFn(self.context, base, offset, bytes);
    }
};

const PoolEntry = struct {
    key: PageKey,
    dirty: bool = false,
    bytes: *Page,
};

/// Dirty-page copy-on-write snapshot store.
pub const CowSnapshot = struct {
    allocator: std.mem.Allocator,
    golden_pages: std.AutoHashMapUnmanaged(PageKey, usize) = .empty,
    pool: std.ArrayListUnmanaged(PoolEntry) = .empty,
    dirty_indices: std.ArrayListUnmanaged(usize) = .empty,
    non_mem_blob: []u8 = &.{},
    needs_full_restore: bool = false,
    restoring: bool = false,
    has_last_dirty: bool = false,
    last_dirty_base: u32 = 0,
    last_dirty_page: u32 = 0,
    stats_data: Stats = .{},

    pub fn init(allocator: std.mem.Allocator) CowSnapshot {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CowSnapshot) void {
        self.clearCache();
        self.golden_pages.deinit(self.allocator);
        self.pool.deinit(self.allocator);
        self.dirty_indices.deinit(self.allocator);
        if (self.non_mem_blob.len > 0) self.allocator.free(self.non_mem_blob);
        self.* = undefined;
    }

    /// Store a copy of the non-memory state blob (CPU registers + peripherals).
    pub fn setNonMemoryState(self: *CowSnapshot, bytes: []const u8) error{OutOfMemory}!void {
        const copy: []u8 = if (bytes.len > 0) try self.allocator.dupe(u8, bytes) else &.{};
        if (self.non_mem_blob.len > 0) self.allocator.free(self.non_mem_blob);
        self.non_mem_blob = copy;
    }

    pub fn nonMemoryState(self: *const CowSnapshot) []const u8 {
        return self.non_mem_blob;
    }

    /// Drop all cached golden pages and reset dirty tracking for a new base snapshot.
    pub fn clearCache(self: *CowSnapshot) void {
        for (self.pool.items) |entry| {
            self.allocator.destroy(entry.bytes);
        }
        self.pool.clearRetainingCapacity();
        self.golden_pages.clearRetainingCapacity();
        self.dirty_indices.clearRetainingCapacity();
        self.needs_full_restore = false;
        self.has_last_dirty = false;
        self.stats_data.cached_pages = 0;
        self.stats_data.dirty_pages = 0;
    }

    /// Record a guest write spanning `[offset .. offset + len)` in region `base`
    /// BEFORE the write mutates guest backing memory.
    pub fn onWrite(
        self: *CowSnapshot,
        base: u32,
        offset: u64,
        len: usize,
        reader: PageReader,
    ) error{OutOfMemory}!void {
        if (self.restoring or self.needs_full_restore or len == 0) return;
        const end_offset = std.math.add(u64, offset, @as(u64, len) - 1) catch {
            self.needs_full_restore = true;
            return;
        };
        const first_page_u64 = offset >> page_shift;
        const last_page_u64 = end_offset >> page_shift;
        if (last_page_u64 > std.math.maxInt(u32)) {
            self.needs_full_restore = true;
            return;
        }
        var page: u32 = @intCast(first_page_u64);
        const last: u32 = @intCast(last_page_u64);
        if (page == last and self.isLastDirty(base, page)) return;
        while (true) {
            try self.markPageDirty(base, page, reader);
            if (page == last or self.needs_full_restore) break;
            page += 1;
        }
    }

    /// Save the golden pre-image of a single page on first touch and mark dirty.
    inline fn isLastDirty(self: *const CowSnapshot, base: u32, page_index: u32) bool {
        return self.has_last_dirty and self.last_dirty_base == base and self.last_dirty_page == page_index;
    }

    inline fn rememberDirty(self: *CowSnapshot, base: u32, page_index: u32) void {
        self.has_last_dirty = true;
        self.last_dirty_base = base;
        self.last_dirty_page = page_index;
    }

    pub fn markPageDirty(
        self: *CowSnapshot,
        base: u32,
        page_index: u32,
        reader: PageReader,
    ) error{OutOfMemory}!void {
        if (self.restoring or self.needs_full_restore) return;
        if (self.isLastDirty(base, page_index)) return;
        const key: PageKey = .{ .base = base, .page_index = page_index };
        if (self.golden_pages.get(key)) |idx| {
            if (!self.pool.items[idx].dirty) {
                try self.dirty_indices.append(self.allocator, idx);
                self.pool.items[idx].dirty = true;
                self.stats_data.dirty_pages = self.dirty_indices.items.len;
            }
            self.rememberDirty(base, page_index);
            return;
        }

        const page_buf = try self.allocator.create(Page);
        errdefer self.allocator.destroy(page_buf);
        const page_offset = @as(u64, page_index) << page_shift;
        if (!reader.read(base, page_offset, page_buf)) {
            self.allocator.destroy(page_buf);
            self.needs_full_restore = true;
            return;
        }

        const idx = self.pool.items.len;
        try self.pool.ensureUnusedCapacity(self.allocator, 1);
        try self.dirty_indices.ensureUnusedCapacity(self.allocator, 1);
        try self.golden_pages.put(self.allocator, key, idx);
        self.pool.appendAssumeCapacity(.{
            .key = key,
            .dirty = true,
            .bytes = page_buf,
        });
        self.dirty_indices.appendAssumeCapacity(idx);
        self.rememberDirty(base, page_index);
        self.stats_data.cached_pages = self.pool.items.len;
        self.stats_data.dirty_pages = self.dirty_indices.items.len;
    }

    /// Mark that a structural barrier occurred (wipe, remap, full snapshot load)
    /// so the next restore falls back to a full restore.
    pub fn markBarrier(self: *CowSnapshot) void {
        if (self.restoring) return;
        self.needs_full_restore = true;
    }

    /// Acknowledge that the caller completed a full restore and reset dirty state.
    pub fn finishFullRestore(self: *CowSnapshot) void {
        for (self.dirty_indices.items) |idx| {
            self.pool.items[idx].dirty = false;
        }
        self.dirty_indices.clearRetainingCapacity();
        self.needs_full_restore = false;
        self.has_last_dirty = false;
        self.stats_data.dirty_pages = 0;
        self.stats_data.full_fallbacks += 1;
        self.stats_data.restores += 1;
    }

    /// Restore all dirty pages back to their golden pre-write images.
    /// Returns the number of 4 KiB pages restored.
    pub fn restoreDirty(self: *CowSnapshot, writer: PageWriter) anyerror!usize {
        if (self.needs_full_restore) return Error.NeedsFullRestore;
        self.has_last_dirty = false;
        self.restoring = true;
        defer self.restoring = false;

        const count = self.dirty_indices.items.len;
        for (self.dirty_indices.items) |idx| {
            const entry = &self.pool.items[idx];
            const page_offset = @as(u64, entry.key.page_index) << page_shift;
            writer.write(entry.key.base, page_offset, entry.bytes) catch |err| {
                self.needs_full_restore = true;
                return err;
            };
            entry.dirty = false;
        }
        self.dirty_indices.clearRetainingCapacity();
        self.stats_data.dirty_pages = 0;
        self.stats_data.restores += 1;
        self.stats_data.pages_restored +|= count;
        self.stats_data.bytes_restored +|= @as(u64, count) *| page_size;
        return count;
    }

    pub fn dirtyCount(self: *const CowSnapshot) usize {
        return self.dirty_indices.items.len;
    }

    pub fn cachedCount(self: *const CowSnapshot) usize {
        return self.pool.items.len;
    }

    pub fn stats(self: *const CowSnapshot) Stats {
        return self.stats_data;
    }
};

test "CowSnapshot restores only dirtied pages and preserves clean pages" {
    const allocator = std.testing.allocator;
    const ram = try allocator.alloc(u8, 64 * page_size);
    defer allocator.free(ram);
    for (ram, 0..) |*b, i| {
        b.* = @truncate((i *% 31) +% 7);
    }
    const golden = try allocator.dupe(u8, ram);
    defer allocator.free(golden);

    var backing: SliceBacking = .{ .base = 0x2200_0000, .bytes = ram };
    var cow = CowSnapshot.init(allocator);
    defer cow.deinit();

    // Mutate bytes spanning pages 2 and 3, plus page 10.
    try backing.writeThrough(&cow, 2 * page_size + page_size - 4, "ABCDEFGH");
    try backing.writeThrough(&cow, 10 * page_size + 128, "FUZZ!");
    try std.testing.expectEqual(@as(usize, 3), cow.dirtyCount());
    try std.testing.expectEqual(@as(usize, 3), cow.cachedCount());
    try std.testing.expect(!std.mem.eql(u8, golden, ram));

    const restored = try cow.restoreDirty(backing.writer());
    try std.testing.expectEqual(@as(usize, 3), restored);
    try std.testing.expectEqual(@as(usize, 0), cow.dirtyCount());
    try std.testing.expectEqual(@as(usize, 3), cow.cachedCount());
    try std.testing.expectEqualSlices(u8, golden, ram);

    // Second iteration touching an already-cached page does not grow cache.
    try backing.writeThrough(&cow, 2 * page_size + 16, "ZZZZ");
    try std.testing.expectEqual(@as(usize, 1), cow.dirtyCount());
    try std.testing.expectEqual(@as(usize, 3), cow.cachedCount());
    try std.testing.expectEqual(@as(usize, 1), try cow.restoreDirty(backing.writer()));
    try std.testing.expectEqualSlices(u8, golden, ram);
}

test "CowSnapshot handles barriers, non-memory state, and sub-ms throughput" {
    const allocator = std.testing.allocator;
    const ram = try allocator.alloc(u8, 32 * page_size);
    defer allocator.free(ram);
    @memset(ram, 0x5A);

    var backing: SliceBacking = .{ .base = 0x2200_0000, .bytes = ram };
    var cow = CowSnapshot.init(allocator);
    defer cow.deinit();

    try cow.setNonMemoryState("regs-and-periphs");
    try std.testing.expectEqualStrings("regs-and-periphs", cow.nonMemoryState());

    // Barrier forces full-restore signal until acknowledged.
    cow.markBarrier();
    try std.testing.expectError(Error.NeedsFullRestore, cow.restoreDirty(backing.writer()));
    cow.finishFullRestore();
    try std.testing.expectEqual(@as(u64, 1), cow.stats().full_fallbacks);

    // Run 2000 dirty-page restores touching 4 pages each and verify sub-ms reset.
    const start_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        const tag = [4]u8{ @truncate(iter), 0xAA, 0xBB, 0xCC };
        try backing.writeThrough(&cow, 0 * page_size + 32, &tag);
        try backing.writeThrough(&cow, 1 * page_size + 64, &tag);
        try backing.writeThrough(&cow, 4 * page_size + 12, &tag);
        try backing.writeThrough(&cow, 7 * page_size + 99, &tag);
        const pages = try cow.restoreDirty(backing.writer());
        try std.testing.expectEqual(@as(usize, 4), pages);
    }
    const elapsed_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds - start_ns;
    // 2000 resets must complete in well under 2 seconds (>1k resets/s target).
    try std.testing.expect(elapsed_ns < 2_000_000_000);
    try std.testing.expectEqual(@as(u64, 8000), cow.stats().pages_restored);
}

const SliceBacking = struct {
    base: u32,
    bytes: []u8,

    fn reader(self: *SliceBacking) PageReader {
        return .{ .context = self, .readFn = readSlice };
    }

    fn writer(self: *SliceBacking) PageWriter {
        return .{ .context = self, .writeFn = writeSlice };
    }

    fn readSlice(context: *anyopaque, base: u32, offset: u64, into: []u8) bool {
        const self: *SliceBacking = @ptrCast(@alignCast(context));
        if (base != self.base) return false;
        const off: usize = @intCast(offset);
        if (off + into.len > self.bytes.len) return false;
        @memcpy(into, self.bytes[off..][0..into.len]);
        return true;
    }

    fn writeSlice(context: *anyopaque, base: u32, offset: u64, bytes: []const u8) anyerror!void {
        const self: *SliceBacking = @ptrCast(@alignCast(context));
        if (base != self.base) return error.BadBase;
        const off: usize = @intCast(offset);
        if (off + bytes.len > self.bytes.len) return error.OutOfBounds;
        @memcpy(self.bytes[off..][0..bytes.len], bytes);
    }

    fn writeThrough(self: *SliceBacking, cow: *CowSnapshot, offset: usize, data: []const u8) !void {
        try cow.onWrite(self.base, offset, data.len, self.reader());
        @memcpy(self.bytes[offset..][0..data.len], data);
    }
};

test "CowSnapshot restoreDirty marks needs_full_restore when writer fails" {
    var cow = CowSnapshot.init(std.testing.allocator);
    defer cow.deinit();
    var mem: [page_size]u8 = @splat(0x11);
    var backing = SliceBacking{ .base = 0x2200_0000, .bytes = &mem };
    try cow.onWrite(backing.base, 0, 1, backing.reader());
    const FailWriter = struct {
        fn write(_: *anyopaque, _: u32, _: u64, _: []const u8) anyerror!void {
            return error.DiskFull;
        }
    };
    var ctx: u8 = 0;
    const err = cow.restoreDirty(.{ .context = &ctx, .writeFn = FailWriter.write });
    try std.testing.expectError(error.DiskFull, err);
    try std.testing.expect(cow.needs_full_restore);
}

test "CowSnapshot MRU dirty cache invalidates on restore, clearCache, and finishFullRestore" {
    const allocator = std.testing.allocator;
    var mem: [2 * page_size]u8 = @splat(0x22);
    var backing = SliceBacking{ .base = 0x2200_0000, .bytes = &mem };
    var cow = CowSnapshot.init(allocator);
    defer cow.deinit();

    // Repeated writes on same page hit MRU without duplicating dirty_indices.
    try backing.writeThrough(&cow, 16, "AAAA");
    try backing.writeThrough(&cow, 32, "BBBB");
    try std.testing.expectEqual(@as(usize, 1), cow.dirtyCount());

    // restoreDirty clears MRU so subsequent write to same page re-marks dirty.
    try std.testing.expectEqual(@as(usize, 1), try cow.restoreDirty(backing.writer()));
    try backing.writeThrough(&cow, 16, "CCCC");
    try std.testing.expectEqual(@as(usize, 1), cow.dirtyCount());
    try std.testing.expectEqual(@as(usize, 1), try cow.restoreDirty(backing.writer()));
    try std.testing.expectEqual(@as(u8, 0x22), mem[16]);

    // finishFullRestore clears MRU so subsequent write to same page re-marks dirty.
    try backing.writeThrough(&cow, 16, "DDDD");
    cow.finishFullRestore();
    try backing.writeThrough(&cow, 16, "EEEE");
    try std.testing.expectEqual(@as(usize, 1), cow.dirtyCount());

    // clearCache clears MRU and golden pool so new pre-image is captured.
    cow.clearCache();
    @memset(&mem, 0x77);
    try backing.writeThrough(&cow, 16, "FFFF");
    try std.testing.expectEqual(@as(usize, 1), cow.dirtyCount());
    try std.testing.expectEqual(@as(usize, 1), try cow.restoreDirty(backing.writer()));
    try std.testing.expectEqual(@as(u8, 0x77), mem[16]);
}

test "CowSnapshot onWrite short-circuits immediately when page read triggers full restore" {
    const CounterReader = struct {
        calls: usize = 0,
        fn read(context: *anyopaque, _: u32, _: u64, _: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return false;
        }
    };
    var cow = CowSnapshot.init(std.testing.allocator);
    defer cow.deinit();
    var counter: CounterReader = .{};
    try cow.onWrite(0x2200_0000, 0, 1024 * 1024 * 1024, .{ .context = &counter, .readFn = CounterReader.read });
    try std.testing.expect(cow.needs_full_restore);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
}
