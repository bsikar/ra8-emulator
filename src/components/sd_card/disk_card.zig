//! Sparse positional-I/O SDHC/SDXC bus card (`ra8.components.sd_card.disk_card`,
//! RA8EMU-1607).
//!
//! Strictly obeys `AGENTS.md` layering: declares a byte-range `Backing` vtable
//! without importing `ra8_host` or opening OS files directly. Callers in
//! `ra8_host` / CLI / `ra8_web` supply a `PositionalDisk` via `backingFrom`.
const std = @import("std");

const sd_bus = @import("bus/card.zig");
const sd_image = @import("image.zig");
const sd_line = @import("ra8_chip").periph.sdhi.line;

pub const block_bytes: usize = sd_image.geometry.block_bytes;
pub const max_disk_file_bytes: u64 = 4_000_000_000;
pub const max_ram_file_bytes: usize = 32 * 1024 * 1024;

pub const BackingError = error{
    IoFailed,
    ReadOnly,
    OutOfRange,
};

pub const OpenError = error{
    BadImageSize,
    ReadOnlyBacking,
    OutOfMemory,
};

/// Byte-range storage backing supplied by the host application layer.
pub const Backing = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        sizeBytesFn: *const fn (ctx: *const anyopaque) u64,
        readAtFn: *const fn (ctx: *anyopaque, offset: u64, out: []u8) BackingError!usize,
        writeAtFn: ?*const fn (ctx: *anyopaque, offset: u64, data: []const u8) BackingError!void = null,
        syncFn: ?*const fn (ctx: *anyopaque) BackingError!void = null,
        closeFn: ?*const fn (ctx: *anyopaque) void = null,
    };

    pub fn sizeBytes(self: Backing) u64 {
        return self.vtable.sizeBytesFn(self.ctx);
    }

    pub fn readAt(self: Backing, offset: u64, out: []u8) BackingError!usize {
        return self.vtable.readAtFn(self.ctx, offset, out);
    }

    pub fn writeAt(self: Backing, offset: u64, data: []const u8) BackingError!void {
        const f = self.vtable.writeAtFn orelse return BackingError.ReadOnly;
        return f(self.ctx, offset, data);
    }

    pub fn sync(self: Backing) BackingError!void {
        const f = self.vtable.syncFn orelse return;
        return f(self.ctx);
    }

    pub fn close(self: Backing) void {
        if (self.vtable.closeFn) |f| f(self.ctx);
    }
};

/// Wrap any concrete pointer `*T` implementing `sizeBytes`, `readAt`, and
/// optional `writeAt`, `sync`, `close` into a `Backing` vtable.
pub fn backingFrom(comptime T: type, ptr: *T) Backing {
    const Adapter = struct {
        pub fn sizeBytes(ctx: *const anyopaque) u64 {
            const self: *const T = @ptrCast(@alignCast(ctx));
            return self.sizeBytes();
        }
        pub fn readAt(ctx: *anyopaque, offset: u64, out: []u8) BackingError!usize {
            const self: *T = @ptrCast(@alignCast(ctx));
            return self.readAt(offset, out) catch |err| mapError(err);
        }
        pub fn writeAt(ctx: *anyopaque, offset: u64, data: []const u8) BackingError!void {
            const self: *T = @ptrCast(@alignCast(ctx));
            return self.writeAt(offset, data) catch |err| mapError(err);
        }
        pub fn sync(ctx: *anyopaque) BackingError!void {
            const self: *T = @ptrCast(@alignCast(ctx));
            return self.sync() catch |err| mapError(err);
        }
        pub fn close(ctx: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(ctx));
            self.close();
        }
        fn mapError(err: anytype) BackingError {
            return switch (err) {
                error.ReadOnly => BackingError.ReadOnly,
                error.OutOfRange => BackingError.OutOfRange,
                else => BackingError.IoFailed,
            };
        }
        const vtable: Backing.VTable = .{
            .sizeBytesFn = sizeBytes,
            .readAtFn = readAt,
            .writeAtFn = if (@hasDecl(T, "writeAt")) writeAt else null,
            .syncFn = if (@hasDecl(T, "sync")) sync else null,
            .closeFn = if (@hasDecl(T, "close")) close else null,
        };
    };
    return .{ .ctx = ptr, .vtable = &Adapter.vtable };
}

