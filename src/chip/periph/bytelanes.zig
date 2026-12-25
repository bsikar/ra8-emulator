//! Byte-lane slicing for mixed-width or byte-register windows (e.g., RIIC, DTC).
//!
//! Reads assemble addressed bytes low-lane-first (right-justified). Writes
//! dispatch bytes in ascending offset order so combined stores apply enable
//! bits before action bits (e.g., ICCR1 before ICCR2 on RIIC).

/// How many bytes an access of this width names. Width reaches a block as
/// 1, 2 or 4; anything else is a whole word, matching `registry.mask`.
pub fn span(width: u3) u32 {
    return switch (width) {
        1 => 1,
        2 => 2,
        else => 4,
    };
}

/// Where in the answer the byte `index` lanes up from the start address sits.
pub fn shift(index: u32) u5 {
    return @intCast(index * 8);
}

/// The byte of `value` the register `index` lanes up from the start address
/// is given.
pub fn byteAt(value: u32, index: u32) u8 {
    return @truncate(value >> shift(index));
}

/// Fold a register's answer into the assembled read at its lane.
pub fn place(answer: u32, byte: u8, index: u32) u32 {
    return answer | (@as(u32, byte) << shift(index));
}

test "bytelanes span maps widths 1 and 2 and defaults other widths to 4" {
    try std.testing.expectEqual(@as(u32, 1), span(1));
    try std.testing.expectEqual(@as(u32, 2), span(2));
    try std.testing.expectEqual(@as(u32, 4), span(4));
    try std.testing.expectEqual(@as(u32, 4), span(0));
    try std.testing.expectEqual(@as(u32, 4), span(3));
    try std.testing.expectEqual(@as(u32, 4), span(7));
}

test "bytelanes shift, byteAt, and place round-trip all four byte lanes" {
    const word: u32 = 0xDE_AD_BE_EF;
    var assembled: u32 = 0;
    for (0..4) |i| {
        const idx: u32 = @intCast(i);
        try std.testing.expectEqual(@as(u5, @intCast(i * 8)), shift(idx));
        assembled = place(assembled, byteAt(word, idx), idx);
    }
    try std.testing.expectEqual(word, assembled);
}

const std = @import("std");
