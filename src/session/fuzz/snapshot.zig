//! Dirty-page copy-on-write guest snapshot manager for deterministic fuzzing
//! resets and speculative shadow execution (RA8EMU-1436, RA8EMU-1505).
//!
//! Hardens five determinism invariants across CoW snapshot/restore:
//! 1. Full non-memory state round-trip (peripherals, timers, scheduler, NVIC,
//!    MPU, SAU, bus fault scratch/tally) via `session_state.Files`.
//! 2. Dual-core (`cpu1`) register, SCB, guard, and private/shared store CoW.
//! 3. Block-device (SD/SDHI/NOR/MRAM) written-block CoW journal rollback.
//! 4. `Faults` and `Plugs` attachment teardown back to checkpoint topology.
//! 5. Decode and formed-block cache invalidation for every dirtied exec page.
const std = @import("std");

const bus_fault = @import("ra8_chip").periph.bus_fault;
const fast_cpu_mod = @import("snapshot_cpu.zig");
const Harness = @import("../harness/harness.zig").Harness;
const observer_mod = @import("ra8_chip").core.cpu.memory.observer;
const Pair = @import("ra8_chip").core.second.core.zig.run.Driver;
const State = @import("../harness/state.zig").State;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const undo = @import("snapshot_undo.zig");

pub const page_size = undo.page_size;
pub const Page = undo.Page;
pub const PageReader = undo.PageReader;
pub const PageWriter = undo.PageWriter;
pub const Stats = undo.Stats;

/// Optional external CoW page backend (wired to `ra8_snapshot.cow.CowSnapshot`
/// by host/CLI/RPC callers that import both `ra8_snapshot` and `ra8_session`).
pub const CowBackend = struct {
    context: *anyopaque,
    onWriteFn: *const fn (ctx: *anyopaque, base: u32, offset: u64, len: usize, reader: PageReader) anyerror!void,
    markBarrierFn: *const fn (ctx: *anyopaque) void,
    restoreDirtyFn: *const fn (ctx: *anyopaque, writer: PageWriter) anyerror!usize,
    finishFullRestoreFn: *const fn (ctx: *anyopaque) void,
    clearCacheFn: *const fn (ctx: *anyopaque) void,
    statsFn: *const fn (ctx: *anyopaque) Stats,
};

const CpuFastState = fast_cpu_mod.CpuFastState;

const RestoreCtx = struct {
    state: *State,
    store: *Store,
};