/// Sparse positional-I/O SDHC/SDXC bus card implementing `sdhi.line.Line`.
/// When `writable` is false, writes stay in an in-memory sparse overlay map
/// leaving the backing untouched.
pub const DiskCard = struct {
    allocator: std.mem.Allocator,
    backing: Backing,
    writable: bool,
    capacity_blocks: u32,
    state: sd_bus.State = .idle,
    past_end: u32 = 0,
    held_writes: u32 = 0,
    overlay: std.AutoHashMap(u32, *sd_image.Block),

    /// Attach a `DiskCard` to `backing`. On failure, `backing` is NOT closed
    /// (caller retains ownership until `init` succeeds).
    pub fn init(allocator: std.mem.Allocator, backing: Backing, writable: bool) OpenError!*DiskCard {
        if (writable and backing.vtable.writeAtFn == null) return OpenError.ReadOnlyBacking;
        const cap_blocks = try validateCapacity(backing.sizeBytes());
        const self = try allocator.create(DiskCard);
        self.* = .{
            .allocator = allocator,
            .backing = backing,
            .writable = writable,
            .capacity_blocks = cap_blocks,
            .overlay = std.AutoHashMap(u32, *sd_image.Block).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *DiskCard) void {
        if (self.writable) self.sync();
        self.clearOverlay();
        self.overlay.deinit();
        self.backing.close();
        self.allocator.destroy(self);
    }

    pub fn capacity(self: *const DiskCard) u32 {
        return self.capacity_blocks;
    }

    pub fn capacityBytes(self: *const DiskCard) u64 {
        return @as(u64, self.capacity_blocks) * block_bytes;
    }

    pub fn maxUploadBytes(self: *const DiskCard) u64 {
        return if (self.writable) @min(max_disk_file_bytes, self.capacityBytes()) else max_ram_file_bytes;
    }

    pub fn resetBusState(self: *DiskCard) void {
        self.state = .idle;
        self.past_end = 0;
    }

    pub fn sync(self: *DiskCard) void {
        if (self.writable) {
            self.backing.sync() catch |err| std.log.warn("disk_card sync failed: {s}", .{@errorName(err)});
        }
    }

    pub fn line(self: *DiskCard) sd_line.Line {
        return .{ .context = self, .vtable = &line_vtable };
    }

    pub fn readBlock(self: *DiskCard, lba: u32, out: *sd_image.Block) bool {
        @memset(out, 0);
        if (lba >= self.capacity_blocks) {
            self.past_end +|= 1;
            return false;
        }
        if (self.overlay.get(lba)) |stored| {
            out.* = stored.*;
            return true;
        }
        const got = self.backing.readAt(@as(u64, lba) * block_bytes, out) catch return false;
        if (got < block_bytes) @memset(out[got..], 0);
        return true;
    }

    pub fn writeBlock(self: *DiskCard, lba: u32, data: *const sd_image.Block) bool {
        return self.writeSpan(lba, data);
    }

    pub fn writeSpan(self: *DiskCard, start_lba: u32, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if ((bytes.len % block_bytes) != 0) return false;
        const n_blocks: u64 = bytes.len / block_bytes;
        if (@as(u64, start_lba) + n_blocks > self.capacity_blocks) {
            self.past_end +|= 1;
            return false;
        }
        if (self.writable) {
            self.backing.writeAt(@as(u64, start_lba) * block_bytes, bytes) catch return false;
            self.held_writes +|= @intCast(@min(n_blocks, std.math.maxInt(u32)));
            return true;
        }
        return self.writeOverlaySpan(start_lba, bytes, @intCast(n_blocks));
    }

    fn writeOverlaySpan(self: *DiskCard, start_lba: u32, bytes: []const u8, n_blocks: usize) bool {
        for (0..n_blocks) |i| {
            const lba = start_lba + @as(u32, @intCast(i));
            const src: *const sd_image.Block = @ptrCast(bytes[i * block_bytes ..][0..block_bytes]);
            if (!self.putOverlay(lba, src)) return false;
        }
        return true;
    }

    fn putOverlay(self: *DiskCard, lba: u32, src: *const sd_image.Block) bool {
        const entry = self.overlay.getOrPut(lba) catch return false;
        if (!entry.found_existing) {
            entry.value_ptr.* = self.allocator.create(sd_image.Block) catch {
                _ = self.overlay.remove(lba);
                return false;
            };
        }
        entry.value_ptr.*.* = src.*;
        return true;
    }

    fn clearOverlay(self: *DiskCard) void {
        var it = self.overlay.valueIterator();
        while (it.next()) |blk| {
            self.allocator.destroy(blk.*);
        }
        self.overlay.clearRetainingCapacity();
    }

    fn vHeld(ctx: *const anyopaque) u32 {
        const s: *const DiskCard = @ptrCast(@alignCast(ctx));
        return if (s.writable) s.held_writes else @intCast(s.overlay.count());
    }

    fn vCanTransfer(ctx: *const anyopaque) bool {
        return @as(*const DiskCard, @ptrCast(@alignCast(ctx))).state == .tran;
    }

    fn vRead(ctx: *anyopaque, lba: u32, out: *sd_line.Block) bool {
        return @as(*DiskCard, @ptrCast(@alignCast(ctx))).readBlock(lba, out);
    }

    fn vWrite(ctx: *anyopaque, lba: u32, data: *const sd_line.Block) bool {
        return @as(*DiskCard, @ptrCast(@alignCast(ctx))).writeSpan(lba, data);
    }

    fn vGoIdle(ctx: *anyopaque) void {
        @as(*DiskCard, @ptrCast(@alignCast(ctx))).state = .idle;
    }

    fn vPowerUp(ctx: *anyopaque) void {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state == .idle) s.state = .ready;
    }

    fn vPublishCid(ctx: *anyopaque) bool {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state != .ready) return false;
        s.state = .ident;
        return true;
    }

    fn vTakeAddress(ctx: *anyopaque) bool {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state != .ident) return false;
        s.state = .stby;
        return true;
    }

    fn vSelect(ctx: *anyopaque, rca: u16) void {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state == .stby or s.state == .tran) {
            const want: u16 = @intCast(sd_line.response.rca_value >> 16);
            s.state = if (rca == want) .tran else .stby;
        }
    }

    fn vCsd(ctx: *const anyopaque) [4]u32 {
        const unit = sd_image.geometry.csize_unit;
        const cap = @max(@as(*const DiskCard, @ptrCast(@alignCast(ctx))).capacity_blocks, unit);
        const c_size = (cap / unit) - 1;
        return .{ 0, (c_size & 0xFFFF) << 16, (c_size >> 16) & 0x3F, sd_line.response.csd_v2 };
    }

    const line_vtable: sd_line.Line.VTable = .{
        .heldFn = vHeld,
        .canTransferFn = vCanTransfer,
        .readFn = vRead,
        .writeFn = vWrite,
        .goIdleFn = vGoIdle,
        .powerUpFn = vPowerUp,
        .publishCidFn = vPublishCid,
        .takeAddressFn = vTakeAddress,
        .selectFn = vSelect,
        .csdFn = vCsd,
    };
};

