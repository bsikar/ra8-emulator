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
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const Harness = @import("../harness/harness.zig").Harness;
const memmap = @import("ra8_chip").core.memmap;
const mpu_fault = @import("ra8_chip").periph.mpu.fault;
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

const CpuFastState = struct {
    regs: @FieldType(cpu_mod.Cpu, "regs"),
    fp: @FieldType(cpu_mod.Cpu, "fp"),
    active: @FieldType(cpu_mod.Cpu, "active"),
    banked: @FieldType(cpu_mod.Cpu, "banked"),
    vtor: u32,
    retired: u64,
    slots: u64,
    sync_entries: u64,
    booted: bool,
    idle_cycles: u64,
    raised: @FieldType(cpu_mod.Cpu, "raised"),
    exclusive: ?u32,
    entering_non_secure: bool,
    secure_faults: u32,
    event: bool,
    waiting: @FieldType(cpu_mod.Cpu, "waiting"),
    mpu_latch: mpu_fault.Latch,
    scb_cfsr: u32,
    scb_hfsr: u32,
    scb_mmfar: u32,
    scb_bfar: u32,
    scb_sfsr: u32,
    scb_sfar: u32,
};

const scb_sfsr: u32 = 0xE000_EDE4;
const scb_sfar: u32 = 0xE000_EDE8;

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
    full_periph_restore: bool = false,
    non_mem_blob: []u8 = &.{},
    full_blob: []u8 = &.{},
    fast_cpu: CpuFastState = undefined,
    fast_cpu1: ?CpuFastState = null,
    saved_bus_miss: u32 = 0,
    saved_bus_tally: bus_fault.Tally = .{},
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

        self.fast_cpu = captureFastCpu(self.harness.primaryCpu(), store, board.guard.latch);
        self.fast_cpu1 = if (self.secondPair()) |pair|
            captureFastCpu(&pair.core.cpu, &pair.store.?, pair.second.guard.latch)
        else
            null;
        self.saved_bus_miss = state.bus_miss;
        self.saved_bus_tally = state.bus_tally;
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

        if (self.full_periph_restore) {
            try state.files.readParts(self.non_mem_blob, .{ .memory = false });
            try self.block_undo.finishFullRestore(&state.board);
        } else {
            try restoreFastCpu(self.harness.primaryCpu(), store, &state.board.guard.latch, self.fast_cpu);
            if (self.secondPair()) |pair| if (self.fast_cpu1) |saved1| {
                try restoreFastCpu(&pair.core.cpu, &pair.store.?, &pair.second.guard.latch, saved1);
            };
            try self.block_undo.rollbackFast(&state.board, self.non_mem_blob);
            try self.attachment_guard.restoreIfChanged(state, self.non_mem_blob);
            undo.resetCoreAccelerators(state);
        }
        return restored_cpu0 + restored_cpu1;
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

fn captureFastCpu(cpu: *const cpu_mod.Cpu, store: *const Store, latch: mpu_fault.Latch) CpuFastState {
    return .{
        .regs = cpu.regs,
        .fp = cpu.fp,
        .active = cpu.active,
        .banked = cpu.banked,
        .vtor = cpu.vtor,
        .retired = cpu.retired,
        .slots = cpu.slots,
        .sync_entries = cpu.sync_entries,
        .booted = cpu.booted,
        .idle_cycles = cpu.idle_cycles,
        .raised = cpu.raised,
        .exclusive = cpu.exclusive,
        .entering_non_secure = cpu.entering_non_secure,
        .secure_faults = cpu.secure_faults,
        .event = cpu.event,
        .waiting = cpu.waiting,
        .mpu_latch = latch,
        .scb_cfsr = readWord(store, memmap.scb.cfsr),
        .scb_hfsr = readWord(store, memmap.scb.hfsr),
        .scb_mmfar = readWord(store, memmap.scb.mmfar),
        .scb_bfar = readWord(store, memmap.scb.bfar),
        .scb_sfsr = readWord(store, scb_sfsr),
        .scb_sfar = readWord(store, scb_sfar),
    };
}

fn restoreFastCpu(cpu: *cpu_mod.Cpu, store: *Store, latch: *mpu_fault.Latch, saved: CpuFastState) !void {
    cpu.regs = saved.regs;
    cpu.fp = saved.fp;
    cpu.active = saved.active;
    cpu.banked = saved.banked;
    cpu.vtor = saved.vtor;
    cpu.retired = saved.retired;
    cpu.slots = saved.slots;
    cpu.sync_entries = saved.sync_entries;
    cpu.booted = saved.booted;
    cpu.idle_cycles = saved.idle_cycles;
    cpu.raised = saved.raised;
    cpu.exclusive = saved.exclusive;
    cpu.entering_non_secure = saved.entering_non_secure;
    cpu.secure_faults = saved.secure_faults;
    cpu.event = saved.event;
    cpu.waiting = saved.waiting;
    latch.* = saved.mpu_latch;
    try writeWord(store, memmap.scb.cfsr, saved.scb_cfsr);
    try writeWord(store, memmap.scb.hfsr, saved.scb_hfsr);
    try writeWord(store, memmap.scb.mmfar, saved.scb_mmfar);
    try writeWord(store, memmap.scb.bfar, saved.scb_bfar);
    try writeWord(store, scb_sfsr, saved.scb_sfsr);
    try writeWord(store, scb_sfar, saved.scb_sfar);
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
    try store.restorePage(addr, &buf);
}

test {
    _ = undo;
}
