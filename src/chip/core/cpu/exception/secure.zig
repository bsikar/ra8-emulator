//! Taking a SecureFault on the Zig core (RA8EMU-358).
//!
//! src/chip/periph/secure_fault.zig says what each cause latches; this file does
//! the rest the way src/chip/core/cpu/exception/fault.zig does for UsageFault:
//! routes exception 7 against SHCSR.SECUREFAULTENA, SHPR1.PRI_7 and the
//! execution priority (src/chip/periph/fault/route.zig), owes HFSR.FORCED when
//! it escalates to HardFault, reports lockup when even HardFault cannot
//! preempt, and enters the handler with the faulting instruction stacked as
//! the return address. SFSR is latched either way, so a HardFault handler
//! can still read the cause. SFAR is written only for the causes that
//! report an address, together with SFARVALID.
const std = @import("std");

const active = @import("active.zig");
const bus = @import("../bus.zig");
const Cpu = @import("../cpu.zig").Cpu;
const dispatch = @import("dispatch.zig");
const fault = @import("fault.zig");
const fault_route = @import("../../../periph/fault/route.zig");
const memmap = @import("../../memmap.zig");
const secure_fault = @import("../../../periph/secure_fault.zig");
const status = @import("../../../periph/fault/status.zig");
const target = @import("target.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

pub const Error = fault.Error;
pub const Cause = secure_fault.Cause;

/// Raise a SecureFault for `cause`, which the instruction at `pc` caused.
/// `address` is what AUVIOL and LSPERR report in SFAR; the other causes
/// ignore it.
pub fn raise(cpu: *Cpu, cause: Cause, pc: u32, address: u32) Error!void {
    const which = try latch(cpu, cause, address);
    cpu.regs.pc = pc;
    try dispatch.enter(cpu, which, pc);
}

/// INVER for an exception return that refused `value` (RA8EMU-472): a
/// Non-secure handler returned with EXC_RETURN.ES set. As for INVPC
/// (fault.invalidReturn), the handler is no longer active, its frame stays
/// on the stack, and the SecureFault is tail-chained in the state it is taken to with LR set to
/// 0xF000_0000 + EXC_RETURN.
pub fn invalidReturn(cpu: *Cpu, value: u32) Error!void {
    return chainReturn(cpu, .inver, value);
}

/// INVIS for a return that found the integrity signature corrupted
/// (RA8EMU-411). Nothing came off the stack, so the callee frame stays
/// where the return found it and the fault is chained the same way.
pub fn invalidIntegrity(cpu: *Cpu, value: u32) Error!void {
    return chainReturn(cpu, .invis, value);
}

/// Deactivate the returning handler, latch `cause`, and tail-chain the
/// SecureFault over the frame the return left in place.
fn chainReturn(cpu: *Cpu, cause: Cause, value: u32) Error!void {
    try dispatch.left(cpu);
    const which = try latch(cpu, cause, 0);
    // A tail-chain keeps the frame where it is but not the state: the fault
    // runs in the state it is taken to, so VTOR and the stacks are its own.
    const to_secure = target.secure(cpu, which.number);
    cpu.banked.switchTo(&cpu.regs, if (to_secure) .secure else .non_secure);
    try dispatch.chain(cpu, which, 0xF000_0000 +% value);
}

/// Route the fault, latch SFSR (and SFAR), owe HFSR.FORCED when it
/// escalates, and say which exception to enter.
fn latch(cpu: *Cpu, cause: Cause, address: u32) Error!active.Entry {
    const r = &cpu.regs;
    const level = active.executionPriority(&cpu.active, r.primask, r.basepri, r.faultmask, dispatch.prigroup(cpu.bus));
    const route = fault_route.route(
        .secure_fault,
        cpu.bus.readWord(memmap.scb.shcsr) catch 0,
        cpu.bus.readWord(memmap.scb.shpr1) catch 0,
        fault.running(level),
    );
    if (route.escalated and (level < 0 or fault.inHardFaultOrNmi(cpu))) return error.Lockup;
    const owed = secure_fault.latch(cause, address);
    try fault.orInto(cpu.bus, secure_fault.sfsr, owed.sfsr);
    if (owed.address) |at| try putWord(cpu.bus, secure_fault.sfar, at);
    if (route.escalated) try fault.orInto(cpu.bus, memmap.scb.hfsr, status.Hard.forced.bit());
    return .{ .number = @intCast(route.number), .priority = route.priority };
}

/// Write a 32-bit SecureFault register, propagating bus errors.
fn putWord(on: bus.Bus, address: u32, value: u32) bus.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try on.write(address, &bytes);
}

