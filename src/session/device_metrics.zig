//! Bounded snapshots for the device health pane and hardware profiling (RA8EMU-1240, RA8EMU-1414).
const std = @import("std");

const api = @import("api.zig");
const chip = @import("ra8_chip");

const BoardBus = @import("ra8_chip").core.cpu.board_bus.BoardBus;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const dmac_mod = @import("ra8_chip").periph.dmac;
const latency_mod = @import("ra8_chip").core.cpu.exception.latency;
const load = @import("rtos/load.zig");
const npu_mod = @import("ra8_chip").periph.npu;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const symbols = @import("symbols.zig");

pub const IrqLatency = latency_mod.Snapshot;
pub const DmaMetrics = dmac_mod.Metrics;
pub const NpuMetrics = npu_mod.Metrics;

pub const Stack = struct {
    pointer: u32 = 0,
    limit: u32 = 0,
    top: u32 = 0,
    lowest: u32 = 0,
    max_used_bytes: u32 = 0,

    pub fn known(self: Stack) bool {
        return self.top > self.limit;
    }

    pub fn used(self: Stack) u32 {
        return if (self.known()) stackAddress(self.top) -| stackAddress(self.pointer) else 0;
    }

    pub fn warning(self: Stack) bool {
        const pointer = stackAddress(self.pointer);
        const limit = stackAddress(self.limit);
        const top = stackAddress(self.top);
        return self.known() and (pointer < limit or pointer > top or @as(u64, pointer -| limit) * 10 < top - limit);
    }
};

fn stackAddress(address: u32) u32 {
    const map = chip.core.memmap;
    if (address >= map.ns_sram_base and address <= map.ns_sram_end) return address - map.ns_offset;
    if (address >= map.ns_sdram_base and address <= map.ns_sdram_end) return address - map.ns_offset;
    return address;
}

pub const Memory = struct { pages: usize = 0, capacity: usize = 0, known: bool = true };

pub const Snapshot = struct {
    attached: bool = false,
    epoch: u64 = 0,
    active: u64 = 0,
    idle: u64 = 0,
    msp: Stack = .{},
    psp: Stack = .{},
    sram: Memory = .{},
    sdram: Memory = .{},
    rtos: bool = false,
    owners: [load.limits.slots]load.Slot = undefined,
    owner_count: usize = 0,
    other: u64 = 0,
    dma: DmaMetrics = .{},
    irq_latency: IrqLatency = .{},
    npu: NpuMetrics = .{},
};

pub const Hook = struct {
    context: *anyopaque,
    readFn: *const fn (*anyopaque, u1) Snapshot,
};

pub fn collect(
    cpu: ?*const cpu_mod.Cpu,
    store: ?*const Store,
    image: ?symbols.Image,
    traced: ?*const load.Load,
    core: u1,
) Snapshot {
    const live = cpu orelse return .{};
    var out: Snapshot = .{
        .attached = true,
        .epoch = live.metrics_epoch,
        .active = live.slots,
        .idle = live.idle_cycles,
        .irq_latency = live.active.irq_latency.snapshot(),
    };
    out.msp.pointer = live.regs.msp;
    out.psp.pointer = live.regs.psp;
    if (image) |elf| {
        out.msp = stackBounds(out.msp.pointer, elf, "__StackLimit", "__StackTop");
        // PSP bounds are distinct; never apply the main stack's bounds to an RTOS thread.
        out.psp = stackBounds(out.psp.pointer, elf, "__ProcessStackLimit", "__ProcessStackTop");
    }
    const hwm = live.active.stack_hwm;
    out.msp.lowest = hwm.mspLowest(live.regs.msp);
    out.psp.lowest = hwm.pspLowest(live.regs.psp);
    if (out.msp.known()) {
        out.msp.max_used_bytes = hwm.mspMaxUsed(out.msp.limit, out.msp.top, live.regs.msp);
    }
    if (out.psp.known()) {
        out.psp.max_used_bytes = hwm.pspMaxUsed(out.psp.limit, out.psp.top, live.regs.psp);
    }
    if (store) |memory| {
        const tracker = memory.touches();
        out.sram = .{
            .known = tracker.valid,
            .pages = tracker.sram.count(),
            .capacity = @TypeOf(tracker.*).sram_capacity,
        };
        out.sdram = .{
            .known = tracker.valid,
            .pages = tracker.sdram.count(),
            .capacity = if (memory.port) |port| port.sdram.len else 0,
        };
        if (boardBusFrom(live, memory)) |board_bus| {
            collectPeripherals(&out, board_bus);
        }
    }
    if (traced) |original| {
        var current = original.*;
        current.finish(live.retired);
        const rows = current.rows(core);
        @memcpy(out.owners[0..rows.len], rows);
        out.owner_count = rows.len;
        out.other = current.cores[core].other;
        out.rtos = true;
    }
    return out;
}

/// Collect a metrics snapshot and explicitly attach DMAC and NPU counters.
pub fn collectWithPeripherals(
    cpu: ?*const cpu_mod.Cpu,
    store: ?*const Store,
    image: ?symbols.Image,
    traced: ?*const load.Load,
    core: u1,
    dma_unit: ?*const dmac_mod.Dmac,
    npu_unit: ?*const npu_mod.Npu,
) Snapshot {
    var out = collect(cpu, store, image, traced, core);
    if (dma_unit) |unit| applyDmac(&out, unit);
    if (npu_unit) |unit| applyNpu(&out, unit);
    return out;
}

