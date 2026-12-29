//! Chained basic-block execution loop for `Cpu.run` / `Cpu.runToCount` (RA8EMU-1418).
//!
//! Runs tracked blocks straight through `entries[0..len]` and follows
//! epoch-guarded `next_fallthrough` / `next_branch` chain hints directly
//! between blocks, including real board/session runs with `QuietSource`,
//! inactive MPU, `until`, and `systick_cut`. Any stirred IRQ source, active
//! MPU enable, sleep, park/fixed-trip watch, self-modifying store, exception,
//! IT/BTI state, or partial tail falls back cleanly with identical semantics.
const std = @import("std");

const block = @import("block.zig");
const block_cache = @import("cache.zig");
const Cpu = @import("../cpu.zig").Cpu;
const divide = @import("../ops/divide.zig");
const exception = @import("../exception/all.zig");
const it_state = @import("../it_state.zig");
const park = @import("../park.zig");
const regs_mod = @import("../regs.zig");
const StackPointers = @import("../stack_pointers.zig").StackPointers;
const Stop = @import("../cpu.zig").Stop;

const chip_root = @import("../../../root.zig");

const BlockOutcome = union(enum) {
    cont: struct { slots: u64, completed: bool },
    stop: Stop,
};

const LoopStep = union(enum) {
    next: struct { slots: u64, active: ?*block.Block, prev: ?*block.Block = null },
    stop: Stop,
};

/// Whether `cpu` can run through the direct block-chaining fast loop.
pub inline fn canRun(cpu: *const Cpu) bool {
    const source_ok = cpu.source == null or cpu.quiet != null;
    const mpu_ok = cpu.mpu == null or !cpu.mpu.?.activeOn();
    const cut_ok = cpu.cut == null or cpu.quiet != null;
    return cpu.blocks != null and
        source_ok and
        mpu_ok and
        cut_ok and
        cpu.waiting == null and
        cpu.fetch_guard == null and
        cpu.retire_listener == null and
        cpu.attribution == null and
        cpu.bus.gate == null;
}

/// Execute up to `count` architectural slots (bounded by `target` if set)
/// via chained decoded blocks.
pub fn run(cpu: *Cpu, count: u64, target: ?u64) Stop {
    if (cpu.quiet) |q| q.stir();
    defer cpu.trip.drop(cpu);
    const cache = cpu.blocks.?;
    var left = count;
    var active: ?*block.Block = null;
    var prev: ?*block.Block = null;
    cpu.trip.parked = false;
    defer cache.current = null;
    while (left > 0) {
        if (checkQuietAndWake(cpu, &active, &prev)) |stopped| return stopped;
        const budget = remainingBudget(cpu, left, target) orelse return .count;
        if (tryParkSkip(cpu, cache, &active, &prev, &left, budget)) continue;
        switch (stepOnce(cpu, cache, active, prev, budget)) {
            .stop => |stopped| return stopped,
            .next => |info| {
                left -= info.slots;
                active = info.active;
                prev = info.prev;
                if (postStepStop(cpu)) return .count;
            },
        }
    }
    return .count;
}

inline fn checkQuietAndWake(cpu: *Cpu, active: *?*block.Block, prev: *?*block.Block) ?Stop {
    if (quietClear(cpu) and cpu.waiting == null) return null;
    active.* = null;
    prev.* = null;
    return pollAndWake(cpu);
}

inline fn remainingBudget(cpu: *const Cpu, left: u64, target: ?u64) ?u64 {
    const at = target orelse return left;
    if (cpu.slots >= at) return null;
    return @min(left, at - cpu.slots);
}

inline fn tryParkSkip(
    cpu: *Cpu,
    cache: *block_cache.BlockCache,
    active: *?*block.Block,
    prev: *?*block.Block,
    left: *u64,
    budget: u64,
) bool {
    if (cpu.quiet == null or !needsParkCheck(cache, active.*, cpu.trip.on)) return false;
    const skipped = park.trips(cpu, budget);
    if (skipped == 0) return false;
    cpu.retired += skipped;
    cpu.slots += skipped;
    left.* -= skipped;
    active.* = null;
    prev.* = null;
    return true;
}

