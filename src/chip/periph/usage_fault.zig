//! Raising a UsageFault for an instruction the core refused to execute.
//!
//! An undefined encoding, a branch to an ARM-state address, a bad EXC_RETURN,
//! a coprocessor access with no coprocessor, an integer divide by zero with
//! DIV_0_TRP set, a trapped unaligned access, a stack limit overrun: each
//! latches its own UFSR bit and is taken as a UsageFault, or as HardFault with
//! HFSR.FORCED when SHCSR.USGFAULTENA is clear or the fault cannot preempt
//! (DDI0553 D1.2.11). The faulting instruction is stacked as the return
//! address. Deciding THAT an instruction faults is the core's; this file only
//! raises what the core reports.

const std = @import("std");

const fault_route = @import("fault/route.zig");
const fault_take = @import("fault/take.zig");
const memmap = @import("../core/memmap.zig");
const nvic = @import("nvic/nvic.zig");
const status = @import("fault/status.zig");

const chip_root = @import("../root.zig");
const FakeCore_mod = @import("test_fake_core.zig");

pub const Error = error{NotUsageFault};

/// Latch `cause` in UFSR and take the fault raised by the instruction at
/// `pc`. A cause from MMFSR or BFSR is refused: those have raisers of their
/// own, with their own address registers.
pub fn raise(core: anytype, controller: *nvic.Nvic, cause: status.Cause, pc: u32) !fault_route.Taken {
    if (cause.fault() != .usage_fault) return Error.NotUsageFault;
    const cfsr = core.readWord(memmap.scb.cfsr) catch 0;
    try core.writeWord(memmap.scb.cfsr, cfsr | cause.bit());
    return fault_take.take(core, controller, .usage_fault, pc);
}

const FakeCore = FakeCore_mod.FakeCore;

const test_memmap = chip_root.core.memmap;

const fault_status = chip_root.periph.fault.status;

const usage = fault_status.usage;

const test_Nvic = chip_root.periph.nvic.Nvic;

const entry: u32 = test_memmap.sram_base + 0x2000;

const table: u32 = test_memmap.sram_base + 0x6000;

const handlers: u32 = test_memmap.sram_base + 0x7000;

/// A fake core whose vector n points at `handlers + 0x10 * n`.
fn bench(shcsr: u32) !FakeCore {
    var core = FakeCore.init();
    errdefer core.deinit();
    try core.vectors(table, handlers);
    try core.writeWord(test_memmap.scb.vtor, table);
    try core.writeWord(test_memmap.scb.shcsr, shcsr);
    try core.setRegister(.sp, test_memmap.sram_base + 0x8000);
    return core;
}

test "an undefined instruction with UsageFault enabled vectors to 6" {
    var core = try bench(1 << 18);
    defer core.deinit();
    var unit = test_Nvic{};
    const taken = try usage.raise(&core, &unit, .undefinstr, entry);
    try std.testing.expectEqual(@as(u16, 6), taken.number);
    try std.testing.expect(!taken.escalated);
    try std.testing.expectEqual(handlers + 0x60, try core.register(.pc));
    try std.testing.expectEqual(@as(u32, 1 << 16), try core.readWord(test_memmap.scb.cfsr));
    try std.testing.expectEqual(entry, try core.readWord((try core.register(.sp)) + 24));
}

test "a UsageFault with USGFAULTENA clear escalates with HFSR.FORCED" {
    var core = try bench(0);
    defer core.deinit();
    var unit = test_Nvic{};
    const taken = try usage.raise(&core, &unit, .divbyzero, entry);
    try std.testing.expectEqual(@as(u16, 3), taken.number);
    try std.testing.expect(taken.escalated);
    try std.testing.expectEqual(@as(u32, 1 << 30), try core.readWord(test_memmap.scb.hfsr));
    try std.testing.expectEqual(@as(u32, 1 << 25), try core.readWord(test_memmap.scb.cfsr));
}

test "UFSR bits from earlier faults are kept" {
    var core = try bench(1 << 18);
    defer core.deinit();
    try core.writeWord(test_memmap.scb.cfsr, 1 << 17);
    var unit = test_Nvic{};
    _ = try usage.raise(&core, &unit, .nocp, entry);
    try std.testing.expectEqual(@as(u32, (1 << 17) | (1 << 19)), try core.readWord(test_memmap.scb.cfsr));
}

test "a MemManage or BusFault cause is refused and latches nothing" {
    var core = try bench(1 << 18);
    defer core.deinit();
    var unit = test_Nvic{};
    try std.testing.expectError(usage.Error.NotUsageFault, usage.raise(&core, &unit, .preciserr, entry));
    try std.testing.expectError(usage.Error.NotUsageFault, usage.raise(&core, &unit, .daccviol, entry));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(test_memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u8, 0), unit.depth);
}
