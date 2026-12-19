//! Dirty-page copy-on-write guest snapshot manager for fuzzing resets
//! (RA8EMU-1436).
//!
//! Subscribes to `Store.observer` so the first write to any 4 KiB page saves
//! its golden pre-image, then restores only the pages dirtied during each
//! iteration. Supports plugging an external CoW backend (such as
//! `ra8_snapshot.cow.CowSnapshot` from CLI/host) or using the built-in local
//! page pool, plus fast CPU/SCB restore or full non-memory peripheral restore.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const Harness = @import("../harness/harness.zig").Harness;
const memmap = @import("ra8_chip").core.memmap;
const mpu_fault = @import("ra8_chip").periph.mpu.fault;
const observer_mod = @import("ra8_chip").core.cpu.memory.observer;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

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

/// Optional external CoW page backend (wired to `ra8_snapshot.cow.CowSnapshot`
/// by host/CLI callers that import both `ra8_snapshot` and `ra8_session`).
pub const CowBackend = struct {
    context: *anyopaque,
    onWriteFn: *const fn (ctx: *anyopaque, base: u32, offset: u64, len: usize, reader: PageReader) anyerror!void,
    markBarrierFn: *const fn (ctx: *anyopaque) void,
    restoreDirtyFn: *const fn (ctx: *anyopaque, writer: PageWriter) anyerror!usize,
    finishFullRestoreFn: *const fn (ctx: *anyopaque) void,
    clearCacheFn: *const fn (ctx: *anyopaque) void,
    statsFn: *const fn (ctx: *anyopaque) Stats,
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

/// Built-in dirty-page pool used when no external `CowBackend` is supplied.
const LocalPool = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(PageKey, usize) = .empty,
    pool: std.ArrayListUnmanaged(PoolEntry) = .empty,
    dirty: std.ArrayListUnmanaged(usize) = .empty,
    needs_full: bool = false,
    restoring: bool = false,
    stats_data: Stats = .{},

    fn deinit(self: *LocalPool) void {
        self.clear();
        self.map.deinit(self.allocator);
        self.pool.deinit(self.allocator);
        self.dirty.deinit(self.allocator);
    }

    fn clear(self: *LocalPool) void {
        for (self.pool.items) |entry| {
            self.allocator.destroy(entry.bytes);
        }
        self.pool.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
        self.dirty.clearRetainingCapacity();
        self.needs_full = false;
        self.stats_data.cached_pages = 0;
        self.stats_data.dirty_pages = 0;
    }

    fn onWrite(self: *LocalPool, base: u32, offset: u64, len: usize, reader: PageReader) !void {
        if (self.restoring or self.needs_full or len == 0) return;
        const end = std.math.add(u64, offset, @as(u64, len) - 1) catch {
            self.needs_full = true;
            return;
        };
        const first: u32 = @intCast(offset >> page_shift);
        const last: u32 = @intCast(end >> page_shift);
        var p = first;
        while (true) {
            try self.markPage(base, p, reader);
            if (p == last) break;
            p += 1;
        }
    }

    fn markPage(self: *LocalPool, base: u32, page_index: u32, reader: PageReader) !void {
        const key: PageKey = .{ .base = base, .page_index = page_index };
        if (self.map.get(key)) |idx| {
            if (!self.pool.items[idx].dirty) {
                self.pool.items[idx].dirty = true;
                try self.dirty.append(self.allocator, idx);
                self.stats_data.dirty_pages = self.dirty.items.len;
            }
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
        self.stats_data.cached_pages = self.pool.items.len;
        self.stats_data.dirty_pages = self.dirty.items.len;
    }

    fn restoreDirty(self: *LocalPool, writer: PageWriter) !usize {
        if (self.needs_full) return error.NeedsFullRestore;
        self.restoring = true;
        defer self.restoring = false;
        const count = self.dirty.items.len;
        for (self.dirty.items) |idx| {
            const entry = &self.pool.items[idx];
            const off = @as(u64, entry.key.page_index) << page_shift;
            try writer.writeFn(writer.context, entry.key.base, off, entry.bytes);
            entry.dirty = false;
        }
        self.dirty.clearRetainingCapacity();
        self.stats_data.dirty_pages = 0;
        self.stats_data.restores += 1;
        self.stats_data.pages_restored += count;
        return count;
    }

    fn finishFull(self: *LocalPool) void {
        for (self.dirty.items) |idx| {
            self.pool.items[idx].dirty = false;
        }
        self.dirty.clearRetainingCapacity();
        self.needs_full = false;
        self.stats_data.dirty_pages = 0;
        self.stats_data.full_fallbacks += 1;
        self.stats_data.restores += 1;
    }
};

const CpuFastState = struct {
    regs: @FieldType(cpu_mod.Cpu, "regs"),
    fp: @FieldType(cpu_mod.Cpu, "fp"),
    active: @FieldType(cpu_mod.Cpu, "active"),
    banked: @FieldType(cpu_mod.Cpu, "banked"),
    vtor: u32,
    retired: u64,
    slots: u64,
    idle_cycles: u64,
    raised: @FieldType(cpu_mod.Cpu, "raised"),
    exclusive: ?u32,
    entering_non_secure: bool,
    secure_faults: u32,
    mpu_latch: mpu_fault.Latch,
    scb_cfsr: u32,
    scb_hfsr: u32,
    scb_mmfar: u32,
    scb_bfar: u32,
};

/// Live guest snapshot wired to a Harness for sub-ms CoW resets.
/// Heap-stable once `attach` is called (observer stores pointer to `self`).
pub const GuestSnapshot = struct {
    allocator: std.mem.Allocator,
    harness: *Harness,
    backend: ?CowBackend = null,
    local: LocalPool,
    full_periph_restore: bool = false,
    non_mem_blob: []u8 = &.{},
    full_blob: []u8 = &.{},
    fast_cpu: CpuFastState = undefined,
    restoring: bool = false,
    observer: observer_mod.Observer = undefined,
    captured: bool = false,

    const observer_vtable: observer_mod.Observer.VTable = .{
        .bytes = onStoreBytes,
        .barrier = onStoreBarrier,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        harness: *Harness,
        backend: ?CowBackend,
        full_periph_restore: bool,
    ) GuestSnapshot {
        return .{
            .allocator = allocator,
            .harness = harness,
            .backend = backend,
            .local = .{ .allocator = allocator },
            .full_periph_restore = full_periph_restore,
        };
    }

    pub fn deinit(self: *GuestSnapshot) void {
        if (self.harness.session().store()) |store| {
            if (store.observer == &self.observer) store.observer = null;
        }
        self.local.deinit();
        if (self.non_mem_blob.len > 0) self.allocator.free(self.non_mem_blob);
        if (self.full_blob.len > 0) self.allocator.free(self.full_blob);
        self.* = undefined;
    }

    /// Capture the golden snapshot at the current execution point and arm CoW tracking.
    pub fn capture(self: *GuestSnapshot) !void {
        const store = self.harness.session().store() orelse return error.NoStore;
        const cpu = self.harness.primaryCpu();
        const board = self.harness.board();

        if (self.backend) |b| b.clearCacheFn(b.context) else self.local.clear();

        self.fast_cpu = captureFastCpu(cpu, store, board);

        var non_mem = std.Io.Writer.Allocating.init(self.allocator);
        defer non_mem.deinit();
        try self.harness.state.files.writeParts(&non_mem.writer, .{ .memory = false });
        const non_mem_copy = try self.allocator.dupe(u8, non_mem.written());
        errdefer self.allocator.free(non_mem_copy);

        var full = std.Io.Writer.Allocating.init(self.allocator);
        defer full.deinit();
        try self.harness.state.files.writeTo(&full.writer);
        const full_copy = try self.allocator.dupe(u8, full.written());

        if (self.non_mem_blob.len > 0) self.allocator.free(self.non_mem_blob);
        if (self.full_blob.len > 0) self.allocator.free(self.full_blob);
        self.non_mem_blob = non_mem_copy;
        self.full_blob = full_copy;

        self.observer = .{ .ctx = self, .vtable = &observer_vtable };
        store.observer = &self.observer;
        self.captured = true;
    }

    /// Restore the guest to the captured golden snapshot via CoW dirty pages.
    pub fn restore(self: *GuestSnapshot) !usize {
        if (!self.captured) return error.NotCaptured;
        const store = self.harness.session().store() orelse return error.NoStore;
        self.restoring = true;
        defer {
            self.restoring = false;
            store.observer = &self.observer;
        }

        const writer: PageWriter = .{ .context = store, .writeFn = writeStorePage };
        const restored_pages = blk: {
            const res = if (self.backend) |b|
                b.restoreDirtyFn(b.context, writer)
            else
                self.local.restoreDirty(writer);
            break :blk res catch |err| switch (err) {
                error.NeedsFullRestore => {
                    try self.harness.state.files.readFrom(self.full_blob);
                    if (self.backend) |b| b.finishFullRestoreFn(b.context) else self.local.finishFull();
                    return 0;
                },
                else => return err,
            };
        };

        if (self.full_periph_restore) {
            try self.harness.state.files.readParts(self.non_mem_blob, .{ .memory = false });
        } else {
            try restoreFastCpu(self.harness.primaryCpu(), store, self.harness.board(), self.fast_cpu);
        }
        return restored_pages;
    }

    pub fn stats(self: *const GuestSnapshot) Stats {
        if (self.backend) |b| return b.statsFn(b.context);
        return self.local.stats_data;
    }

    fn onStoreBytes(ctx: *anyopaque, write: observer_mod.Write) void {
        const self: *GuestSnapshot = @ptrCast(@alignCast(ctx));
        if (self.restoring or write.pre.len == 0) return;
        const store = self.harness.session().store() orelse return;
        const reader: PageReader = .{ .context = store, .readFn = readStorePage };
        const res = if (self.backend) |b|
            b.onWriteFn(b.context, write.base, write.offset, write.pre.len, reader)
        else
            self.local.onWrite(write.base, write.offset, write.pre.len, reader);
        res catch {
            if (self.backend) |b| b.markBarrierFn(b.context) else self.local.needs_full = true;
        };
    }

    fn onStoreBarrier(ctx: *anyopaque, _: observer_mod.Barrier) void {
        const self: *GuestSnapshot = @ptrCast(@alignCast(ctx));
        if (self.restoring) return;
        if (self.backend) |b| b.markBarrierFn(b.context) else self.local.needs_full = true;
    }
};

fn readStorePage(ctx: *anyopaque, base: u32, offset: u64, into: []u8) bool {
    const store: *const Store = @ptrCast(@alignCast(ctx));
    const addr = std.math.add(u64, base, offset) catch return false;
    if (addr > std.math.maxInt(u32)) return false;
    const slice = store.span(@intCast(addr), into.len) orelse return false;
    @memcpy(into, slice);
    return true;
}

fn writeStorePage(ctx: *anyopaque, base: u32, offset: u64, bytes: []const u8) anyerror!void {
    const store: *Store = @ptrCast(@alignCast(ctx));
    const addr = std.math.add(u64, base, offset) catch return error.OutOfBounds;
    if (addr > std.math.maxInt(u32)) return error.OutOfBounds;
    try store.write(.none, @intCast(addr), bytes);
}

fn captureFastCpu(cpu: *const cpu_mod.Cpu, store: *const Store, board: *const Board) CpuFastState {
    return .{
        .regs = cpu.regs,
        .fp = cpu.fp,
        .active = cpu.active,
        .banked = cpu.banked,
        .vtor = cpu.vtor,
        .retired = cpu.retired,
        .slots = cpu.slots,
        .idle_cycles = cpu.idle_cycles,
        .raised = cpu.raised,
        .exclusive = cpu.exclusive,
        .entering_non_secure = cpu.entering_non_secure,
        .secure_faults = cpu.secure_faults,
        .mpu_latch = board.guard.latch,
        .scb_cfsr = readWord(store, memmap.scb.cfsr),
        .scb_hfsr = readWord(store, memmap.scb.hfsr),
        .scb_mmfar = readWord(store, memmap.scb.mmfar),
        .scb_bfar = readWord(store, memmap.scb.bfar),
    };
}

fn restoreFastCpu(cpu: *cpu_mod.Cpu, store: *Store, board: *Board, saved: CpuFastState) !void {
    cpu.regs = saved.regs;
    cpu.fp = saved.fp;
    cpu.active = saved.active;
    cpu.banked = saved.banked;
    cpu.vtor = saved.vtor;
    cpu.retired = saved.retired;
    cpu.slots = saved.slots;
    cpu.idle_cycles = saved.idle_cycles;
    cpu.raised = saved.raised;
    cpu.exclusive = saved.exclusive;
    cpu.entering_non_secure = saved.entering_non_secure;
    cpu.secure_faults = saved.secure_faults;
    board.guard.latch = saved.mpu_latch;
    try writeWord(store, memmap.scb.cfsr, saved.scb_cfsr);
    try writeWord(store, memmap.scb.hfsr, saved.scb_hfsr);
    try writeWord(store, memmap.scb.mmfar, saved.scb_mmfar);
    try writeWord(store, memmap.scb.bfar, saved.scb_bfar);
}

fn readWord(store: *const Store, addr: u32) u32 {
    if (store.span(addr, 4)) |slice| {
        return std.mem.readInt(u32, slice[0..4], .little);
    }
    return 0;
}

fn writeWord(store: *Store, addr: u32, val: u32) !void {
    if (!store.backed(addr, 4)) return;
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, val, .little);
    try store.write(.none, addr, &buf);
}
