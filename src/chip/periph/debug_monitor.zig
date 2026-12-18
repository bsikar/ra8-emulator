//! DebugMonitor, exception 12, as the interrupt controller takes it.
//!
//! With halting debug off and DEMCR.MON_EN set, the debug core turns an FPB
//! or DWT event into DEMCR.MON_PEND and latches DFSR (src/session/step_hook.zig).
//! This file is the controller's half: MON_PEND with MON_EN is a pending
//! exception 12 at SHPR3 PRI_12, entry clears MON_PEND, and SHCSR.MONITORACT
//! is set while the handler runs (DDI0553 B3.6, D1.2.42).

const std = @import("std");

const Candidate = @import("candidate.zig").Candidate;
const dcb = @import("dcb.zig");
const memmap = @import("../core/memmap.zig");

const chip_root = @import("../root.zig");
const FakeCore_mod = @import("test_fake_core.zig");

/// The DebugMonitor exception number.
pub const number: u16 = 12;
/// SHCSR.MONITORACT: DebugMonitor is active.
const shcsr_monitoract: u32 = 1 << 8;

/// DebugMonitor as a candidate when DEMCR has both MON_EN and MON_PEND set.
pub fn pending(core: anytype) !?Candidate {
    const demcr = try core.readWord(memmap.scb.demcr);
    const wanted = dcb.demcr_bits.mon_en | dcb.demcr_bits.mon_pend;
    if (demcr & wanted != wanted) return null;
    const shpr3 = try core.readWord(memmap.scb.shpr3);
    return .{ .number = number, .priority = @truncate(shpr3) };
}

/// Entry takes the pend: clear DEMCR.MON_PEND.
pub fn clear(core: anytype) !void {
    const demcr = try core.readWord(memmap.scb.demcr);
    try core.writeWord(memmap.scb.demcr, demcr & ~dcb.demcr_bits.mon_pend);
}

/// Set or clear SHCSR.MONITORACT on entry and return.
pub fn setActive(core: anytype, active: bool) !void {
    const shcsr = try core.readWord(memmap.scb.shcsr);
    const next = if (active) shcsr | shcsr_monitoract else shcsr & ~shcsr_monitoract;
    try core.writeWord(memmap.scb.shcsr, next);
}

const FakeCore = FakeCore_mod.FakeCore;

const test_memmap = chip_root.core.memmap;

const debug_monitor = @This();

const Nvic = chip_root.periph.nvic.Nvic;

const entry: u32 = test_memmap.sram_base + 0x2000;

const table: u32 = test_memmap.sram_base + 0x6000;

const handlers: u32 = test_memmap.sram_base + 0x7000;

const test_mon_en: u32 = 1 << 16;

const test_mon_pend: u32 = 1 << 17;

/// A fake core whose vector n points at `handlers + 0x10 * n`, sitting at
/// the entry, with DEMCR set to `demcr`.
fn bench(demcr: u32) !FakeCore {
    var core = FakeCore.init();
    errdefer core.deinit();
    try core.vectors(table, handlers);
    try core.writeWord(test_memmap.scb.vtor, table);
    try core.writeWord(test_memmap.scb.demcr, demcr);
    try core.setRegister(.sp, test_memmap.sram_base + 0x8000);
    try core.setRegister(.pc, entry);
    return core;
}

test "MON_PEND with MON_EN enters DebugMonitor, clears the pend and sets MONITORACT" {
    var core = try bench(test_mon_en | test_mon_pend);
    defer core.deinit();
    var unit = Nvic{};
    try std.testing.expectEqual(@as(?u16, debug_monitor.number), try unit.dispatch(&core));
    try std.testing.expectEqual(handlers + 0x10 * debug_monitor.number, try core.register(.pc));
    try std.testing.expectEqual(test_mon_en, try core.readWord(test_memmap.scb.demcr));
    try std.testing.expect(try core.readWord(test_memmap.scb.shcsr) & debug_monitor.shcsr_monitoract != 0);
}

test "MON_PEND without MON_EN is not taken" {
    var core = try bench(test_mon_pend);
    defer core.deinit();
    var unit = Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try unit.dispatch(&core));
    try std.testing.expectEqual(test_mon_pend, try core.readWord(test_memmap.scb.demcr));
}

test "DebugMonitor under PRIMASK stays pending" {
    var core = try bench(test_mon_en | test_mon_pend);
    defer core.deinit();
    try core.setRegister(.primask, 1);
    var unit = Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try unit.dispatch(&core));
    try std.testing.expectEqual(test_mon_en | test_mon_pend, try core.readWord(test_memmap.scb.demcr));
}

test "pending reads PRI_12 from the low byte of SHPR3" {
    var core = try bench(test_mon_en | test_mon_pend);
    defer core.deinit();
    try core.writeWord(test_memmap.scb.shpr3, 0x00C0_0060);
    const candidate = (try debug_monitor.pending(&core)) orelse return error.NotPending;
    try std.testing.expectEqual(@as(u8, 0x60), candidate.priority);
    try debug_monitor.setActive(&core, true);
    try debug_monitor.setActive(&core, false);
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(test_memmap.scb.shcsr));
}
