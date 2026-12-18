//! Which soak event a latched fault is (RA8EMU-186, slice 2b).
//!
//! The core sets CFSR, HFSR and SFSR when it takes a fault, and they stay
//! set until the firmware writes ones back. A soak run reads them at each
//! boundary, so a fault ends the run at the stretch it happened in. The
//! most specific cause wins: a stack-limit overflow is named before the
//! UsageFault it raises, and a configurable fault before the HardFault it
//! escalated to. A handler that clears its fault inside the same stretch
//! hides it from the soak; the report's faults line has the same view.
const std = @import("std");

const fault_status = @import("ra8_chip").periph.fault.status;
const Kind = @import("soak.zig").Kind;
const memmap = @import("ra8_chip").core.memmap;
const test_ra8_chip = @import("ra8_chip");
const test_run = @import("../run.zig");

/// SFSR, the SecureFault status word (DDI0553 D1.2.226).
pub const sfsr_address: u32 = 0xE000_EDE4;
/// The Non-secure copy of a banked SCB word sits this far above it.
pub const ns_offset: u32 = 0x2_0000;
/// The CFSR bits each security state keeps its own copy of: MMFSR, UFSR.
pub const cfsr_banked: u32 = 0xFFFF_00FF;

/// The event the words name, or null when all three are clear.
pub fn kind(latched: fault_status.Words) ?Kind {
    const cfsr = latched.cfsr;
    if (cfsr & fault_status.Cause.stkof.bit() != 0) return .stack_overflow;
    if (cfsr & fault_status.cfsr.mmfsr != 0) return .mem_manage;
    if (cfsr & fault_status.cfsr.bfsr != 0) return .bus_fault;
    if (cfsr & fault_status.cfsr.ufsr != 0) return .usage_fault;
    if (latched.sfsr != 0) return .secure_fault;
    if (latched.hfsr != 0) return .hard_fault;
    return null;
}

/// The three words as the Secure bank holds them, with a Non-secure
/// fault's banked CFSR bits folded in, the way the run report reads them.
/// `memory` is anything with `readWord(address) !u32`; `land` maps an SCB
/// address to where the backend keeps it. An unreadable word reads clear.
pub fn words(memory: anytype, land: *const fn (u32) ?u32) fault_status.Words {
    const peek = struct {
        fn at(mem: @TypeOf(memory), to: *const fn (u32) ?u32, address: u32) u32 {
            const where = to(address) orelse return 0;
            return mem.readWord(where) catch 0;
        }
    }.at;
    const cfsr_ns = peek(memory, land, memmap.scb.cfsr + ns_offset) & cfsr_banked;
    return .{
        .cfsr = peek(memory, land, memmap.scb.cfsr) | cfsr_ns,
        .hfsr = peek(memory, land, memmap.scb.hfsr),
        .sfsr = peek(memory, land, sfsr_address),
    };
}

const clocks = test_ra8_chip.periph.clocks;
const time_policy = test_run;
const soak_fault = time_policy.soak.fault;
const test_status = test_ra8_chip.periph.fault.status;
const test_Kind = time_policy.soak.Kind;

test "clear fault_words are no event" {
    try std.testing.expect(soak_fault.kind(.{}) == null);
}

test "a stack-limit overflow is named before its UsageFault and HardFault" {
    const fault_words: test_status.Words = .{
        .cfsr = test_status.Cause.stkof.bit() | test_status.Cause.undefinstr.bit(),
        .hfsr = test_status.Hard.forced.bit(),
    };
    try std.testing.expectEqual(test_Kind.stack_overflow, soak_fault.kind(fault_words).?);
}

test "each configurable fault is named before the HardFault it escalated to" {
    const forced = test_status.Hard.forced.bit();
    try std.testing.expectEqual(
        test_Kind.mem_manage,
        soak_fault.kind(.{ .cfsr = test_status.Cause.daccviol.bit(), .hfsr = forced }).?,
    );
    try std.testing.expectEqual(
        test_Kind.bus_fault,
        soak_fault.kind(.{ .cfsr = test_status.Cause.preciserr.bit(), .hfsr = forced }).?,
    );
    try std.testing.expectEqual(
        test_Kind.usage_fault,
        soak_fault.kind(.{ .cfsr = test_status.Cause.divbyzero.bit(), .hfsr = forced }).?,
    );
    try std.testing.expectEqual(test_Kind.secure_fault, soak_fault.kind(.{ .sfsr = 1, .hfsr = forced }).?);
    try std.testing.expectEqual(test_Kind.hard_fault, soak_fault.kind(.{ .hfsr = test_status.Hard.vecttbl.bit() }).?);
}

const Fake = struct {
    cfsr: u32 = 0,
    cfsr_ns: u32 = 0,
    hfsr: u32 = 0,

    pub fn readWord(self: *const Fake, address: u32) error{Unmapped}!u32 {
        return switch (address) {
            test_ra8_chip.core.memmap.scb.cfsr => self.cfsr,
            test_ra8_chip.core.memmap.scb.cfsr + soak_fault.ns_offset => self.cfsr_ns,
            test_ra8_chip.core.memmap.scb.hfsr => self.hfsr,
            else => error.Unmapped,
        };
    }
};

fn test_same(address: u32) ?u32 {
    return address;
}

test "the fault_words fold in a Non-secure fault's banked bits and read the unreadable as clear" {
    const memory: Fake = .{
        .cfsr = test_status.Cause.preciserr.bit(),
        .cfsr_ns = test_status.Cause.stkof.bit() | test_status.Cause.preciserr.bit(),
        .hfsr = test_status.Hard.forced.bit(),
    };
    const fault_words = soak_fault.words(&memory, &test_same);
    try std.testing.expectEqual(test_status.Cause.preciserr.bit() | test_status.Cause.stkof.bit(), fault_words.cfsr);
    try std.testing.expectEqual(test_status.Hard.forced.bit(), fault_words.hfsr);
    try std.testing.expectEqual(@as(u32, 0), fault_words.sfsr);
    try std.testing.expectEqual(test_Kind.stack_overflow, soak_fault.kind(fault_words).?);
}

test "an armed soak stops on a fault and names it" {
    var state = time_policy.soak.Soak{ .armed = true };
    state.note(soak_fault.kind(.{ .cfsr = test_status.Cause.stkof.bit() }).?, 7_200_000_000_000);
    var buffer: [96]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buffer);
    try state.line(&stream);
    try std.testing.expectEqualStrings(
        "soak: stopped on stack overflow (UsageFault STKOF) at 7200.000000000 s virtual, core 0\n",
        stream.buffered(),
    );
}