/// Live guest snapshot wired to a Harness for deterministic sub-ms CoW resets.
/// Heap-stable once `capture` is called (observers store pointers to `self`).
pub const GuestSnapshot = struct {
    allocator: std.mem.Allocator,
    harness: *Harness,
    backend: ?CowBackend = null,
    local: undo.LocalPool,
    local_cpu1: undo.LocalPool,
    block_undo: undo.BlockUndo,
    attachment_guard: undo.AttachmentGuard = .{},
    /// When false (fast CoW mode), non-memory peripheral restore is skipped only
    /// when zero peripheral MMIO writes occurred and no `CustomPart` is mounted.
    /// Any peripheral write or mounted `CustomPart` automatically escalates to a
    /// non-memory peripheral restore so timer/UART/DMA/NVIC state never leaks.
    full_periph_restore: bool = false,
    non_mem_blob: []u8 = &.{},
    full_blob: []u8 = &.{},
    fast_cpu: CpuFastState = undefined,
    fast_cpu1: ?CpuFastState = null,
    saved_bus_miss: u32 = 0,
    saved_bus_tally: bus_fault.Tally = .{},
    saved_periph_writes: u64 = 0,
    periph_drift_restores: u64 = 0,
    restoring: bool = false,
    observer: observer_mod.Observer = undefined,
    cpu1_observer: observer_mod.Observer = undefined,
    captured: bool = false,

    const observer_vtable: observer_mod.Observer.VTable = .{
        .bytes = onStoreBytes,
        .barrier = onStoreBarrier,
    };

    const cpu1_observer_vtable: observer_mod.Observer.VTable = .{
        .bytes = onCpu1StoreBytes,
        .barrier = onCpu1StoreBarrier,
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
            .local_cpu1 = .{ .allocator = allocator },
            .block_undo = undo.BlockUndo.init(allocator),
            .full_periph_restore = full_periph_restore,
        };
    }

    pub fn deinit(self: *GuestSnapshot) void {
        self.detachObservers();
        self.block_undo.deinit(self.harness.board());
        self.local.deinit();
        self.local_cpu1.deinit();
        if (self.non_mem_blob.len > 0) self.allocator.free(self.non_mem_blob);
        if (self.full_blob.len > 0) self.allocator.free(self.full_blob);
        self.* = undefined;
    }

    /// Capture the golden snapshot at the current execution point and arm CoW tracking.
    pub fn capture(self: *GuestSnapshot) !void {
        const state = self.harness.state;
        const store = self.harness.session().store() orelse return error.NoStore;
        const board = self.harness.board();

        if (self.backend) |b| b.clearCacheFn(b.context) else self.local.clear();
        self.local_cpu1.clear();

        self.fast_cpu = fast_cpu_mod.capture(self.harness.primaryCpu(), store, board.guard.latch);
        self.fast_cpu1 = if (self.secondPair()) |pair|
            fast_cpu_mod.capture(&pair.core.cpu, &pair.store.?, pair.second.guard.latch)
        else
            null;
        self.saved_bus_miss = state.bus_miss;
        self.saved_bus_tally = state.bus_tally;
        self.saved_periph_writes = board.bus.counters.writes;
        self.attachment_guard.capture(board, &state.plugs, &state.faults);

        var non_mem = std.Io.Writer.Allocating.init(self.allocator);
        defer non_mem.deinit();
        try state.files.writeParts(&non_mem.writer, .{ .memory = false });
        const non_mem_copy = try self.allocator.dupe(u8, non_mem.written());
        errdefer self.allocator.free(non_mem_copy);

        var full = std.Io.Writer.Allocating.init(self.allocator);
        defer full.deinit();
        try state.files.writeTo(&full.writer);
        const full_copy = try self.allocator.dupe(u8, full.written());

        if (self.non_mem_blob.len > 0) self.allocator.free(self.non_mem_blob);
        if (self.full_blob.len > 0) self.allocator.free(self.full_blob);
        self.non_mem_blob = non_mem_copy;
        self.full_blob = full_copy;

        try self.block_undo.capture(board);
        self.attachObservers(store);
        self.captured = true;
    }

    /// Restore the guest to the captured golden snapshot via CoW dirty pages.
    pub fn restore(self: *GuestSnapshot) !usize {
        if (!self.captured) return error.NotCaptured;
        const state = self.harness.state;
        const store = self.harness.session().store() orelse return error.NoStore;
        self.restoring = true;
        defer {
            self.restoring = false;
            self.attachObservers(store);
        }

        const restored_cpu0 = self.restoreCpu0Pages(state, store) catch |err| switch (err) {
            error.NeedsFullRestore => return self.performFullRestore(state),
            else => return err,
        };
        const restored_cpu1 = self.restoreCpu1Pages(state) catch |err| switch (err) {
            error.NeedsFullRestore => return self.performFullRestore(state),
            else => return err,
        };

        state.bus_miss = self.saved_bus_miss;
        state.bus_tally = self.saved_bus_tally;

        try self.restoreNonMemory(state, store);
        return restored_cpu0 + restored_cpu1;
    }

    fn restoreNonMemory(self: *GuestSnapshot, state: *State, store: *Store) !void {
        const periph_mutated = state.board.bus.counters.writes != self.saved_periph_writes or
            state.board.custom_part != null;
        if (self.full_periph_restore or periph_mutated) {
            if (!self.full_periph_restore) self.periph_drift_restores +|= 1;
            try state.files.readParts(self.non_mem_blob, .{ .memory = false });
            try self.block_undo.finishFullRestore(&state.board);
            return;
        }
        try fast_cpu_mod.restore(self.harness.primaryCpu(), store, &state.board.guard.latch, self.fast_cpu);
        if (self.secondPair()) |pair| if (self.fast_cpu1) |saved1| {
            try fast_cpu_mod.restore(&pair.core.cpu, &pair.store.?, &pair.second.guard.latch, saved1);
        };
        try self.block_undo.rollbackFast(&state.board, self.non_mem_blob);
        try self.attachment_guard.restoreIfChanged(state, self.non_mem_blob);
        undo.resetCoreAccelerators(state);
    }

    /// Number of fast-mode restores that escalated to full peripheral restore
    /// after detecting stateful peripheral MMIO writes or a mounted CustomPart.
    pub fn periphDriftRestores(self: *const GuestSnapshot) u64 {
        return self.periph_drift_restores;
    }

    pub fn stats(self: *const GuestSnapshot) Stats {
        var s = if (self.backend) |b| b.statsFn(b.context) else self.local.stats_data;
        s.cached_pages += self.local_cpu1.stats_data.cached_pages;
        s.dirty_pages += self.local_cpu1.stats_data.dirty_pages;
        s.pages_restored += self.local_cpu1.stats_data.pages_restored;
        return s;
    }

    fn secondPair(self: *const GuestSnapshot) ?*Pair {
        const pair = self.harness.state.files.pair orelse return null;
        if (pair.store == null) return null;
        return pair;
    }

    fn attachObservers(self: *GuestSnapshot, store: *Store) void {
        self.observer = .{ .ctx = self, .vtable = &observer_vtable };
        store.observer = &self.observer;
        if (self.secondPair()) |pair| {
            self.cpu1_observer = .{ .ctx = self, .vtable = &cpu1_observer_vtable };
            pair.store.?.observer = &self.cpu1_observer;
        }
        self.block_undo.attach(self.harness.board());
    }

    fn detachObservers(self: *GuestSnapshot) void {
        if (self.harness.session().store()) |store| {
            if (store.observer == &self.observer) store.observer = null;
        }
        if (self.secondPair()) |pair| {
            if (pair.store.?.observer == &self.cpu1_observer) pair.store.?.observer = null;
        }
    }

    fn restoreCpu0Pages(self: *GuestSnapshot, state: *State, store: *Store) !usize {
        var ctx: RestoreCtx = .{ .state = state, .store = store };
        const writer: PageWriter = .{ .context = &ctx, .writeFn = writeStorePage };
        return if (self.backend) |b|
            b.restoreDirtyFn(b.context, writer)
        else
            self.local.restoreDirty(writer);
    }

    fn restoreCpu1Pages(self: *GuestSnapshot, state: *State) !usize {
        const pair = self.secondPair() orelse return 0;
        var ctx: RestoreCtx = .{ .state = state, .store = &pair.store.? };
        const writer: PageWriter = .{ .context = &ctx, .writeFn = writeStorePage };
        return self.local_cpu1.restoreDirty(writer);
    }

    fn performFullRestore(self: *GuestSnapshot, state: *State) !usize {
        try state.files.readFrom(self.full_blob);
        state.bus_miss = self.saved_bus_miss;
        state.bus_tally = self.saved_bus_tally;
        if (self.backend) |b| b.finishFullRestoreFn(b.context) else self.local.finishFull();
        self.local_cpu1.finishFull();
        try self.block_undo.finishFullRestore(&state.board);
        return 0;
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

    fn onCpu1StoreBytes(ctx: *anyopaque, write: observer_mod.Write) void {
        const self: *GuestSnapshot = @ptrCast(@alignCast(ctx));
        if (self.restoring or write.pre.len == 0) return;
        const pair = self.secondPair() orelse return;
        const cpu1_store = &pair.store.?;
        if (!cpu1_store.ownsBase(write.base)) {
            onStoreBytes(ctx, write);
            return;
        }
        const reader: PageReader = .{ .context = cpu1_store, .readFn = readStorePage };
        self.local_cpu1.onWrite(write.base, write.offset, write.pre.len, reader) catch {
            self.local_cpu1.needs_full = true;
        };
    }

    fn onCpu1StoreBarrier(ctx: *anyopaque, _: observer_mod.Barrier) void {
        const self: *GuestSnapshot = @ptrCast(@alignCast(ctx));
        if (self.restoring) return;
        self.local_cpu1.needs_full = true;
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
    const restore_ctx: *RestoreCtx = @ptrCast(@alignCast(ctx));
    const addr = std.math.add(u64, base, offset) catch return error.OutOfBounds;
    if (addr > std.math.maxInt(u32)) return error.OutOfBounds;
    const addr32: u32 = @intCast(addr);
    try restore_ctx.store.restorePage(addr32, bytes);
    undo.invalidateExecRange(restore_ctx.state, addr32, bytes.len);
}

test {
    _ = undo;
}
