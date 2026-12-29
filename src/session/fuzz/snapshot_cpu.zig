//! Fast CPU + SCB fault-register state capture/restore for `GuestSnapshot`.
const std = @import("std");

const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const memmap = @import("ra8_chip").core.memmap;
const mpu_fault = @import("ra8_chip").periph.mpu.fault;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

const scb_sfsr: u32 = 0xE000_EDE4;
const scb_sfar: u32 = 0xE000_EDE8;

pub const CpuFastState = struct {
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

pub fn capture(cpu: *const cpu_mod.Cpu, store: *const Store, latch: mpu_fault.Latch) CpuFastState {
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

pub fn restore(cpu: *cpu_mod.Cpu, store: *Store, latch: *mpu_fault.Latch, saved: CpuFastState) !void {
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
