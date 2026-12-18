//! The execution priority a fault is weighed against.
//!
//! On silicon a synchronous fault preempts only when it is more urgent than
//! the execution priority, and that is not just the innermost active
//! handler's priority. PRIMASK boosts it to 0, and a non-zero BASEPRI to
//! its own value when that is more urgent. So a BusFault or MemManage raised
//! under `cpsid i`, or with BASEPRI at or above the fault's priority,
//! escalates to HardFault even from Thread mode.
//!
//! FAULTMASK is deliberately left out. It boosts to -1, which no u8
//! priority can say, and at -1 even HardFault cannot be taken: the core
//! locks up. Lockup belongs to the core, so a fault under FAULTMASK is
//! weighed here as if FAULTMASK were clear.
const std = @import("std");

const chip_root = @import("../root.zig");

/// PRIMASK bit 0.
const primask_pm: u32 = 1 << 0;

/// The execution priority for a handler at `running` (null in Thread mode)
/// once PRIMASK and BASEPRI are applied. Null means nothing boosts it, so
/// any enabled fault can be taken.
pub fn boosted(running: ?u8, primask: u32, basepri: u32) ?u8 {
    if (primask & primask_pm != 0) return 0;
    const base: u8 = @truncate(basepri);
    if (base == 0) return running;
    const level = running orelse return base;
    return @min(level, base);
}

/// `boosted` for a live core. A mask register the backend cannot read is
/// taken as clear, which is what it reads as out of reset.
pub fn current(core: anytype, running: ?u8) ?u8 {
    const primask = core.register(.primask) catch 0;
    const basepri = core.register(.basepri) catch 0;
    return boosted(running, primask, basepri);
}

const mod = @This();

test "nothing boosts thread mode with both masks clear" {
    try std.testing.expectEqual(@as(?u8, null), mod.boosted(null, 0, 0));
}

test "the active handler's priority stands with both masks clear" {
    try std.testing.expectEqual(@as(?u8, 0x40), mod.boosted(0x40, 0, 0));
}

test "PRIMASK boosts to zero from thread mode and from a handler" {
    try std.testing.expectEqual(@as(?u8, 0), mod.boosted(null, 1, 0));
    try std.testing.expectEqual(@as(?u8, 0), mod.boosted(0x80, 1, 0x20));
}

test "PRIMASK reads only bit zero" {
    try std.testing.expectEqual(@as(?u8, null), mod.boosted(null, 0xFFFF_FFFE, 0));
}

test "BASEPRI boosts thread mode to its own value" {
    try std.testing.expectEqual(@as(?u8, 0x60), mod.boosted(null, 0, 0x60));
}

test "BASEPRI only boosts when it is more urgent than the handler" {
    try std.testing.expectEqual(@as(?u8, 0x20), mod.boosted(0x80, 0, 0x20));
    try std.testing.expectEqual(@as(?u8, 0x20), mod.boosted(0x20, 0, 0x80));
}

test "a boosted priority makes an enabled fault escalate" {
    const route = chip_root.periph.fault.status.route;
    const shpr1: u32 = 0x0000_4000; // BusFault at 0x40
    const taken = route.route(.bus_fault, 1 << 17, shpr1, mod.boosted(null, 0, 0x40));
    try std.testing.expect(taken.escalated);
    const free = route.route(.bus_fault, 1 << 17, shpr1, mod.boosted(null, 0, 0x80));
    try std.testing.expect(!free.escalated);
}
