//! The faults a deferred FP push raises on the Zig core (RA8EMU-621).
//!
//! When the first FP instruction after a lazy exception entry runs, its
//! PreserveFPState may be refused: by the MPU, which is MemManage with
//! CFSR.MLSPERR, or by the bus, which is BusFault with CFSR.LSPERR (DDI0553
//! PreserveFPState). Neither writes MMFAR or BFAR. Whether it can be taken
//! is what the lazy entry recorded in FPCCR (RA8EMU-625), not the live
//! SHCSR: MMRDY or BFRDY set takes it at its SHPR1 priority; clear with
//! HFRDY set escalates to HardFault and owes HFSR.FORCED; both clear locks
//! up. The FP instruction is stacked as the return address and
//! FPCCR.LSPACT stays set, so the push is retried when it runs again.

const std = @import("std");

const cpu_mod = @import("../cpu.zig");
const dispatch = @import("dispatch.zig");
const fault = @import("fault.zig");
const fault_route = @import("../../../periph/fault/route.zig");
const memmap = @import("../../memmap.zig");
const status = @import("../../../periph/fault/status.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

const Cpu = cpu_mod.Cpu;
const Stop = cpu_mod.Stop;

pub const Error = fault.Error;

/// Take the fault `err` names for the FP instruction at `pc`, or stop with a
/// bus fault when it locks up.
pub fn orStop(cpu: *Cpu, err: anyerror, pc: u32) ?Stop {
    const taken = if (err == error.LazyMemManage)
        raise(cpu, .mem_manage, .mlsperr, pc)
    else
        raise(cpu, .bus_fault, .lsperr, pc);
    taken catch return .{ .bus_fault = pc };
    return null;
}

/// Raise `kind` with `cause` set in CFSR for the instruction at `pc`.
pub fn raise(cpu: *Cpu, kind: fault_route.Fault, cause: status.Cause, pc: u32) Error!void {
    const fpccr = cpu.fp.context.fpccr;
    const ready = switch (kind) {
        .mem_manage => fpccr.mmrdy,
        .bus_fault => fpccr.bfrdy,
        else => fpccr.hfrdy,
    } == 1;
    if (!ready and fpccr.hfrdy == 0) return error.Lockup;
    const shpr1 = cpu.bus.readWord(memmap.scb.shpr1) catch 0;
    const route: fault_route.Taken = if (ready)
        .{ .number = fault_route.exception(kind), .priority = fault_route.priority(kind, shpr1), .escalated = false }
    else
        .{ .number = fault_route.hard_fault, .priority = fault_route.hard_fault_priority, .escalated = true };
    const r = &cpu.regs;
    try fault.orInto(cpu.bus, memmap.scb.cfsr, cause.bit());
    if (route.escalated) try fault.orInto(cpu.bus, memmap.scb.hfsr, status.Hard.forced.bit());
    r.pc = pc;
    try dispatch.enter(cpu, .{ .number = @intCast(route.number), .priority = route.priority }, pc);
}

const test_memmap = chip_root.core.memmap;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Stop = chip_root.core.cpu.cpu.Stop;

const hard_handler: u32 = fixture.base + 0x1E0;

const bus_handler: u32 = fixture.base + 0x1C0;

const busfaultena: u32 = 1 << 17;

const test_lsperr: u32 = 1 << 13;

const test_forced: u32 = 1 << 30;

const unmapped: u32 = 0x1000_0000;

const bfar: u32 = 0xE000_ED38;

/// VADD.F32 s0, s1, s2 with a deferred FP push pending into `fpcar`; the
/// lazy entry recorded `bfrdy` and `hfrdy`.
fn lazyStep(ram: *fixture.Ram, shcsr: u32, fpcar: u32, bfrdy: u1, hfrdy: u1) !?test_Stop {
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    ram.putWord(fixture.base + 5 * 4, bus_handler | 1);
    ram.putWord(test_memmap.scb.shcsr, shcsr);
    ram.putHalf(fixture.code, 0xEE30);
    ram.putHalf(fixture.code + 2, 0x0A81);
    var cpu = try fixture.boot(ram);
    cpu.fp.context.writeFpcar(fpcar);
    cpu.fp.context.fpccr.lspact = 1;
    cpu.fp.context.fpccr.bfrdy = bfrdy;
    cpu.fp.context.fpccr.hfrdy = hfrdy;
    const stop = cpu.step();
    last = cpu;
    return stop;
}

var last: test_Cpu = undefined;

test "BFRDY set: a refused deferred push is BusFault LSPERR, the FP op stacked" {
    var ram: fixture.Ram = .{};
    try std.testing.expectEqual(@as(?test_Stop, null), try lazyStep(&ram, busfaultena, unmapped, 1, 1));
    try std.testing.expectEqual(bus_handler, last.regs.pc);
    try std.testing.expectEqual(@as(u32, 5), last.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(test_lsperr, ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 0), ram.word(bfar));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.hfsr));
    try std.testing.expectEqual(@as(u1, 1), last.fp.context.fpccr.lspact);
    try std.testing.expectEqual(fixture.code, ram.word(fixture.msp_top - 8));
}

test "the RDY bit the entry recorded wins over a BUSFAULTENA cleared since" {
    var ram: fixture.Ram = .{};
    try std.testing.expectEqual(@as(?test_Stop, null), try lazyStep(&ram, 0, unmapped, 1, 1));
    try std.testing.expectEqual(bus_handler, last.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.hfsr));
}

test "BFRDY clear with HFRDY set escalates LSPERR to HardFault FORCED" {
    var ram: fixture.Ram = .{};
    try std.testing.expectEqual(@as(?test_Stop, null), try lazyStep(&ram, busfaultena, unmapped, 0, 1));
    try std.testing.expectEqual(hard_handler, last.regs.pc);
    try std.testing.expectEqual(test_lsperr, ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(test_forced, ram.word(test_memmap.scb.hfsr));
}

test "BFRDY and HFRDY both clear locks up" {
    var ram: fixture.Ram = .{};
    const stop = try lazyStep(&ram, busfaultena, unmapped, 0, 0);
    try std.testing.expect(stop != null);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.cfsr));
}

test "a push into mapped memory lands and the FP op runs" {
    var ram: fixture.Ram = .{};
    try std.testing.expectEqual(@as(?test_Stop, null), try lazyStep(&ram, busfaultena, fixture.msp_top - 0x60, 0, 0));
    try std.testing.expectEqual(fixture.code + 4, last.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u1, 0), last.fp.context.fpccr.lspact);
}