fn pollAndWake(cpu: *Cpu) ?Stop {
    const lent = cpu.trip.lend(cpu);
    const taken = exception.dispatch.poll(cpu) catch return .{ .bus_fault = cpu.regs.pc };
    cpu.trip.reclaim(cpu, lent, taken);
    if (taken) cpu.waiting = null;
    const why = cpu.waiting orelse return null;
    const up = exception.sleep.wakes(cpu, why) catch return .{ .bus_fault = cpu.regs.pc };
    if (!up) return .count;
    cpu.waiting = null;
    return null;
}

inline fn quietClear(cpu: *const Cpu) bool {
    const q = cpu.quiet orelse return true;
    return q.hushed and q.clear;
}

inline fn mpuInactive(cpu: *const Cpu) bool {
    const m = cpu.mpu orelse return true;
    return !m.activeOn();
}

inline fn postStepStop(cpu: *const Cpu) bool {
    if (cpu.until) |wait| if (wait.met()) return true;
    if (cpu.cut) |edge| if (edge.fired) return true;
    return false;
}

inline fn needsParkCheck(cache: *block_cache.BlockCache, active: ?*block.Block, trip_on: bool) bool {
    if (trip_on) return true;
    const blk = active orelse return true;
    const way0 = &cache.blocks[(blk.start >> 1) & (block_cache.slots - 1)];
    if (blk != way0) return false;
    if (blk.miss_wait != 0) {
        blk.miss_wait -= 1;
        return false;
    }
    return true;
}

inline fn stepOnce(
    cpu: *Cpu,
    cache: *block_cache.BlockCache,
    active: ?*block.Block,
    prev: ?*block.Block,
    left: u64,
) LoopStep {
    if (!fastStateOk(cpu)) return fallbackStep(cpu);
    const cur = readyBlock(cpu, cache, active, prev, left) orelse return fallbackStep(cpu);
    return switch (execBlock(cpu, cache, cur)) {
        .stop => |stopped| .{ .stop = stopped },
        .cont => |info| blk: {
            const chain_ok = info.completed and !cache.lines.dirty and fastStateOk(cpu);
            const next_blk = if (chain_ok) cache.followHint(cur, cpu.regs.pc) else null;
            break :blk .{ .next = .{
                .slots = info.slots,
                .active = next_blk,
                .prev = if (chain_ok and next_blk == null) cur else null,
            } };
        },
    };
}

inline fn fallbackStep(cpu: *Cpu) LoopStep {
    if (cpu.step()) |stopped| return .{ .stop = stopped };
    return .{ .next = .{ .slots = 1, .active = null } };
}

inline fn readyBlock(
    cpu: *Cpu,
    cache: *block_cache.BlockCache,
    active: ?*block.Block,
    prev: ?*block.Block,
    left: u64,
) ?*block.Block {
    if (active == null) {
        if (cache.current) |walking| {
            if (cache.index < walking.len and walking.entries[cache.index].instr.address == cpu.regs.pc) return null;
        }
    }
    const blk = active orelse (if (prev) |p|
        cache.chainBlock(p, cpu.regs.pc, cpu.bus, cpu.profile)
    else
        cache.acquireBlock(cpu.bus, cpu.profile, cpu.regs.pc)) orelse return null;
    if (!blk.tracked or left < blk.len) return null;
    return blk;
}

inline fn fastStateOk(cpu: *const Cpu) bool {
    const xpsr = cpu.regs.xpsr;
    const thumb_set = (xpsr & regs_mod.xpsr_bits.thumb) != 0;
    const bti_clear = (xpsr & regs_mod.xpsr_bits.bti) == 0;
    return thumb_set and
        bti_clear and
        it_state.get(xpsr) == 0 and
        cpu.waiting == null and
        !cpu.trip.on and
        quietClear(cpu) and
        mpuInactive(cpu);
}

inline fn limitsActive(cpu: *const Cpu) bool {
    const r = &cpu.regs;
    const o = &cpu.banked.other;
    return (r.msplim | r.psplim | o.msplim | o.psplim) != 0;
}

