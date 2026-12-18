// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie
//! DWT_CYCCNT one instruction at a time, as a Cycle Counter comparator
//! sees it.
//!
//! src/chip/periph/clocks.zig charges the counter once per run-loop chunk, so
//! between two charges the word in memory stands still while instructions
//! run. A MATCH 0b0001 comparator is checked each time the counter is
//! written, directly or indirectly (DDI0553B.y D1.2.64), so a watch that
//! only saw the charges would stop up to a whole chunk late. This counts
//! the instructions run since the word last moved and adds them on, which
//! lands the stop on the instruction that brings the count to COMP0.
//!
//! The word moving under the count (a charge, a firmware store, a debugger
//! write) restarts it from the new value, so nothing is counted twice.
const std = @import("std");

const ra8_chip = @import("ra8_chip");

/// The count since DWT_CYCCNT last moved.
pub const Count = struct {
    /// The word as memory last read it.
    base: u32 = 0,
    /// Instructions run since `base` was read.
    ran: u32 = 0,
    /// Whether `base` holds a reading; false before the first one and
    /// after a halt wrote the count back.
    known: bool = false,

    /// The counter at this instruction, unrun, given the word memory holds
    /// now. Called once per instruction while a Cycle Counter watch is live.
    pub fn at(self: *Count, stored: u32) u32 {
        if (!self.known or stored != self.base) {
            self.base = stored;
            self.ran = 0;
            self.known = true;
        } else {
            self.ran +%= 1;
        }
        return self.base +% self.ran;
    }

    /// The run halted: the count to write back to DWT_CYCCNT, or null when
    /// nothing was counted. The engine stops before the instruction it
    /// halted on and runs it again on resume, so the next reading starts
    /// afresh from the word written here rather than counting it twice.
    pub fn settle(self: *Count) ?u32 {
        if (!self.known) return null;
        self.known = false;
        if (self.ran == 0) return null;
        return self.base +% self.ran;
    }

    /// No Cycle Counter watch is live any more.
    pub fn forget(self: *Count) void {
        self.known = false;
    }
};

const test_self = @This();

const cycle_count = test_self;
const dwt = ra8_chip.periph.dwt;

test "the count climbs one per instruction while the word stands still" {
    var count = cycle_count.Count{};
    try std.testing.expectEqual(@as(u32, 100), count.at(100));
    try std.testing.expectEqual(@as(u32, 101), count.at(100));
    try std.testing.expectEqual(@as(u32, 102), count.at(100));
}

test "a charge restarts the count from the new word instead of adding it twice" {
    var count = cycle_count.Count{};
    var index: u32 = 0;
    while (index < 5) : (index += 1) {
        _ = count.at(0);
    }
    // clocks.zig charged five instructions: the word now reads 5.
    try std.testing.expectEqual(@as(u32, 5), count.at(5));
    try std.testing.expectEqual(@as(u32, 6), count.at(5));
}

test "a halt hands back the count to write and the resumed instruction is not counted twice" {
    var count = cycle_count.Count{};
    _ = count.at(10);
    _ = count.at(10);
    try std.testing.expectEqual(@as(u32, 12), count.at(10));
    try std.testing.expectEqual(@as(?u32, 12), count.settle());
    // The engine re-runs the halted instruction's hook on resume.
    try std.testing.expectEqual(@as(u32, 12), count.at(12));
    try std.testing.expectEqual(@as(u32, 13), count.at(12));
}

test "a halt with nothing counted writes nothing back" {
    var count = cycle_count.Count{};
    try std.testing.expectEqual(@as(?u32, null), count.settle());
    _ = count.at(7);
    try std.testing.expectEqual(@as(?u32, null), count.settle());
}

test "forgetting the watch starts the next reading afresh" {
    var count = cycle_count.Count{};
    _ = count.at(3);
    _ = count.at(3);
    count.forget();
    try std.testing.expectEqual(@as(u32, 3), count.at(3));
}

test "a comparator fed the per-instruction count matches on COMP0, not at the charge" {
    var unit = dwt.Dwt{ .trcena = true };
    const halts = dwt.function_bits.action_debug << dwt.function_bits.action_shift;
    _ = unit.write(dwt.offsets.comp0, 400);
    _ = unit.write(dwt.offsets.function0, dwt.match.cycle_counter | halts);
    var count = cycle_count.Count{};
    var matched: ?u32 = null;
    var index: u32 = 0;
    while (index < 50_000) : (index += 1) {
        const now = count.at(0);
        if (unit.cycleCounted(now) != null) {
            matched = now;
            break;
        }
    }
    try std.testing.expectEqual(@as(?u32, 400), matched);
}
