//! Deterministic time-travel record/rewind checkpoint hooks for the JIT
//! (RA8EMU-1433).
//!
//! Coordinates JIT execution with time-travel recording and rewind without
//! coupling `src/chip/` to `src/session/` or `src/snapshot/`:
//! - Record mode disables fast-write bypass so every guest store feeds the
//!   architectural `Store.trail()` observer deterministically.
//! - `syncBoundary` produces a canonical checkpoint boundary digest over CPU
//!   registers, FP/MVE state, and retired/slot counters.
//! - `onRewind` invalidates dirty or restored pages/blocks, fast-page TLBs,
//!   and native dispatch slots so replay from any checkpoint is bit-exact.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const engine_mod = @import("engine.zig");
const Stop = @import("../cpu.zig").Stop;

const chip_root = @import("../../../root.zig");

pub const Boundary = struct {
    retired: u64,
    slots: u64,
    pc: u32,
    xpsr: u32,
    digest: u64,
};

const RewindScope = union(enum) {
    /// Full snapshot restore: drop all compiled blocks and fast-page TLBs.
    full,
    /// Incremental dirty-page restore: invalidate only the listed 4 KiB pages.
    pages: []const u32,
    /// Contiguous guest byte range `[start, end)` restored from history trail.
    range: struct { start: u32, end: u32 },
};

pub const Callback = struct {
    ctx: *anyopaque,
    onBoundaryFn: *const fn (ctx: *anyopaque, cpu: *Cpu, boundary: Boundary) bool,

    pub fn notify(self: Callback, cpu: *Cpu, boundary: Boundary) bool {
        return self.onBoundaryFn(self.ctx, cpu, boundary);
    }
};

pub const Bridge = struct {
    engine: *engine_mod.Engine,
    checkpoints_taken: u64 = 0,
    rewinds_handled: u64 = 0,
    record_active: bool = false,

    pub fn init(engine: *engine_mod.Engine) Bridge {
        return .{ .engine = engine };
    }

    /// Enter deterministic recording mode: forces all guest stores through
    /// `cpu.bus.write` so write-trail observers capture every byte identically
    /// to interpreter execution.
    fn beginRecord(self: *Bridge) void {
        self.record_active = true;
        self.engine.setRecording(true);
    }

    /// Leave deterministic recording mode and re-enable fast unguarded writes.
    pub fn endRecord(self: *Bridge) void {
        self.record_active = false;
        self.engine.setRecording(false);
    }

    /// Capture a canonical architectural boundary summary at the current PC.
    pub fn syncBoundary(self: *Bridge, cpu: *const Cpu) Boundary {
        self.checkpoints_taken += 1;
        return .{
            .retired = cpu.retired,
            .slots = cpu.slots,
            .pc = cpu.regs.pc,
            .xpsr = cpu.regs.xpsr,
            .digest = architecturalDigest(cpu),
        };
    }

    /// Notify the JIT after a time-travel rewind or snapshot restore so stale
    /// native blocks and fast-page caches cannot leak pre-rewind state.
    fn onRewind(self: *Bridge, scope: RewindScope) void {
        self.rewinds_handled += 1;
        switch (scope) {
            .full => self.engine.invalidateAll(),
            .pages => |addrs| {
                for (addrs) |addr| {
                    self.engine.invalidatePage(addr);
                }
            },
            .range => |r| self.invalidateRangePages(r.start, r.end),
        }
        if (self.record_active) self.engine.setRecording(true);
    }

    fn invalidateRangePages(self: *Bridge, start: u32, end: u32) void {
        if (end <= start or self.engine.invalidation.invalidateRange(start, end) == null) {
            self.engine.clearFastTlbs();
            return;
        }
        const last_page = (end - 1) & ~@as(u32, 0xFFF);
        var page = start & ~@as(u32, 0xFFF);
        while (true) {
            self.engine.invalidatePage(page);
            if (page == last_page) break;
            page +%= 4096;
        }
    }

    /// Execute up to `total_steps`, yielding at exact `interval`-step boundaries
    /// for deterministic checkpoint capture. Stops early if `cb` returns false.
    fn runCheckpointed(
        self: *Bridge,
        cpu: *Cpu,
        total_steps: u64,
        interval: u64,
        cb: ?Callback,
    ) Stop {
        const stride = @max(interval, 1);
        var left = total_steps;
        while (left > 0) {
            const chunk = @min(left, stride);
            const stop = self.engine.run(cpu, chunk);
            left -= chunk;
            if (cb) |hook| {
                const boundary = self.syncBoundary(cpu);
                if (!hook.notify(cpu, boundary)) return stop;
            }
            if (stop != .count) return stop;
        }
        return .count;
    }
};