fn execBlock(cpu: *Cpu, cache: *block_cache.BlockCache, cur: *const block.Block) BlockOutcome {
    cache.current = null;
    const items = cur.entries[0..cur.len];
    var retired: u64 = 0;
    for (items, 0..) |*entry, i| {
        const instr = entry.instr;
        const address = instr.address;
        if (cpu.quiet) |q| q.updateCycle(cpu.slots + cpu.idle_cycles);
        if (entry.is_divide and divide.traps(cpu, instr)) {
            return finishFault(cpu, retired, cpu.takeDivideFault(address, instr));
        }
        if (runEntry(cpu, entry)) |fault_stop| return finishFault(cpu, retired, fault_stop);
        if (cpu.finishIfPending(address)) |stopped| return .{ .stop = stopped };
        cpu.retired += 1;
        cpu.slots += 1;
        retired += 1;
        if (shouldExitBlock(cpu, cache, items, i)) return .{ .cont = .{ .slots = retired, .completed = false } };
    }
    return .{ .cont = .{ .slots = retired, .completed = true } };
}

inline fn runEntry(cpu: *Cpu, entry: *const block.Entry) ??Stop {
    const instr = entry.instr;
    const address = instr.address;
    const check_limits = limitsActive(cpu);
    const before = if (check_limits) StackPointers.read(cpu) else undefined;
    cpu.regs.pc = address +% instr.size;
    entry.hit.exec(cpu, instr) catch |err| {
        cpu.regs.pc = address;
        return cpu.takeExecFault(err, address, instr);
    };
    if (check_limits and before.overrun(cpu)) {
        before.restore(cpu);
        cpu.regs.pc = address;
        return cpu.takeStackFault(address);
    }
    return null;
}

inline fn shouldExitBlock(
    cpu: *const Cpu,
    cache: *const block_cache.BlockCache,
    items: []const block.Entry,
    i: usize,
) bool {
    if (cache.lines.dirty or cpu.waiting != null) return true;
    if (!quietClear(cpu) or !mpuInactive(cpu)) return true;
    if (postStepStop(cpu)) return true;
    return i + 1 < items.len and cpu.regs.pc != items[i + 1].instr.address;
}

fn finishFault(cpu: *Cpu, retired: u64, maybe_stop: ?Stop) BlockOutcome {
    if (maybe_stop) |stopped| return .{ .stop = stopped };
    cpu.slots += 1;
    cpu.sync_entries += 1;
    return .{ .cont = .{ .slots = retired + 1, .completed = false } };
}

