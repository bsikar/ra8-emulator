//! How deep a core's main stack went (RA8EMU-816): the lowest MSP since
//! reset against the reservation the image's linker symbols name. A low
//! mark under the reservation's base overflowed it by the difference.
const std = @import("std");

const never_low = @import("ra8_chip").core.cpu.regs.never_low;
const region_map = @import("../region/map/map.zig");
const zig_core = @import("../zig/core.zig");

pub const Report = struct {
    marks: zig_core.StackMarks,
    /// The reservation, when the image names one.
    stack: ?region_map.Stack,

    /// Whether anything has set the MSP since reset.
    pub fn touched(self: Report) bool {
        return self.marks.low_msp != never_low;
    }

    /// Bytes the lowest MSP sat under the reservation's base: zero when it
    /// stayed inside, was never set, or the image names no reservation.
    pub fn overflowBytes(self: Report) u32 {
        const stack = self.stack orelse return 0;
        if (!self.touched()) return 0;
        return stack.base -| self.marks.low_msp;
    }
};

const test_self = @This();

const stack_low = test_self;
const test_StackMarks = zig_core.StackMarks;

/// An 8 KiB reservation like fault_crashlog_hil.elf's.
const reserved: region_map.Stack = .{ .base = 0x220F_DF00, .size = 0x2000, .region = null };

fn report(low_msp: u32, stack: ?region_map.Stack) stack_low.Report {
    const marks: test_StackMarks = .{ .msp = 0x220F_FF00, .psp = 0, .low_msp = low_msp, .low_psp = 0xFFFF_FFFF };
    return .{ .marks = marks, .stack = stack };
}

test "a main stack that stays inside its reservation has not overflowed" {
    try std.testing.expectEqual(@as(u32, 0), report(0x220F_DF00, reserved).overflowBytes());
    try std.testing.expectEqual(@as(u32, 0), report(0x220F_E800, reserved).overflowBytes());
}

test "a low mark under the base overflowed by the difference" {
    try std.testing.expectEqual(@as(u32, 0x40), report(0x220F_DEC0, reserved).overflowBytes());
    try std.testing.expectEqual(@as(u32, 4), report(0x220F_DEFC, reserved).overflowBytes());
}

test "an unset MSP or an image with no reservation reports no overflow" {
    const never = report(0xFFFF_FFFF, reserved);
    try std.testing.expect(!never.touched());
    try std.testing.expectEqual(@as(u32, 0), never.overflowBytes());
    try std.testing.expectEqual(@as(u32, 0), report(0x1000, null).overflowBytes());
}