pub fn applyDmac(snap: *Snapshot, unit: *const dmac_mod.Dmac) void {
    snap.dma = unit.metrics();
}

pub fn applyNpu(snap: *Snapshot, unit: *const npu_mod.Npu) void {
    snap.npu = unit.metrics();
}

fn boardBusFrom(live: *const cpu_mod.Cpu, store: *const Store) ?*const BoardBus {
    const reg = live.bus.register_state orelse return null;
    var probe: BoardBus = .{
        .memory = .{ .store = .{ .store = @constCast(store) } },
        .periph = undefined,
    };
    const expected = probe.view().register_state.?.vtable;
    if (reg.vtable != expected) return null;
    return @ptrCast(@alignCast(reg.ctx));
}

fn collectPeripherals(out: *Snapshot, board_bus: *const BoardBus) void {
    for (board_bus.periph.blocks[0..board_bus.periph.count]) |blk| {
        if (dmac_mod.fromBlock(blk)) |unit| {
            out.dma = unit.metrics();
        } else if (npu_mod.fromBlock(blk)) |unit| {
            out.npu = unit.metrics();
        }
    }
}

fn stackBounds(pointer: u32, image: symbols.Image, lower: []const u8, upper: []const u8) Stack {
    const limit = symbols.addressOf(image, lower) orelse return .{ .pointer = pointer };
    const top = symbols.addressOf(image, upper) orelse return .{ .pointer = pointer };
    return .{ .pointer = pointer, .limit = limit, .top = top };
}

/// A pane-local sampling window, so a past busy boot does not hide current sleep.
pub const Window = struct {
    epoch: u64 = 0,
    active: u64 = 0,
    idle: u64 = 0,
    percent: u8 = 0,
    pinned: bool = false,
    primed: bool = false,

    pub fn sample(self: *Window, snapshot: *const Snapshot) void {
        const a = snapshot.active -| self.active;
        const i = snapshot.idle -| self.idle;
        const valid = self.primed and
            snapshot.epoch == self.epoch and
            snapshot.active >= self.active and
            snapshot.idle >= self.idle;
        self.epoch = snapshot.epoch;
        self.active = snapshot.active;
        self.idle = snapshot.idle;
        self.primed = snapshot.attached;
        self.pinned = valid and a > 0 and i == 0;
        self.percent = if (valid and a + i > 0) @intCast(@as(u128, a) * 100 / (@as(u128, a) + i)) else 0;
    }
};

pub fn read(self: *api.Session, core: api.Core) Snapshot {
    const hook = self.metrics orelse return .{};
    return hook.readFn(hook.context, @intCast(@backingInt(core)));
}

// --- tests ---

test "collect surfaces IRQ latency, stack high-water marks, and BoardBus DMAC/NPU counters" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = chip.periph.registry.Bus.init(std.testing.allocator);
    defer periph.deinit();

    var bank = chip.periph.dma_bank.Bank{};
    bank.write(chip.periph.dma_bank.win_base, 1, 1);
    var dma_unit = dmac_mod.Dmac.init(&bank);
    dma_unit.dma_transfers = 7;
    dma_unit.dma_stall_cycles = 42;
    dma_unit.bus_contention_cycles = 64;
    try periph.add(dma_unit.block());

    var npu_unit = npu_mod.Npu.init();
    npu_unit.npu_active_cycles = 512;
    npu_unit.npu_stall_cycles = 96;
    try periph.add(npu_unit.block());

    const guest: chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    var board_bus: BoardBus = .{
        .memory = chip.core.cpu.memory.guest.bus.GuestBus.of(&guest, false),
        .periph = &periph,
    };
    var cpu: cpu_mod.Cpu = .{ .bus = board_bus.view() };
    cpu.regs.msp = chip.core.memmap.sram_base + 0x1F00;
    cpu.regs.psp = chip.core.memmap.sram_base + 0x2F00;
    cpu.active.stack_hwm.observe(chip.core.memmap.sram_base + 0x1B00, chip.core.memmap.sram_base + 0x2C00);
    cpu.active.irq_latency.notePending(18, 100);
    _ = cpu.active.irq_latency.recordEntry(18, 125, null);

    const snap = collect(&cpu, &store, null, null, 0);
    try std.testing.expectEqual(@as(u64, 7), snap.dma.dma_transfers);
    try std.testing.expectEqual(@as(u64, 42), snap.dma.dma_stall_cycles);
    try std.testing.expectEqual(@as(u64, 64), snap.dma.bus_contention_cycles);
    try std.testing.expectEqual(@as(u64, 512), snap.npu.npu_active_cycles);
    try std.testing.expectEqual(@as(u64, 96), snap.npu.npu_stall_cycles);
    try std.testing.expectEqual(@as(u64, 1), snap.irq_latency.irq_count);
    try std.testing.expectEqual(@as(u64, 25), snap.irq_latency.irq_max_latency_cycles);
    try std.testing.expectEqual(@as(u64, 1), snap.irq_latency.buckets[2]);
    try std.testing.expectEqual(chip.core.memmap.sram_base + 0x1B00, snap.msp.lowest);
    try std.testing.expectEqual(chip.core.memmap.sram_base + 0x2C00, snap.psp.lowest);
    // Without ELF bounds, max_used_bytes remains 0.
    try std.testing.expectEqual(@as(u32, 0), snap.msp.max_used_bytes);
}

test {
    _ = load;
}