test "chained block run matches single-step execution across self-modifying store" {
    var store_fast = try test_Store.init(null);
    defer store_fast.deinit();
    var store_slow = try test_Store.init(null);
    defer store_slow.deinit();
    var periph_fast = test_registry.Bus.init(std.testing.allocator);
    defer periph_fast.deinit();
    var periph_slow = test_registry.Bus.init(std.testing.allocator);
    defer periph_slow.deinit();

    const ram_fast: test_Guest = .{ .store = &store_fast };
    const ram_slow: test_Guest = .{ .store = &store_slow };
    const code_base = test_memmap.sram_base + 0x100;
    // Patch instruction at code_base+8 from `adds r0, #1` (0x3001) to `adds r0, #9` (0x3009).
    const program = [_]u16{
        0x3001, // adds r0, #1
        0x800A, // strh r2, [r1, #0]  (rewrites code_base+8 on first pass)
        0x3301, // adds r3, #1
        0x2B04, // cmp r3, #4
        0x3001, // code_base+8: adds r0, #1 -> rewritten to adds r0, #9 (0x3009)
        0xD1F9, // bne code_base
        0xBE00, // bkpt #0
    };
    for ([_]test_Guest{ ram_fast, ram_slow }) |ram| {
        try putWord(ram, test_memmap.mram_base + 0x00, test_memmap.dtcm_base + 0x2000);
        try putWord(ram, test_memmap.mram_base + 0x04, code_base | 1);
        for (program, 0..) |hw, i| {
            try putHalf(ram, code_base + @as(u32, @intCast(i * 2)), hw);
        }
    }

    var board_fast: test_BoardBus = .{ .memory = test_GuestBus.of(&ram_fast, true), .periph = &periph_fast };
    var board_slow: test_BoardBus = .{ .memory = test_GuestBus.of(&ram_slow, false), .periph = &periph_slow };
    try board_fast.view().writeWord(0xE000_EDF0, 1);
    try board_slow.view().writeWord(0xE000_EDF0, 1);

    const cache = try std.testing.allocator.create(test_BlockCache);
    defer std.testing.allocator.destroy(cache);
    cache.init();
    try store_fast.fanMut().attach(&cache.lines);
    defer store_fast.fanMut().detach(&cache.lines);

    var cpu_fast: Cpu = .{ .bus = board_fast.view(), .blocks = cache };
    var cpu_slow: Cpu = .{ .bus = board_slow.view() };
    try cpu_fast.reset(test_memmap.mram_base);
    try cpu_slow.reset(test_memmap.mram_base);
    for ([_]*Cpu{ &cpu_fast, &cpu_slow }) |c| {
        c.regs.set(0, 0);
        c.regs.set(1, code_base + 8);
        c.regs.set(2, 0x3009);
        c.regs.set(3, 0);
    }

    const stop_fast = cpu_fast.run(64);
    const stop_slow = cpu_slow.run(64);
    try std.testing.expectEqual(std.meta.activeTag(stop_slow), std.meta.activeTag(stop_fast));
    try std.testing.expectEqual(cpu_slow.regs.get(0), cpu_fast.regs.get(0));
    try std.testing.expectEqual(cpu_slow.regs.get(3), cpu_fast.regs.get(3));
    try std.testing.expectEqual(cpu_slow.retired, cpu_fast.retired);
    try std.testing.expectEqual(cpu_slow.slots, cpu_fast.slots);
    try std.testing.expect(cache.dropped >= 1);
}

test "chained block enforces MSPLIM enabled mid-block without stale limit cache" {
    var store = try test_Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const ram: test_Guest = .{ .store = &store };
    const code_base = test_memmap.sram_base + 0x200;
    const usage_handler = test_memmap.sram_base + 0x300;
    const msp_init = test_memmap.dtcm_base + 0x1000;
    try putWord(ram, test_memmap.mram_base + 0x00, msp_init);
    try putWord(ram, test_memmap.mram_base + 0x04, code_base | 1);
    try putWord(ram, test_memmap.mram_base + 6 * 4, usage_handler | 1);
    // msr msplim, r0 (0xF380 0x880A); sub sp, #8 (0xB082); bkpt #0 (0xBE00)
    const program = [_]u16{ 0xF380, 0x880A, 0xB082, 0xBE00 };
    for (program, 0..) |hw, i| {
        try putHalf(ram, code_base + @as(u32, @intCast(i * 2)), hw);
    }
    try putHalf(ram, usage_handler, 0xBE00);

    var board: test_BoardBus = .{ .memory = test_GuestBus.of(&ram, true), .periph = &periph };
    try board.view().writeWord(0xE000_EDF0, 1); // DHCSR.C_DEBUGEN
    try board.view().writeWord(test_memmap.scb.shcsr, 1 << 18); // USGFAULTENA

    const cache = try std.testing.allocator.create(test_BlockCache);
    defer std.testing.allocator.destroy(cache);
    cache.init();
    try store.fanMut().attach(&cache.lines);
    defer store.fanMut().detach(&cache.lines);

    var cpu: Cpu = .{ .bus = board.view(), .blocks = cache };
    try cpu.reset(test_memmap.mram_base);
    cpu.regs.set(0, msp_init); // MSPLIM == MSP so `sub sp, #8` immediately overflows
    try std.testing.expectEqual(.breakpoint, std.meta.activeTag(cpu.run(8)));
    try std.testing.expectEqual(usage_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(@as(u32, 1 << 20), try board.view().readWord(test_memmap.scb.cfsr));
}

const test_BlockCache = chip_root.core.cpu.block_cache.BlockCache;
const test_BoardBus = chip_root.core.cpu.board_bus.BoardBus;
const test_Guest = chip_root.core.cpu.memory.guest.Guest;
const test_GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;
const test_memmap = chip_root.core.memmap;
const test_registry = chip_root.periph.registry;
const test_Store = chip_root.core.cpu.memory.store.Store;

fn putWord(ram: test_Guest, addr: u32, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try ram.program(addr, &buf);
}

fn putHalf(ram: test_Guest, addr: u32, v: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, v, .little);
    try ram.program(addr, &buf);
}

