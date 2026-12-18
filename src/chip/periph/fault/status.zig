//! The fault status words, bit by bit: what CFSR and HFSR can say.
//!
//! CFSR at 0xE000_ED28 is three status registers in one word (DDI0553
//! D1.2.11): MMFSR in the low byte for MemManage, BFSR in the next byte for
//! BusFault, UFSR in the top half for UsageFault. HFSR at 0xE000_ED2C says
//! why a HardFault was taken (D1.2.12). Every bit in both is set by the
//! core when the fault happens and cleared by the firmware writing a one
//! to it.
//!
//! Each core has its own pair, reached through its own PPB, so a fault on
//! CPU1 never shows in CPU0's CFSR. Today the emulator sets only the
//! MemManage bits an MPU-refused access raises (src/chip/periph/mpu/) and
//! HFSR.FORCED when that fault escalates. This file is the one table every
//! later cause is set from and decoded by, so a cause is named once and a
//! handler's dump and the run report read the word the same way.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

const chip_root = @import("../../root.zig");

/// How a store to CFSR or HFSR clears the bits it wrote ones to. Reached
/// through here so the status words and their write rule are one name.
pub const clear = @import("clear.zig");

/// Where a configurable fault is taken, and when it escalates.
pub const route = @import("route.zig");

/// Raising a BusFault for an access the bus refused.
pub const bus = @import("../bus_fault.zig");

/// The execution priority after PRIMASK and BASEPRI. src/chip/periph/exec_priority.zig.
pub const exec = @import("../exec_priority.zig");

/// Raising a SecureFault. src/chip/periph/secure_fault.zig.
pub const secure = @import("../secure_fault.zig");

/// Raising a UsageFault. src/chip/periph/usage_fault.zig.
pub const usage = @import("../usage_fault.zig");

/// A CFSR cause, valued by its bit position. Positions not listed are
/// reserved and read as zero on silicon.
pub const Cause = enum(u5) {
    // MMFSR, MemManage.
    iaccviol = 0,
    daccviol = 1,
    munstkerr = 3,
    mstkerr = 4,
    mlsperr = 5,
    mmarvalid = 7,
    // BFSR, BusFault.
    ibuserr = 8,
    preciserr = 9,
    impreciserr = 10,
    unstkerr = 11,
    stkerr = 12,
    lsperr = 13,
    bfarvalid = 15,
    // UFSR, UsageFault.
    undefinstr = 16,
    invstate = 17,
    invpc = 18,
    nocp = 19,
    stkof = 20,
    unaligned = 24,
    divbyzero = 25,

    pub fn bit(self: Cause) u32 {
        return @as(u32, 1) << @backingInt(self);
    }

    /// The fault this cause belongs to.
    pub fn fault(self: Cause) Fault {
        const at = @backingInt(self);
        if (at < 8) return .mem_manage;
        if (at < 16) return .bus_fault;
        return .usage_fault;
    }
};

pub const Fault = enum { mem_manage, bus_fault, usage_fault, secure_fault };

/// An HFSR cause, valued by its bit position.
pub const Hard = enum(u5) {
    /// A vector table read failed while taking an exception.
    vecttbl = 1,
    /// A configurable fault was disabled or outranked and escalated.
    forced = 30,
    /// A debug event arrived with halting debug off.
    debugevt = 31,

    pub fn bit(self: Hard) u32 {
        return @as(u32, 1) << @backingInt(self);
    }
};

pub const cfsr = struct {
    pub const mmfsr: u32 = 0x0000_00FF;
    pub const bfsr: u32 = 0x0000_FF00;
    pub const ufsr: u32 = 0xFFFF_0000;
    /// Every bit a cause names; the rest of the word is reserved.
    pub const defined: u32 = maskOf(Cause);
};

pub const hfsr = struct {
    pub const defined: u32 = maskOf(Hard);
};

pub const Causes = Bounded(Cause, @typeInfo(Cause).@"enum".field_names.len);
pub const HardCauses = Bounded(Hard, @typeInfo(Hard).@"enum".field_names.len);

/// The causes a CFSR word reports, lowest bit first. Reserved bits are
/// dropped rather than named.
pub fn decode(word: u32) Causes {
    var found = Causes{};
    inline for (@typeInfo(Cause).@"enum".field_values) |value| {
        const cause: Cause = @fromBackingInt(@intCast(value));
        if (word & cause.bit() != 0) found.appendAssumeCapacity(cause);
    }
    return found;
}

/// The causes an HFSR word reports, lowest bit first.
fn decodeHard(word: u32) HardCauses {
    var found = HardCauses{};
    inline for (@typeInfo(Hard).@"enum".field_values) |value| {
        const cause: Hard = @fromBackingInt(@intCast(value));
        if (word & cause.bit() != 0) found.appendAssumeCapacity(cause);
    }
    return found;
}

/// The three fault status words as a run left them.
pub const Words = struct { cfsr: u32 = 0, hfsr: u32 = 0, sfsr: u32 = 0 };

/// One report line naming every cause the words hold, and nothing when all
/// three are clear, so a run that never faulted prints what it always did.
pub fn line(out: anytype, words: Words) !void {
    if (words.cfsr | words.hfsr | words.sfsr == 0) return;
    try out.print("faults: CFSR 0x{X:0>8}", .{words.cfsr});
    for (decode(words.cfsr).constSlice()) |cause| {
        try out.print(" {s}", .{@tagName(cause)});
    }
    try out.print(", HFSR 0x{X:0>8}", .{words.hfsr});
    for (decodeHard(words.hfsr).constSlice()) |cause| {
        try out.print(" {s}", .{@tagName(cause)});
    }
    try out.print(", SFSR 0x{X:0>8}\n", .{words.sfsr});
}