fn validateCapacity(size_bytes: u64) OpenError!u32 {
    const unit = sd_image.geometry.csize_unit;
    if (size_bytes < @as(u64, unit) * block_bytes or (size_bytes % block_bytes) != 0) {
        return OpenError.BadImageSize;
    }
    const raw_blocks = size_bytes / block_bytes;
    if (raw_blocks > std.math.maxInt(u32)) return OpenError.BadImageSize;
    const cap_blocks: u32 = (@as(u32, @intCast(raw_blocks)) / unit) * unit;
    if (cap_blocks == 0) return OpenError.BadImageSize;
    return cap_blocks;
}

test "DiskCard supports 8 GiB sparse addressing, SDHI state machine, and RO overlay isolation" {
    const gpa = std.testing.allocator;
    const eight_gib: u64 = 8 * 1024 * 1024 * 1024;
    var backing = SparseMemBacking.init(gpa, eight_gib);
    const dc = try DiskCard.init(gpa, backingFrom(SparseMemBacking, &backing), true);
    defer dc.deinit();

    try std.testing.expectEqual(eight_gib, dc.capacityBytes());
    try std.testing.expectEqual(max_disk_file_bytes, dc.maxUploadBytes());

    const high_lba: u32 = dc.capacity() - 1;
    var blk: sd_image.Block = @splat(0x5C);
    try std.testing.expect(dc.writeBlock(high_lba, &blk));
    try std.testing.expect(!dc.writeBlock(dc.capacity(), &blk));
    try std.testing.expectEqual(@as(u32, 1), dc.past_end);

    var out: sd_image.Block = @splat(0);
    try std.testing.expect(dc.readBlock(high_lba, &out));
    try std.testing.expectEqualSlices(u8, &blk, &out);

    const sd = dc.line();
    sd.goIdle();
    sd.powerUp();
    try std.testing.expect(sd.publishCid());
    try std.testing.expect(sd.takeAddress());
    sd.select(@intCast(sd_line.response.rca_value >> 16));
    try std.testing.expect(sd.canTransfer());
}