test "chained block loop runs with QuietSource and inactive MPU, and exits immediately if MPU enables mid-block" {
    const test_mpu = chip_root.periph.mpu;
    const test_check = chip_root.core.cpu.board_bus.mpu_check;
    const NvicSource = chip_root.core.cpu.exception.nvic_source.NvicSource;
    const QuietSource = chip_root.core.cpu.exception.quiet_source.QuietSource;

    var store = try test_Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const ram: test_Guest = .{ .store = &store };

    const code_base = test_memmap.mram_base + 0x100;
    const mm_handler = test_memmap.mram_base + 0x200;
    const ro_addr = test_memmap.dtcm_base + 0x200;
    try putWord(ram, test_memmap.mram_base + 0x00, test_memmap.dtcm_base + 0x2000);
    try putWord(ram, test_memmap.mram_base + 0x04, code_base | 1);
    try putWord(ram, test_memmap.mram_base + 4 * 4, mm_handler | 1);
    // str r1, [r0, #0] (writes MPU_CTRL = 1); str r2, [r3, #0] (faults into RO region); bkpt #0
    const program = [_]u16{ 0x6001, 0x601A, 0xBE00 };
    for (program, 0..) |hw, i| {
        try putHalf(ram, code_base + @as(u32, @intCast(i * 2)), hw);
    }
    try putHalf(ram, mm_handler, 0xBE00);

    var unit = test_mpu.Mpu{};
    // Region 0: MRAM code executable/readable, Region 1: DTCM RO so store at ro_addr faults once enabled.
    unit.table[0] = test_mpu.Region.fromPair(
        test_memmap.mram_base | test_mpu.field.rbar_ap_unprivileged,
        ((test_memmap.mram_base + 0xFFF) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.table[1] = test_mpu.Region.fromPair(
        test_memmap.dtcm_base | test_mpu.field.rbar_ap_ro,
        ((test_memmap.dtcm_base + 0x3FFF) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );

    var board: test_BoardBus = .{
        .memory = test_GuestBus.of(&ram, true),
        .periph = &periph,
        .scs = .{ .regions = &unit },
    };
    try board.view().writeWord(0xE000_EDF0, 1); // DHCSR.C_DEBUGEN
    try board.view().writeWord(test_memmap.scb.shcsr, 1 << 16); // MEMFAULTENA

    var check: test_check.Check = .{ .unit = &unit };
    board.armCheck(&check);
    var pending: NvicSource = .{};
    var quiet: QuietSource = .{ .inner = pending.source(), .memory = board.view() };
    pending.clear_due = &quiet.clear_due;

    const cache = try std.testing.allocator.create(test_BlockCache);
    defer std.testing.allocator.destroy(cache);
    cache.init();
    try store.fanMut().attach(&cache.lines);
    defer store.fanMut().detach(&cache.lines);

    var cpu: Cpu = .{
        .bus = quiet.bus(),
        .source = quiet.source(),
        .quiet = &quiet,
        .blocks = cache,
        .mpu = &check,
    };
    try cpu.reset(test_memmap.mram_base);
    // Disabled MPU + QuietSource must qualify for chained block execution.
    try std.testing.expect(canRun(&cpu));
    cpu.regs.set(0, test_memmap.mpu.ctrl);
    cpu.regs.set(1, test_mpu.field.ctrl_enable);
    cpu.regs.set(2, 0xCAFE_BABE);
    cpu.regs.set(3, ro_addr);

    try std.testing.expectEqual(.breakpoint, std.meta.activeTag(cpu.runToCount(16, cpu.slots + 16)));
    // Second instruction must have trapped MemManage (exception 4) instead of writing ro_addr.
    try std.testing.expectEqual(mm_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 4), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(@as(u32, 0), try ram.readWord(ro_addr));
    try std.testing.expect(!canRun(&cpu));
}
