//! Raising a BusFault for an access the bus refused.
//!
//! A load or store the bus cannot complete is a precise data BusFault:
//! BFSR.PRECISERR, with BFARVALID and BFAR holding the address it went for.
//! A refused instruction fetch is IBUSERR and leaves BFAR alone, because the
//! faulting PC already says where (DDI0553 D1.2.11, D1.2.6). The fault is
//! then taken like any configurable one: its own vector while
//! SHCSR.BUSFAULTENA stands and it can preempt what is running, HardFault
//! with HFSR.FORCED otherwise. src/chip/periph/fault/route.zig decides which.
//!
//! A precise fault stacks the faulting instruction as the return address, so
//! a handler that fixes the cause and returns retries the access.
//!
//!   BFAR 0xE000_ED38 (DDI0553 D1.2.6)

const std = @import("std");

const fault_route = @import("fault/route.zig");
const fault_take = @import("fault/take.zig");
const memmap = @import("../core/memmap.zig");
const nvic = @import("nvic/nvic.zig");
const status = @import("fault/status.zig");

const chip_root = @import("../root.zig");
const FakeCore_mod = @import("test_fake_core.zig");

pub const bfar: u32 = 0xE000_ED38;

/// What a run that raises BusFaults did with them, for the caller to read.
pub const Tally = struct {
    raised: u32 = 0,
    escalated: u32 = 0,
};

/// What the refused access was.
pub const Kind = enum { read, write, fetch };

/// What the fault puts in CFSR and BFAR.
pub const Latch = struct {
    cfsr: u32,
    /// The address for BFAR, or null when the fault leaves it alone.
    address: ?u32,
};

pub fn latch(kind: Kind, address: u32) Latch {
    return switch (kind) {
        .read, .write => .{
            .cfsr = status.Cause.preciserr.bit() | status.Cause.bfarvalid.bit(),
            .address = address,
        },
        .fetch => .{ .cfsr = status.Cause.ibuserr.bit(), .address = null },
    };
}

/// Latch the status, route the fault and enter its handler, with `pc` the
/// faulting instruction. Returns where it went.
pub fn raise(
    core: anytype,
    controller: *nvic.Nvic,
    kind: Kind,
    address: u32,
    pc: u32,
) !fault_route.Taken {
    const owed = latch(kind, address);
    const cfsr = core.readWord(memmap.scb.cfsr) catch 0;
    try core.writeWord(memmap.scb.cfsr, cfsr | owed.cfsr);
    if (owed.address) |at| try core.writeWord(bfar, at);
    return fault_take.take(core, controller, .bus_fault, pc);
}

const test_memmap = chip_root.core.memmap;

const bus = @This();

const test_Nvic = chip_root.periph.nvic.Nvic;

const FakeCore = FakeCore_mod.FakeCore;

/// Vector n at 0x2200_0000 points to 0x2200_1000 + 0x100 * n.
fn bench() !FakeCore {
    var core = FakeCore.init();
    errdefer core.deinit();
    try core.writeWord(test_memmap.scb.vtor, 0x2200_0000);
    var number: u32 = 0;
    while (number < 16) : (number += 1) {
        try core.writeWord(0x2200_0000 + 4 * number, 0x2200_1000 + 0x100 * number + 1);
    }
    try core.setRegister(.sp, 0x2200_8000);
    return core;
}

const busfaultena: u32 = 1 << 17;

const fault_pc: u32 = 0x2200_0400;

test "a refused load latches PRECISERR and BFARVALID with the address" {
    const owed = bus.latch(.read, 0x6000_0010);
    try std.testing.expectEqual(@as(u32, (1 << 9) | (1 << 15)), owed.cfsr);
    try std.testing.expectEqual(@as(?u32, 0x6000_0010), owed.address);
    try std.testing.expectEqual(owed.cfsr, bus.latch(.write, 0).cfsr);
}

test "a refused fetch latches IBUSERR and leaves BFAR alone" {
    const owed = bus.latch(.fetch, 0x6000_0010);
    try std.testing.expectEqual(@as(u32, 1 << 8), owed.cfsr);
    try std.testing.expect(owed.address == null);
}

test "an enabled BusFault vectors to exception 5 with BFAR set" {
    var core = try bench();
    defer core.deinit();
    try core.writeWord(test_memmap.scb.shcsr, busfaultena);
    var unit = test_Nvic{};
    const taken = try bus.raise(&core, &unit, .write, 0x6000_0010, fault_pc);
    try std.testing.expectEqual(@as(u16, 5), taken.number);
    try std.testing.expect(!taken.escalated);
    try std.testing.expectEqual(@as(u32, 0x2200_1500), try core.register(.pc));
    try std.testing.expectEqual(@as(u32, 0x6000_0010), try core.readWord(bus.bfar));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(test_memmap.scb.hfsr));
    // The faulting instruction is the stacked return address.
    const sp = try core.register(.sp);
    try std.testing.expectEqual(fault_pc, try core.readWord(sp + 24));
}

test "a disabled BusFault escalates to HardFault with FORCED and keeps BFSR" {
    var core = try bench();
    defer core.deinit();
    var unit = test_Nvic{};
    const taken = try bus.raise(&core, &unit, .read, 0x6000_0020, fault_pc);
    try std.testing.expectEqual(@as(u16, 3), taken.number);
    try std.testing.expect(taken.escalated);
    try std.testing.expectEqual(@as(u32, 0x2200_1300), try core.register(.pc));
    try std.testing.expectEqual(@as(u32, 1 << 30), try core.readWord(test_memmap.scb.hfsr));
    try std.testing.expectEqual(@as(u32, (1 << 9) | (1 << 15)), try core.readWord(test_memmap.scb.cfsr));
}

test "a BusFault inside a handler it cannot preempt escalates" {
    var core = try bench();
    defer core.deinit();
    try core.writeWord(test_memmap.scb.shcsr, busfaultena);
    try core.writeWord(test_memmap.scb.shpr1, 0x0000_8000);
    var unit = test_Nvic{};
    unit.active[0] = .{ .number = 16, .priority = 0x40 };
    unit.depth = 1;
    const taken = try bus.raise(&core, &unit, .write, 0x6000_0030, fault_pc);
    try std.testing.expect(taken.escalated);
    try std.testing.expectEqual(@as(u16, 3), taken.number);
}

test {
    _ = fault_route;
}
