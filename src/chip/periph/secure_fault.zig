//! Raising a SecureFault for a violation of the Security Extension.
//!
//! SecureFault is exception 7, with its own status register, SFSR, and its
//! own address register, SFAR. The causes are an invalid entry point from
//! Non-secure state (INVEP, a branch into Secure memory that is not an SG in
//! an NSC region), an invalid integrity signature or EXC_RETURN on an
//! exception return (INVIS, INVER), a Non-secure access to Secure memory
//! (AUVIOL), a branch to Non-secure code that did not say so (INVTRAN), and
//! the two lazy state errors (LSPERR, LSERR). An attribution violation and a
//! lazy state preservation error also latch SFAR with SFARVALID.
//!
//! It is taken like the other configurable faults: its own vector while
//! SHCSR.SECUREFAULTENA stands and it can preempt, HardFault with
//! HFSR.FORCED otherwise. Deciding that an access or a branch violates
//! attribution needs the core's security state (RA8EMU-41); this file only
//! raises what that check reports.
//!
//!   SFSR 0xE000_EDE4  SFAR 0xE000_EDE8  (Armv8-M ARM, D1.2.x)

const std = @import("std");

const fault_clear = @import("fault/clear.zig");
const fault_route = @import("fault/route.zig");
const fault_take = @import("fault/take.zig");
const nvic = @import("nvic/nvic.zig");

const chip_root = @import("../root.zig");
const FakeCore_mod = @import("test_fake_core.zig");

pub const sfsr: u32 = fault_clear.sfsr;
pub const sfar: u32 = 0xE000_EDE8;

/// An SFSR cause, valued by its bit position.
pub const Cause = enum(u3) {
    invep = 0,
    invis = 1,
    inver = 2,
    auviol = 3,
    invtran = 4,
    lsperr = 5,
    lserr = 7,

    pub fn bit(self: Cause) u32 {
        return @as(u32, 1) << @backingInt(self);
    }

    /// Whether this cause reports the address it went for in SFAR.
    pub fn hasAddress(self: Cause) bool {
        return self == .auviol or self == .lsperr;
    }
};

/// SFSR.SFARVALID: SFAR holds the address of the latest violation.
pub const sfarvalid: u32 = 1 << 6;

/// Every SFSR bit that is defined. Each is write-one-to-clear, through
/// src/chip/periph/fault/clear.zig.
pub const defined: u32 = 0xFF;

/// What a SecureFault leaves in SFSR, and in SFAR when there is one.
pub const Owed = struct { sfsr: u32, address: ?u32 };

/// The status `cause` latches. `address` is used only by the causes that
/// report one; for the rest it is ignored.
pub fn latch(cause: Cause, address: u32) Owed {
    if (!cause.hasAddress()) return .{ .sfsr = cause.bit(), .address = null };
    return .{ .sfsr = cause.bit() | sfarvalid, .address = address };
}

/// Latch `cause` and take the fault raised by the instruction at `pc`.
pub fn raise(
    core: anytype,
    controller: *nvic.Nvic,
    cause: Cause,
    address: u32,
    pc: u32,
) !fault_route.Taken {
    const owed = latch(cause, address);
    const was = core.readWord(sfsr) catch 0;
    try core.writeWord(sfsr, was | owed.sfsr);
    if (owed.address) |at| try core.writeWord(sfar, at);
    return fault_take.take(core, controller, .secure_fault, pc);
}

const FakeCore = FakeCore_mod.FakeCore;

const memmap = chip_root.core.memmap;

const fault_status = chip_root.periph.fault.status;

const secure = fault_status.secure;

const route = fault_status.route;

const test_Nvic = chip_root.periph.nvic.Nvic;

const entry: u32 = memmap.sram_base + 0x2000;

const table: u32 = memmap.sram_base + 0x6000;

const handlers: u32 = memmap.sram_base + 0x7000;

const securefaultena: u32 = 1 << 19;

/// A fake core whose vector n points at `handlers + 0x10 * n`.
fn bench(shcsr: u32) !FakeCore {
    var core = FakeCore.init();
    errdefer core.deinit();
    try core.vectors(table, handlers);
    try core.writeWord(memmap.scb.vtor, table);
    try core.writeWord(memmap.scb.shcsr, shcsr);
    try core.setRegister(.sp, memmap.sram_base + 0x8000);
    return core;
}

test "SecureFault is exception 7, enabled by SHCSR bit 19, priority SHPR1 byte 3" {
    try std.testing.expectEqual(@as(u16, 7), route.exception(.secure_fault));
    try std.testing.expectEqual(securefaultena, route.enable(.secure_fault));
    try std.testing.expectEqual(@as(u8, 0xA0), route.priority(.secure_fault, 0xA000_0000));
}

test "an attribution violation latches AUVIOL, SFARVALID and SFAR" {
    const owed = secure.latch(.auviol, 0x2200_0040);
    try std.testing.expectEqual(@as(u32, (1 << 3) | (1 << 6)), owed.sfsr);
    try std.testing.expectEqual(@as(?u32, 0x2200_0040), owed.address);
}

test "an invalid entry point leaves SFAR alone" {
    const owed = secure.latch(.invep, 0x1234);
    try std.testing.expectEqual(@as(u32, 1 << 0), owed.sfsr);
    try std.testing.expectEqual(@as(?u32, null), owed.address);
}

test "an enabled SecureFault vectors to 7 with the instruction stacked" {
    var core = try bench(securefaultena);
    defer core.deinit();
    var unit = test_Nvic{};
    const taken = try secure.raise(&core, &unit, .auviol, 0x2200_0040, entry);
    try std.testing.expectEqual(@as(u16, 7), taken.number);
    try std.testing.expect(!taken.escalated);
    try std.testing.expectEqual(handlers + 0x70, try core.register(.pc));
    try std.testing.expectEqual(@as(u32, (1 << 3) | (1 << 6)), try core.readWord(secure.sfsr));
    try std.testing.expectEqual(@as(u32, 0x2200_0040), try core.readWord(secure.sfar));
    try std.testing.expectEqual(entry, try core.readWord((try core.register(.sp)) + 24));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(memmap.scb.cfsr));
}

test "a disabled SecureFault escalates with HFSR.FORCED and keeps SFSR" {
    var core = try bench(0);
    defer core.deinit();
    var unit = test_Nvic{};
    const taken = try secure.raise(&core, &unit, .invtran, 0, entry);
    try std.testing.expectEqual(@as(u16, 3), taken.number);
    try std.testing.expect(taken.escalated);
    try std.testing.expectEqual(@as(u32, 1 << 30), try core.readWord(memmap.scb.hfsr));
    try std.testing.expectEqual(@as(u32, 1 << 4), try core.readWord(secure.sfsr));
}