test "DiskCard read-only overlay isolates writes from backing" {
    const gpa = std.testing.allocator;
    var backing = SparseMemBacking.init(gpa, 4 * 1024 * 1024);
    const dc = try DiskCard.init(gpa, backingFrom(SparseMemBacking, &backing), false);
    defer dc.deinit();

    const data: sd_image.Block = @splat(0xA7);
    try std.testing.expect(dc.writeBlock(5, &data));
    try std.testing.expectEqual(@as(u32, 1), dc.line().held());
    try std.testing.expectEqual(@as(usize, 0), backing.sectors.count());

    var read_back: sd_image.Block = @splat(0);
    try std.testing.expect(dc.readBlock(5, &read_back));
    try std.testing.expectEqualSlices(u8, &data, &read_back);
}

const SparseMemBacking = struct {
    allocator: std.mem.Allocator,
    total_bytes: u64,
    sectors: std.AutoHashMap(u64, *sd_image.Block),
    synced: u32 = 0,

    fn init(allocator: std.mem.Allocator, total_bytes: u64) SparseMemBacking {
        return .{
            .allocator = allocator,
            .total_bytes = total_bytes,
            .sectors = std.AutoHashMap(u64, *sd_image.Block).init(allocator),
        };
    }

    pub fn sizeBytes(self: *const SparseMemBacking) u64 {
        return self.total_bytes;
    }

    pub fn readAt(self: *SparseMemBacking, offset: u64, out: []u8) BackingError!usize {
        if (offset >= self.total_bytes) return BackingError.OutOfRange;
        @memset(out, 0);
        if ((offset % block_bytes) == 0 and out.len == block_bytes) {
            if (self.sectors.get(offset / block_bytes)) |blk| {
                @memcpy(out, blk);
            }
        }
        return out.len;
    }

    pub fn writeAt(self: *SparseMemBacking, offset: u64, data: []const u8) BackingError!void {
        if (offset + data.len > self.total_bytes) return BackingError.OutOfRange;
        var pos: usize = 0;
        while (pos + block_bytes <= data.len) : (pos += block_bytes) {
            const lba = (offset + pos) / block_bytes;
            const entry = self.sectors.getOrPut(lba) catch return BackingError.IoFailed;
            if (!entry.found_existing) {
                entry.value_ptr.* = self.allocator.create(sd_image.Block) catch {
                    _ = self.sectors.remove(lba);
                    return BackingError.IoFailed;
                };
            }
            @memcpy(entry.value_ptr.*, data[pos .. pos + block_bytes]);
        }
    }

    pub fn sync(self: *SparseMemBacking) BackingError!void {
        self.synced += 1;
    }

    pub fn close(self: *SparseMemBacking) void {
        var it = self.sectors.valueIterator();
        while (it.next()) |blk| {
            self.allocator.destroy(blk.*);
        }
        self.sectors.deinit();
    }
};