/// Deterministic FNV-1a 64-bit architectural digest over CPU regs, FP/MVE bank,
/// and retired/slot counts for cross-checking JIT vs interpreter checkpoints.
pub fn architecturalDigest(cpu: *const Cpu) u64 {
    var h: u64 = 0xCBF2_9CE4_8422_2325;
    for (cpu.regs.low) |v| {
        h = mixU32(h, v);
    }
    h = mixU32(h, cpu.regs.msp);
    h = mixU32(h, cpu.regs.psp);
    h = mixU32(h, cpu.regs.lr);
    h = mixU32(h, cpu.regs.pc);
    h = mixU32(h, cpu.regs.xpsr);
    h = mixU32(h, cpu.regs.control);
    h = mixU32(h, cpu.regs.low_msp);
    h = mixU32(h, cpu.regs.low_psp);
    for (cpu.fp.bank.s) |v| {
        h = mixU32(h, v);
    }
    h = mixU32(h, cpu.fp.fpscr.bits());
    h = mixU32(h, @bitCast(cpu.fp.vpr));
    h = mixU64(h, cpu.retired);
    h = mixU64(h, cpu.slots);
    return h;
}

fn mixU32(h: u64, v: u32) u64 {
    return (h ^ v) *% 0x0000_0100_0000_01B3;
}

fn mixU64(h: u64, v: u64) u64 {
    return (h ^ v) *% 0x0000_0100_0000_01B3;
}

test "checkpoint bridge records every write to trail and replays bit-exactly after rewind" {
    if (!engine_mod.supported_host) return;
    var store = try test_Store.init(null);
    defer store.deinit();
    var trail: TrailCounter = .{};
    const obs = trail.observer();
    store.observer = &obs;

    const ram: test_Guest = .{ .store = &store };
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: test_BoardBus = .{ .memory = test_GuestBus.of(&ram, false), .periph = &periph };

    const code_base = test_memmap.mram_base + 0x100;
    try ram.program(test_memmap.mram_base + 0, &std.mem.toBytes(test_memmap.dtcm_base + 0x4000));
    try ram.program(test_memmap.mram_base + 4, &std.mem.toBytes(code_base | 1));
    // adds r0, #1; str r0, [r1, #0]; b -6
    const code = [_]u16{ 0x3001, 0x6008, 0xE7FC };
    for (code, 0..) |hw, i| {
        try ram.program(code_base + @as(u32, @intCast(i * 2)), &std.mem.toBytes(hw));
    }

    var cpu: Cpu = .{ .bus = board.view() };
    try cpu.reset(test_memmap.mram_base);
    cpu.regs.set(0, 10);
    cpu.regs.set(1, test_memmap.sram_base);

    var eng: engine_mod.Engine = undefined;
    try eng.init(64 * 1024);
    defer eng.deinit();
    try eng.attachStore(&store);

    var bridge = Bridge.init(&eng);
    bridge.beginRecord();
    trail = .{};

    var cap: SnapCapture = .{};
    try std.testing.expectEqual(Stop.count, bridge.runCheckpointed(&cpu, 30, 15, cap.hook()));
    try std.testing.expectEqual(@as(u32, 2), cap.hits);
    try std.testing.expectEqual(@as(u64, 10), trail.writes); // 30 / 3 = 10 stores recorded!
    const digest_end_1 = architecturalDigest(&cpu);

    // Rewind to checkpoint 1 and replay 15 steps: must reach exact same end digest!
    cpu.regs = cap.saved_regs;
    cpu.retired = cap.saved_retired;
    cpu.slots = cap.saved_slots;
    try ram.writeWord(test_memmap.sram_base, cap.saved_sram_word);
    bridge.onRewind(.{ .pages = &.{test_memmap.sram_base} });

    try std.testing.expectEqual(Stop.count, eng.run(&cpu, 15));
    try std.testing.expectEqual(digest_end_1, architecturalDigest(&cpu));
}

