//! A BKPT debug event on the Zig core (DDI0553 B3.18, debug event behaviour).
//!
//! The core latches DFSR.BKPT and then picks one of three outcomes:
//! - Halting debug is on (DHCSR.C_DEBUGEN, which the debugger sets when it
//!   attaches): the core halts with the PC on the BKPT.
//! - DEMCR.MON_EN is set and DebugMonitor can preempt: the core takes
//!   DebugMonitor, exception 12, at its SHPR3 priority.
//! - Otherwise the event escalates to HardFault with HFSR.DEBUGEVT. A
//!   HardFault that cannot preempt is lockup.
//!
//! When an exception is taken, the BKPT itself is the stacked return
//! address. The register addresses match src/chip/periph/dcb.zig; the core does
//! not import the debug layer.
const std = @import("std");

const active = @import("active.zig");
const Cpu = @import("../cpu.zig").Cpu;
const dispatch = @import("dispatch.zig");
const fault = @import("fault.zig");
const memmap = @import("../../memmap.zig");
const status = @import("../../../periph/fault/status.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

pub const dhcsr: u32 = 0xE000_EDF0;
pub const dfsr: u32 = 0xE000_ED30;
pub const c_debugen: u32 = 1 << 0;
const dfsr_bkpt: u32 = 1 << 1;
pub const mon_en: u32 = 1 << 16;
pub const debug_monitor: u9 = 12;
pub const hard_fault: u9 = 3;

/// Take the debug event the BKPT at `pc` raises. Returns false when the
/// core halts for the debugger instead. error.Lockup when the HardFault it
/// escalates to cannot be taken.
pub fn breakpoint(cpu: *Cpu, pc: u32) fault.Error!bool {
    try fault.orInto(cpu.bus, dfsr, dfsr_bkpt);
    cpu.regs.pc = pc;
    if (read(cpu, dhcsr) & c_debugen != 0) return false;
    const r = &cpu.regs;
    const level = active.executionPriority(&cpu.active, r.primask, r.basepri, r.faultmask, dispatch.prigroup(cpu.bus));
    if (read(cpu, memmap.scb.demcr) & mon_en != 0) {
        const own: u8 = @truncate(read(cpu, memmap.scb.shpr3));
        const preempts = if (fault.running(level)) |now| own < now else true;
        if (preempts) {
            try dispatch.enter(cpu, .{ .number = debug_monitor, .priority = own }, pc);
            return true;
        }
    }
    if (level < 0 or fault.inHardFaultOrNmi(cpu)) return error.Lockup;
    try fault.orInto(cpu.bus, memmap.scb.hfsr, status.Hard.debugevt.bit());
    try dispatch.enter(cpu, .{ .number = hard_fault, .priority = 0 }, pc);
    return true;
}

/// A register this bus cannot answer for reads as zero: no debugger, no
/// monitor.
fn read(cpu: *const Cpu, address: u32) u32 {
    return cpu.bus.readWord(address) catch 0;
}

const test_memmap = chip_root.core.memmap;

const debug_event = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const Stop = chip_root.core.cpu.cpu.Stop;

const monitor_handler: u32 = fixture.base + 0x1C0;

const hard_handler: u32 = fixture.base + 0x1E0;

const test_debugevt: u32 = 1 << 31;

/// `bkpt #0` at the reset PC, with DebugMonitor and HardFault aimed at
/// their handlers.
fn booted(ram: *fixture.Ram) !test_Cpu {
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    ram.putWord(fixture.base + 12 * 4, monitor_handler | 1);
    ram.putWord(fixture.code, 0x0000_BE00);
    return fixture.boot(ram);
}

fn ipsr(cpu: *const test_Cpu) u32 {
    return cpu.regs.xpsr & 0x1FF;
}

test "with halting debug on, BKPT halts on itself and latches DFSR.BKPT" {
    var ram: fixture.Ram = .{};
    ram.putWord(debug_event.dhcsr, debug_event.c_debugen);
    var cpu = try booted(&ram);
    try std.testing.expectEqual(Stop{ .breakpoint = fixture.code }, cpu.step().?);
    try std.testing.expectEqual(fixture.code, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ipsr(&cpu));
    try std.testing.expectEqual(debug_event.dfsr_bkpt, ram.word(debug_event.dfsr));
}

test "with no debugger and MON_EN clear, BKPT escalates to HardFault with DEBUGEVT" {
    var ram: fixture.Ram = .{};
    var cpu = try booted(&ram);
    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 3), ipsr(&cpu));
    try std.testing.expectEqual(test_debugevt, ram.word(test_memmap.scb.hfsr));
    try std.testing.expectEqual(debug_event.dfsr_bkpt, ram.word(debug_event.dfsr));
    // The BKPT itself is the stacked return address.
    try std.testing.expectEqual(fixture.code, ram.word(cpu.regs.sp() + 24));
}

test "with MON_EN set, BKPT takes DebugMonitor at its SHPR3 priority" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.demcr, debug_event.mon_en);
    ram.putWord(test_memmap.scb.shpr3, 0x40);
    var cpu = try booted(&ram);
    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(monitor_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 12), ipsr(&cpu));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.hfsr));
    try std.testing.expectEqual(fixture.code, ram.word(cpu.regs.sp() + 24));
}

test "a DebugMonitor that cannot preempt escalates to HardFault" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.demcr, debug_event.mon_en);
    ram.putWord(test_memmap.scb.shpr3, 0x80);
    var cpu = try booted(&ram);
    cpu.regs.basepri = 0x40;
    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(test_debugevt, ram.word(test_memmap.scb.hfsr));
}

test "BKPT with FAULTMASK set locks up and stops on the BKPT" {
    var ram: fixture.Ram = .{};
    var cpu = try booted(&ram);
    cpu.regs.faultmask = 1;
    try std.testing.expectEqual(Stop{ .breakpoint = fixture.code }, cpu.step().?);
    try std.testing.expectEqual(fixture.code, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.hfsr));
}
