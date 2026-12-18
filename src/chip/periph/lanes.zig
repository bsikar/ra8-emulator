//! Byte lanes of a 32-bit peripheral register window.
//!
//! An access on this bus carries an address and a width, and a peripheral has
//! to answer the register the address lands in cut to the lanes the width
//! names. Three blocks now need the same arithmetic (`src/chip/periph/gpio/regs.zig`
//! for the PORT halves, `src/chip/periph/sci/sci.zig` for the status words, and
//! `src/chip/periph/elc/regs.zig` for the event links), so it lives in one place
//! rather than in three.
//!
//! The rule the callers share: A READ IS SERVED FROM THE WORD THE ACCESS LANDS
//! IN AND THEN CUT, AND A NARROW STORE IS MERGED INTO THAT WORD SO THE LANES
//! IT DOES NOT NAME KEEP THE VALUE THEY HAD. Anything a register does beyond
//! that (a read-only word, a strobe that does not read back, a lane that is
//! reserved) belongs to the block, not here.

const std = @import("std");

/// The word an offset lands in.
pub fn word(offset: u32) u32 {
    return offset & ~@as(u32, 3);
}

/// Which byte of that word the access starts at.
pub fn lane(offset: u32) u32 {
    return offset % 4;
}

/// The bits of the word an access of `width` starting at byte `at` names.
pub fn named(at: u32, width: u3) u32 {
    if (width >= 4) return ~@as(u32, 0);
    const shift: u5 = @intCast(at * 8);
    const bits: u32 = if (width == 1) 0xFF else 0xFFFF;
    return bits << shift;
}

/// The part of a 32-bit register a narrow access names.
pub fn part(value: u32, at: u32, width: u3) u32 {
    if (width >= 4) return value;
    const shift: u5 = @intCast(at * 8);
    const shifted = value >> shift;
    return if (width == 1) shifted & 0xFF else shifted & 0xFFFF;
}

/// Fold a narrow store into a 32-bit register, leaving the bytes the access
/// does not name exactly where they were.
pub fn merge(current: u32, at: u32, width: u3, value: u32) u32 {
    if (width >= 4) return value;
    const shift: u5 = @intCast(at * 8);
    const bits: u32 = if (width == 1) 0xFF else 0xFFFF;
    const window: u32 = bits << shift;
    return (current & ~window) | ((value & bits) << shift);
}

const lanes = @This();

test "an offset lands in the word below it, at the lane it names" {
    try std.testing.expectEqual(@as(u32, 0x20), lanes.word(0x22));
    try std.testing.expectEqual(@as(u32, 2), lanes.lane(0x22));
    try std.testing.expectEqual(@as(u32, 0x20), lanes.word(0x20));
    try std.testing.expectEqual(@as(u32, 0), lanes.lane(0x20));
}

test "a width names the bits it covers, and a word access names all of them" {
    try std.testing.expectEqual(@as(u32, 0x0000_00FF), lanes.named(0, 1));
    try std.testing.expectEqual(@as(u32, 0x0000_FF00), lanes.named(1, 1));
    try std.testing.expectEqual(@as(u32, 0x0000_FFFF), lanes.named(0, 2));
    try std.testing.expectEqual(@as(u32, 0xFFFF_0000), lanes.named(2, 2));
    try std.testing.expectEqual(~@as(u32, 0), lanes.named(0, 4));
}

test "a narrow read is the word cut to the lanes it names" {
    const value: u32 = 0x1122_3344;
    try std.testing.expectEqual(@as(u32, 0x44), lanes.part(value, 0, 1));
    // Byte index, not nibble position: byte 2 of that word is 0x22.
    try std.testing.expectEqual(@as(u32, 0x22), lanes.part(value, 2, 1));
    try std.testing.expectEqual(@as(u32, 0x3344), lanes.part(value, 0, 2));
    try std.testing.expectEqual(@as(u32, 0x1122), lanes.part(value, 2, 2));
    try std.testing.expectEqual(value, lanes.part(value, 0, 4));
}

test "a narrow store leaves the lanes it does not name where they were" {
    const current: u32 = 0x1122_3344;
    try std.testing.expectEqual(@as(u32, 0x1122_33FF), lanes.merge(current, 0, 1, 0xFF));
    try std.testing.expectEqual(@as(u32, 0x11FF_3344), lanes.merge(current, 2, 1, 0xFF));
    try std.testing.expectEqual(@as(u32, 0x1122_ABCD), lanes.merge(current, 0, 2, 0xABCD));
    try std.testing.expectEqual(@as(u32, 0xABCD_3344), lanes.merge(current, 2, 2, 0xABCD));
}

test "a word store replaces the register whatever was under it" {
    try std.testing.expectEqual(
        @as(u32, 0xDEAD_BEEF),
        lanes.merge(0x1122_3344, 0, 4, 0xDEAD_BEEF),
    );
}

test "a store wider than the lanes it names drops the bits that do not fit" {
    try std.testing.expectEqual(@as(u32, 0x0000_0012), lanes.merge(0, 0, 1, 0xAB12));
}