const test_BoardBus = chip_root.core.cpu.board_bus.BoardBus;
const test_Guest = chip_root.core.cpu.memory.guest.Guest;
const test_GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;
const test_Store = chip_root.core.cpu.memory.store.Store;
const test_memmap = chip_root.core.memmap;
const test_observer = chip_root.core.cpu.memory.observer;
const test_registry = chip_root.periph.registry;

const TrailCounter = struct {
    writes: u64 = 0,
    bytes: u64 = 0,

    fn observer(self: *TrailCounter) test_observer.Observer {
        return .{ .ctx = self, .vtable = &.{ .bytes = onBytes, .barrier = onBarrier } };
    }

    fn onBytes(ctx: *anyopaque, write: test_observer.Write) void {
        const self: *TrailCounter = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        self.bytes += write.new.len;
    }

    fn onBarrier(ctx: *anyopaque, event: test_observer.Barrier) void {
        _ = .{ ctx, event };
    }
};

const SnapCapture = struct {
    saved_regs: @FieldType(Cpu, "regs") = .{},
    saved_retired: u64 = 0,
    saved_slots: u64 = 0,
    saved_sram_word: u32 = 0,
    digest_at_1: u64 = 0,
    hits: u32 = 0,

    fn hook(self: *SnapCapture) Callback {
        return .{ .ctx = self, .onBoundaryFn = onBoundary };
    }

    fn onBoundary(ctx: *anyopaque, cpu: *Cpu, b: Boundary) bool {
        const self: *SnapCapture = @ptrCast(@alignCast(ctx));
        self.hits += 1;
        if (self.hits == 1) {
            self.saved_regs = cpu.regs;
            self.saved_retired = cpu.retired;
            self.saved_slots = cpu.slots;
            self.saved_sram_word = cpu.bus.readWord(test_memmap.sram_base) catch 0;
            self.digest_at_1 = b.digest;
        }
        return true;
    }
};

test "checkpoint beginRecord and endRecord toggle recording and onRewind preserves record_active" {
    var eng: engine_mod.Engine = .{};
    eng.invalidation.init();
    var bridge = Bridge.init(&eng);

    try std.testing.expect(!bridge.record_active);
    try std.testing.expect(!eng.recording);

    bridge.beginRecord();
    try std.testing.expect(bridge.record_active);
    try std.testing.expect(eng.recording);

    // Even if engine.recording was cleared externally, onRewind restores it while record_active is true.
    eng.recording = false;
    bridge.onRewind(.full);
    try std.testing.expect(eng.recording);
    try std.testing.expectEqual(@as(u64, 1), bridge.rewinds_handled);

    bridge.endRecord();
    try std.testing.expect(!bridge.record_active);
    try std.testing.expect(!eng.recording);
}

