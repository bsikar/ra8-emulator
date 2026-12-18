//! EPSR.IT, the state an IT instruction leaves for the up to four
//! instructions it governs. IT[7:5] and the top of the condition sit at
//! xPSR[15:13], IT[4:2] at [12:10] and IT[1:0] at [26:25]. ITSTATE[7:4] is the
//! condition of the next instruction and ITSTATE[3:0] the mask of what is
//! left; a zero mask means no block.
const std = @import("std");

pub const Itstate = u8;

const low_shift = 25;
const high_shift = 10;

/// ITSTATE out of an xPSR value.
pub fn get(xpsr: u32) Itstate {
    const low: u8 = @truncate((xpsr >> low_shift) & 0x3);
    const high: u8 = @truncate((xpsr >> high_shift) & 0x3F);
    return (high << 2) | low;
}

/// `xpsr` with its IT bits replaced by `state`.
pub fn put(xpsr: u32, state: Itstate) u32 {
    const cleared = xpsr & ~((@as(u32, 0x3) << low_shift) | (@as(u32, 0x3F) << high_shift));
    return cleared | (@as(u32, state & 0x3) << low_shift) | (@as(u32, state >> 2) << high_shift);
}

/// InITBlock(): whether an instruction is still governed.
pub fn active(state: Itstate) bool {
    return state & 0xF != 0;
}

/// The condition the next governed instruction runs under.
pub fn condition(state: Itstate) u4 {
    return @intCast(state >> 4);
}

/// ITAdvance(): the state after one governed instruction retires.
pub fn advance(state: Itstate) Itstate {
    if (state & 0x7 == 0) return 0;
    return (state & 0xE0) | ((state << 1) & 0x1F);
}

const it_state = @This();

test "put and get round-trip through the split xPSR fields" {
    const xpsr: u32 = 0xF100_0000;
    for ([_]u8{ 0x00, 0x08, 0x1C, 0xA4, 0xFF, 0x03 }) |state| {
        const packed_xpsr = it_state.put(xpsr, state);
        try std.testing.expectEqual(state, it_state.get(packed_xpsr));
        try std.testing.expectEqual(xpsr, packed_xpsr & ~@as(u32, 0x0600_FC00));
    }
    try std.testing.expectEqual(@as(u32, 0x0600_0000), it_state.put(0, 0x03));
    try std.testing.expectEqual(@as(u32, 0x0000_FC00), it_state.put(0, 0xFC));
}

test "advance walks a four-instruction block to nothing" {
    // ITTET EQ: firstcond 0000, mask 0101 -> EQ, EQ, NE, EQ.
    var state: it_state.Itstate = 0x05;
    const want = [_]u4{ 0x0, 0x0, 0x1, 0x0 };
    for (want) |c| {
        try std.testing.expect(it_state.active(state));
        try std.testing.expectEqual(c, it_state.condition(state));
        state = it_state.advance(state);
    }
    try std.testing.expect(!it_state.active(state));
    try std.testing.expectEqual(@as(u8, 0), state);
}

test "a single IT governs one instruction" {
    const state: it_state.Itstate = 0x18; // IT NE
    try std.testing.expect(it_state.active(state));
    try std.testing.expectEqual(@as(u4, 1), it_state.condition(state));
    try std.testing.expectEqual(@as(u8, 0), it_state.advance(state));
}
