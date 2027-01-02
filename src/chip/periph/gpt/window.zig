//! Where a GPT channel's registers sit, and how a narrow store finds one.
//!
//! A channel window is 0x100 wide (ra8_hal/regs/gpt.zig `r_gpt_channel_regs_t`,
//! HUM Ch 22 register map p 879). Two questions come up on every access and
//! neither belongs to the counting: which word a byte offset lands in, so a
//! byte or half-word store reaches the right register instead of falling
//! through to the shadow, and whether GTWP's protection covers that word.
//!
//! GTST is NOT protected (the HAL clears interrupt flags with GTWP locked).
//! All other interpreted control, compare, buffer, and period registers are
//! covered by GTWP write protection.

const std = @import("std");

const buf = @import("buffer.zig");
const compare = @import("compare.zig");
const prd = @import("period.zig");

const chip_root = @import("../../root.zig");

/// Channel-local offsets of the registers this model interprets
/// (ra8_hal/regs/gpt.zig lines 55..80).
pub const off = struct {
    pub const gtstr: u32 = 0x04;
    pub const gtstp: u32 = 0x08;
    pub const gtclr: u32 = 0x0C;
    pub const gtcr: u32 = 0x2C;
    pub const gtst: u32 = 0x3C;
    pub const gtcnt: u32 = 0x48;
    pub const gtpr: u32 = 0x64;
    pub const gtpbr: u32 = 0x68;
    pub const gtpdbr: u32 = 0x6C;
};

/// The words this model interprets, as opposed to the rest of the window it
/// only shadows.
const cells = [_]u32{
    off.gtstr,  off.gtstp,     off.gtclr, off.gtcr,
    off.gtst,   off.gtcnt,     off.gtpr,  off.gtpbr,
    off.gtpdbr, buf.off.gtber,
};

/// The register a byte offset belongs to, so a narrow store lands on the
/// right word instead of falling through to the shadow.
pub fn cellOf(local: u32) u32 {
    for (cells) |cell| {
        if (local >= cell and local < cell + 4) return cell;
    }
    return local;
}

/// Does this model interpret the register at this offset, as opposed to
/// only shadowing it?
fn interpreted(local: u32) bool {
    if (compare.which(local) != null or buf.which(local) != null or
        buf.whichDouble(local) != null or prd.which(local) != null)
    {
        return true;
    }
    for (cells) |cell| {
        if (local >= cell and local < cell + 4) return true;
    }
    return false;
}

/// Does GTWP's protection cover the register at this offset? Everything this
/// model interprets except GTST; GTWP itself is outside it either way.
pub fn protected(local: u32) bool {
    if (local >= off.gtst and local < off.gtst + 4) return false;
    return interpreted(local);
}

/// One byte lane out of a word.
pub fn lane(value: u32, index: u32) u8 {
    return @truncate(value >> @intCast(index * 8));
}

/// A word with one byte lane replaced.
pub fn merge(value: u32, index: u32, byte: u8) u32 {
    const shift: u5 = @intCast(index * 8);
    const mask = ~(@as(u32, 0xFF) << shift);
    return (value & mask) | (@as(u32, byte) << shift);
}

const gpt = chip_root.periph.gpt;

const window = gpt.window;

test "every lane of a word maps back to the word" {
    var index: u32 = 0;
    while (index < 4) : (index += 1) {
        try std.testing.expectEqual(gpt.off.gtcnt, window.cellOf(gpt.off.gtcnt + index));
    }
}

test "an offset in no interpreted word is its own cell" {
    try std.testing.expectEqual(@as(u32, 0x34), window.cellOf(0x34));
    try std.testing.expect(!window.interpreted(0x34));
}

test "the interpreted set covers the counter, the compares and single/double buffers" {
    try std.testing.expect(window.interpreted(gpt.off.gtcnt));
    try std.testing.expect(window.interpreted(gpt.off.gtcr + 3));
    try std.testing.expect(window.interpreted(gpt.buffers.off.gtber));
    try std.testing.expect(window.interpreted(gpt.buffers.off.buffer_a));
    try std.testing.expect(window.interpreted(gpt.buffers.off.double_a));
    try std.testing.expect(window.interpreted(gpt.buffers.off.double_b));
    try std.testing.expect(window.interpreted(gpt.off.gtpdbr));
    try std.testing.expect(window.interpreted(gpt.match.off.gtccra));
}

test "GTWP is not in the interpreted set, so protection can never cover it" {
    try std.testing.expect(!window.interpreted(gpt.protection.off.gtwp));
    try std.testing.expect(!window.protected(gpt.protection.off.gtwp));
}

test "GTST is interpreted but not protected, because the HAL never brackets it" {
    var t_lane: u32 = 0;
    while (t_lane < 4) : (t_lane += 1) {
        try std.testing.expect(window.interpreted(gpt.off.gtst + t_lane));
        try std.testing.expect(!window.protected(gpt.off.gtst + t_lane));
    }
}

test "the protected set is everything else the HAL does bracket" {
    try std.testing.expect(window.protected(gpt.off.gtcnt));
    try std.testing.expect(window.protected(gpt.off.gtcr + 3));
    try std.testing.expect(window.protected(gpt.off.gtpr));
    try std.testing.expect(window.protected(gpt.off.gtpdbr));
    try std.testing.expect(window.protected(gpt.off.gtstr));
    try std.testing.expect(window.protected(gpt.off.gtstp));
    try std.testing.expect(window.protected(gpt.match.off.gtccra));
    try std.testing.expect(window.protected(gpt.buffers.off.gtber));
    try std.testing.expect(window.protected(gpt.buffers.off.double_a));
    try std.testing.expect(window.protected(gpt.buffers.off.double_b));
}

test "a register this model only shadows is outside both sets" {
    try std.testing.expect(!window.interpreted(0x34));
    try std.testing.expect(!window.protected(0x34));
}

test "a lane round trips through merge" {
    const merged = window.merge(0xDEAD_BEEF, 1, 0x11);
    try std.testing.expectEqual(@as(u32, 0xDEAD_11EF), merged);
    try std.testing.expectEqual(@as(u8, 0x11), window.lane(merged, 1));
}