test "checkpoint onRewind handles full, multi-page, empty, and untracked ranges cleanly" {
    var eng: engine_mod.Engine = .{};
    eng.invalidation.init();
    var bridge = Bridge.init(&eng);

    const sram = test_memmap.sram_base + 0x1000;
    try std.testing.expect(eng.invalidation.trackBlock(sram, sram + 0x2000));

    bridge.onRewind(.{ .range = .{ .start = sram, .end = sram + 0x2000 } });
    try std.testing.expectEqual(@as(u64, 1), bridge.rewinds_handled);

    // Empty and inverted ranges clear fast TLBs without looping or panicking.
    bridge.onRewind(.{ .range = .{ .start = sram, .end = sram } });
    bridge.onRewind(.{ .range = .{ .start = 0xFFFF_F000, .end = 0xFFFF_FFFF } });
    bridge.onRewind(.{ .pages = &.{ sram, sram + 0x1000 } });
    try std.testing.expectEqual(@as(u64, 4), bridge.rewinds_handled);
}

test "checkpoint runCheckpointed clamps zero interval and stops early when callback returns false" {
    var store = try test_Store.init(null);
    defer store.deinit();
    const ram: test_Guest = .{ .store = &store };
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: test_BoardBus = .{ .memory = test_GuestBus.of(&ram, false), .periph = &periph };

    const code_base = test_memmap.mram_base + 0x100;
    try ram.program(test_memmap.mram_base + 0, &std.mem.toBytes(test_memmap.dtcm_base + 0x4000));
    try ram.program(test_memmap.mram_base + 4, &std.mem.toBytes(code_base | 1));
    // NOP (0xBF00); B -4 (0xE7FD)
    try ram.program(code_base + 0, &std.mem.toBytes(@as(u16, 0xBF00)));
    try ram.program(code_base + 2, &std.mem.toBytes(@as(u16, 0xE7FD)));

    var cpu: Cpu = .{ .bus = board.view() };
    try cpu.reset(test_memmap.mram_base);

    var eng: engine_mod.Engine = .{};
    eng.invalidation.init();
    var bridge = Bridge.init(&eng);

    var stopper: EarlyStopper = .{ .stop_on_hit = 3 };
    const stopped = bridge.runCheckpointed(&cpu, 20, 0, stopper.hook());
    try std.testing.expectEqual(Stop.count, stopped);
    try std.testing.expectEqual(@as(u32, 3), stopper.hits);
    try std.testing.expectEqual(@as(u64, 3), bridge.checkpoints_taken);
    try std.testing.expectEqual(@as(u64, 3), cpu.retired);
}

test "checkpoint architecturalDigest detects GPR, FP, VPR, retired, and slot mutations" {
    var store = try test_Store.init(null);
    defer store.deinit();
    const ram: test_Guest = .{ .store = &store };
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: test_BoardBus = .{ .memory = test_GuestBus.of(&ram, false), .periph = &periph };

    var cpu: Cpu = .{ .bus = board.view() };
    const d0 = architecturalDigest(&cpu);
    try std.testing.expectEqual(d0, architecturalDigest(&cpu));

    cpu.regs.set(3, 0x1234_5678);
    const d1 = architecturalDigest(&cpu);
    try std.testing.expect(d1 != d0);

    cpu.fp.bank.s[5] = 0x3F80_0000;
    const d2 = architecturalDigest(&cpu);
    try std.testing.expect(d2 != d1);

    cpu.fp.vpr.p0 = 0x5A5A;
    const d3 = architecturalDigest(&cpu);
    try std.testing.expect(d3 != d2);

    cpu.retired += 1;
    const d4 = architecturalDigest(&cpu);
    try std.testing.expect(d4 != d3);

    cpu.slots += 7;
    try std.testing.expect(architecturalDigest(&cpu) != d4);
}

const EarlyStopper = struct {
    stop_on_hit: u32,
    hits: u32 = 0,

    fn hook(self: *EarlyStopper) Callback {
        return .{ .ctx = self, .onBoundaryFn = onBoundary };
    }

    fn onBoundary(ctx: *anyopaque, _: *Cpu, _: Boundary) bool {
        const self: *EarlyStopper = @ptrCast(@alignCast(ctx));
        self.hits += 1;
        return self.hits < self.stop_on_hit;
    }
};
