//! Built-in dirty-page copy-on-write pool with 1-entry MRU dirty-page cache
//! (matching `ra8_snapshot.cow.CowSnapshot`) for `GuestSnapshot`.
const std = @import("std");

pub const page_size: usize = 4096;
pub const page_shift: u6 = 12;
pub const Page = [page_size]u8;

/// Callback used on first touch of a page to fetch its pre-write golden image.
pub const PageReader = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, base: u32, offset: u64, into: []u8) bool,
};

/// Callback used during restore to write a saved 4 KiB golden page back.
pub const PageWriter = struct {
    context: *anyopaque,
    writeFn: *const fn (context: *anyopaque, base: u32, offset: u64, bytes: []const u8) anyerror!void,
};

pub const Stats = struct {
    cached_pages: usize = 0,
    dirty_pages: usize = 0,
    restores: u64 = 0,
    pages_restored: u64 = 0,
    full_fallbacks: u64 = 0,
};

const PageKey = struct { base: u32, page_index: u32 };
const PoolEntry = struct { key: PageKey, dirty: bool = false, bytes: *Page };

/// Built-in dirty-page pool used when no external `CowBackend` is supplied
/// (and for secondary-core private memory pages).
pub const LocalPool = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(PageKey, usize) = .empty,
    pool: std.ArrayListUnmanaged(PoolEntry) = .empty,
    dirty: std.ArrayListUnmanaged(usize) = .empty,
    needs_full: bool = false,
    restoring: bool = false,
    has_last_dirty: bool = false,
    last_dirty_base: u32 = 0,
    last_dirty_page: u32 = 0,
    stats_data: Stats = .{},

    pub fn deinit(self: *LocalPool) void {
        self.clear();
        self.map.deinit(self.allocator);
        self.pool.deinit(self.allocator);
        self.dirty.deinit(self.allocator);
    }

    pub fn clear(self: *LocalPool) void {
        for (self.pool.items) |entry| {
            self.allocator.destroy(entry.bytes);
        }
        self.pool.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
        self.dirty.clearRetainingCapacity();
        self.needs_full = false;
        self.has_last_dirty = false;
        self.stats_data.cached_pages = 0;
        self.stats_data.dirty_pages = 0;
    }

    pub fn onWrite(self: *LocalPool, base: u32, offset: u64, len: usize, reader: PageReader) !void {
        if (self.restoring or self.needs_full or len == 0) return;
        const end = std.math.add(u64, offset, @as(u64, len) - 1) catch {
            self.needs_full = true;
            return;
        };
        const first_u64 = offset >> page_shift;
        const last_u64 = end >> page_shift;
        if (last_u64 > std.math.maxInt(u32)) {
            self.needs_full = true;
            return;
        }
        var p: u32 = @intCast(first_u64);
        const last: u32 = @intCast(last_u64);
        if (p == last and self.isLastDirty(base, p)) return;
        while (true) {
            try self.markPage(base, p, reader);
            if (p == last or self.needs_full) break;
            p += 1;
        }
    }

    inline fn isLastDirty(self: *const LocalPool, base: u32, page_index: u32) bool {
        return self.has_last_dirty and self.last_dirty_base == base and self.last_dirty_page == page_index;
    }

    inline fn rememberDirty(self: *LocalPool, base: u32, page_index: u32) void {
        self.has_last_dirty = true;
        self.last_dirty_base = base;
        self.last_dirty_page = page_index;
    }

    fn markPage(self: *LocalPool, base: u32, page_index: u32, reader: PageReader) !void {
        if (self.restoring or self.needs_full) return;
        if (self.isLastDirty(base, page_index)) return;
        const key: PageKey = .{ .base = base, .page_index = page_index };
        if (self.map.get(key)) |idx| {
            if (!self.pool.items[idx].dirty) {
                self.pool.items[idx].dirty = true;
                try self.dirty.append(self.allocator, idx);
                self.stats_data.dirty_pages = self.dirty.items.len;
            }
            self.rememberDirty(base, page_index);
            return;
        }
        const buf = try self.allocator.create(Page);
        errdefer self.allocator.destroy(buf);
        if (!reader.readFn(reader.context, base, @as(u64, page_index) << page_shift, buf)) {
            self.allocator.destroy(buf);
            self.needs_full = true;
            return;
        }
        const idx = self.pool.items.len;
        try self.pool.ensureUnusedCapacity(self.allocator, 1);
        try self.dirty.ensureUnusedCapacity(self.allocator, 1);
        try self.map.put(self.allocator, key, idx);
        self.pool.appendAssumeCapacity(.{ .key = key, .dirty = true, .bytes = buf });
        self.dirty.appendAssumeCapacity(idx);
        self.rememberDirty(base, page_index);
        self.stats_data.cached_pages = self.pool.items.len;
        self.stats_data.dirty_pages = self.dirty.items.len;
    }

    pub fn restoreDirty(self: *LocalPool, writer: PageWriter) !usize {
        if (self.needs_full) return error.NeedsFullRestore;
        self.has_last_dirty = false;
        self.restoring = true;
        defer self.restoring = false;
        const count = self.dirty.items.len;
        for (self.dirty.items) |idx| {
            const entry = &self.pool.items[idx];
            const off = @as(u64, entry.key.page_index) << page_shift;
            writer.writeFn(writer.context, entry.key.base, off, entry.bytes) catch |err| {
                self.needs_full = true;
                return err;
            };
            entry.dirty = false;
        }
        self.dirty.clearRetainingCapacity();
        self.stats_data.dirty_pages = 0;
        self.stats_data.restores += 1;
        self.stats_data.pages_restored += count;
        return count;
    }

    pub fn finishFull(self: *LocalPool) void {
        for (self.dirty.items) |idx| {
            self.pool.items[idx].dirty = false;
        }
        self.dirty.clearRetainingCapacity();
        self.needs_full = false;
        self.has_last_dirty = false;
        self.stats_data.dirty_pages = 0;
        self.stats_data.full_fallbacks += 1;
        self.stats_data.restores += 1;
    }
};

test "LocalPool.onWrite stops iterating once needs_full is set" {
    const Counter = struct {
        calls: usize = 0,
        fn read(ctx: *anyopaque, _: u32, _: u64, _: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return false;
        }
    };
    var counter: Counter = .{};
    var pool: LocalPool = .{ .allocator = std.testing.allocator };
    defer pool.deinit();
    try pool.onWrite(0x2000_0000, 0, page_size * 16, .{ .context = &counter, .readFn = Counter.read });
    try std.testing.expect(pool.needs_full);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
}
