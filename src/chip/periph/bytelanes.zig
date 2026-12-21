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