fn maskOf(comptime E: type) u32 {
    var mask: u32 = 0;
    inline for (@typeInfo(E).@"enum".field_values) |value| {
        mask |= @as(u32, 1) << value;
    }
    return mask;
}

const status = @This();

const mpu_fault = chip_root.periph.mpu.fault;

const escalate = chip_root.periph.mpu.escalate;

test "every CFSR cause sits on its DDI0553 D1.2.11 bit" {
    const Pin = struct { cause: status.Cause, word: u32 };
    const pins = [_]Pin{
        .{ .cause = .iaccviol, .word = 0x0000_0001 },
        .{ .cause = .daccviol, .word = 0x0000_0002 },
        .{ .cause = .munstkerr, .word = 0x0000_0008 },
        .{ .cause = .mstkerr, .word = 0x0000_0010 },
        .{ .cause = .mlsperr, .word = 0x0000_0020 },
        .{ .cause = .mmarvalid, .word = 0x0000_0080 },
        .{ .cause = .ibuserr, .word = 0x0000_0100 },
        .{ .cause = .preciserr, .word = 0x0000_0200 },
        .{ .cause = .impreciserr, .word = 0x0000_0400 },
        .{ .cause = .unstkerr, .word = 0x0000_0800 },
        .{ .cause = .stkerr, .word = 0x0000_1000 },
        .{ .cause = .lsperr, .word = 0x0000_2000 },
        .{ .cause = .bfarvalid, .word = 0x0000_8000 },
        .{ .cause = .undefinstr, .word = 0x0001_0000 },
        .{ .cause = .invstate, .word = 0x0002_0000 },
        .{ .cause = .invpc, .word = 0x0004_0000 },
        .{ .cause = .nocp, .word = 0x0008_0000 },
        .{ .cause = .stkof, .word = 0x0010_0000 },
        .{ .cause = .unaligned, .word = 0x0100_0000 },
        .{ .cause = .divbyzero, .word = 0x0200_0000 },
    };
    try std.testing.expectEqual(@typeInfo(status.Cause).@"enum".field_names.len, pins.len);
    for (pins) |pin| {
        try std.testing.expectEqual(pin.word, pin.cause.bit());
    }
}

test "each cause belongs to the sub-register its bit falls in" {
    inline for (@typeInfo(status.Cause).@"enum".field_values) |value| {
        const cause: status.Cause = @fromBackingInt(@intCast(value));
        const mask: u32 = switch (cause.fault()) {
            .mem_manage => status.cfsr.mmfsr,
            .bus_fault => status.cfsr.bfsr,
            .usage_fault => status.cfsr.ufsr,
            // SecureFault reports in SFSR, never in CFSR, so no cause
            // may map to it; a zero mask fails the check below if one does.
            .secure_fault => 0,
        };
        try std.testing.expect(cause.bit() & mask != 0);
    }
}

test "the defined CFSR bits leave the reserved ones out" {
    try std.testing.expectEqual(@as(u32, 0x031F_BFBB), status.cfsr.defined);
    try std.testing.expectEqual(@as(u32, 0xC000_0002), status.hfsr.defined);
}

test "a precise bus error decodes to its cause and the valid address flag" {
    const found = status.decode(0x0000_8200);
    try std.testing.expectEqualSlices(status.Cause, &.{ .preciserr, .bfarvalid }, found.constSlice());
}

test "reserved CFSR bits are dropped rather than named" {
    const found = status.decode(0xFCE0_4044 | status.Cause.divbyzero.bit());
    try std.testing.expectEqualSlices(status.Cause, &.{.divbyzero}, found.constSlice());
}

test "a word with every cause set decodes to all of them in bit order" {
    const found = status.decode(0xFFFF_FFFF);
    try std.testing.expectEqual(@typeInfo(status.Cause).@"enum".field_names.len, found.len);
    var last: u5 = 0;
    for (found.constSlice(), 0..) |cause, i| {
        if (i > 0) try std.testing.expect(@backingInt(cause) > last);
        last = @backingInt(cause);
    }
}

test "an escalated HardFault decodes as forced" {
    const found = status.decodeHard(0x4000_0000);
    try std.testing.expectEqualSlices(status.Hard, &.{.forced}, found.constSlice());
    try std.testing.expectEqual(@as(usize, 0), status.decodeHard(0x3FFF_FFFD).len);
}

test "the MPU's MemManage bits and the escalation's FORCED come from this table" {
    try std.testing.expectEqual(status.Cause.iaccviol.bit(), mpu_fault.mmfsr.iaccviol);
    try std.testing.expectEqual(status.Cause.daccviol.bit(), mpu_fault.mmfsr.daccviol);
    try std.testing.expectEqual(status.Cause.mmarvalid.bit(), mpu_fault.mmfsr.mmarvalid);
    try std.testing.expectEqual(status.Hard.forced.bit(), escalate.hfsr.forced);
}

test "the fault line is silent when CFSR, HFSR and SFSR are clear" {
    var buffer: [128]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buffer);
    try status.line(&stream, .{});
    try std.testing.expectEqualStrings("", stream.buffered());
}

test "the fault line names INVSTATE and HFSR.FORCED (RA8EMU-394)" {
    var buffer: [128]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buffer);
    try status.line(&stream, .{ .cfsr = 0x0002_0000, .hfsr = 0x4000_0000 });
    try std.testing.expectEqualStrings(
        "faults: CFSR 0x00020000 invstate, HFSR 0x40000000 forced, SFSR 0x00000000\n",
        stream.buffered(),
    );
}

test {
    _ = exec;
    _ = secure;
    _ = usage;
}