const test_memmap = chip_root.core.memmap;

const test_secure = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const secure_handler: u32 = fixture.base + 0x1C0;

const hard_handler: u32 = fixture.base + 0x1E0;

const securefaultena: u32 = 1 << 19;

const test_sfsr: u32 = 0xE000_EDE4;

const test_sfar: u32 = 0xE000_EDE8;

const invep: u32 = 1 << 0;

const auviol: u32 = 1 << 3;

const sfarvalid: u32 = 1 << 6;

const test_forced: u32 = 1 << 30;

fn booted(ram: *fixture.Ram) !test_Cpu {
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    ram.putWord(fixture.base + 7 * 4, secure_handler | 1);
    return fixture.boot(ram);
}

fn ipsr(cpu: *const test_Cpu) u32 {
    return cpu.regs.xpsr & 0x1FF;
}

test "INVEP is taken as SecureFault when SECUREFAULTENA is set" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, securefaultena);
    var cpu = try booted(&ram);
    try test_secure.raise(&cpu, .invep, fixture.code, 0);
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), ipsr(&cpu));
    try std.testing.expectEqual(invep, ram.word(test_sfsr));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_sfar));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.hfsr));
    // The faulting instruction is the stacked return address.
    try std.testing.expectEqual(fixture.code, ram.word(cpu.regs.sp() + 24));
}

test "with SECUREFAULTENA clear it escalates to HardFault and keeps SFSR" {
    var ram: fixture.Ram = .{};
    var cpu = try booted(&ram);
    try test_secure.raise(&cpu, .invep, fixture.code, 0);
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 3), ipsr(&cpu));
    try std.testing.expectEqual(invep, ram.word(test_sfsr));
    try std.testing.expectEqual(test_forced, ram.word(test_memmap.scb.hfsr));
}

test "AUVIOL reports its address in SFAR with SFARVALID" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, securefaultena);
    var cpu = try booted(&ram);
    try test_secure.raise(&cpu, .auviol, fixture.code, 0x1000_0040);
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(auviol | sfarvalid, ram.word(test_sfsr));
    try std.testing.expectEqual(@as(u32, 0x1000_0040), ram.word(test_sfar));
}

test "a SecureFault that cannot preempt from HardFault is lockup" {
    var ram: fixture.Ram = .{};
    var cpu = try booted(&ram);
    try test_secure.raise(&cpu, .invep, fixture.code, 0);
    try std.testing.expectError(error.Lockup, test_secure.raise(&cpu, .invep, hard_handler, 0));
}

const DenySfar = struct {
    ram: *fixture.Ram,

    fn view(self: *DenySfar) chip_root.core.cpu.bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) chip_root.core.cpu.bus.Error!void {
        const self: *DenySfar = @ptrCast(@alignCast(ctx));
        return self.ram.view().read(address, into);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) chip_root.core.cpu.bus.Error!void {
        const self: *DenySfar = @ptrCast(@alignCast(ctx));
        if (address == test_sfar) return error.Unmapped;
        return self.ram.view().write(address, bytes);
    }
};

test "a refused SFAR write propagates Unmapped instead of swallowing it" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, securefaultena);
    var deny: DenySfar = .{ .ram = &ram };
    var cpu = try booted(&ram);
    cpu.bus = deny.view();
    try std.testing.expectError(error.Unmapped, test_secure.raise(&cpu, .auviol, fixture.code, 0x1000_0040));
}
