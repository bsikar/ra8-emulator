//! What each byte of a ULPT channel belongs to.
//!
//! The channel window is not one width. ULPTCNT, ULPTCMA and ULPTCMB are
//! 32-bit and sit one after another, and then ULPTCR, ULPTMR1, ULPTMR2 and
//! ULPTMR3 are four single-byte registers SHARING THE WORD AT +0x0C. So an
//! access here can name part of one register (the high half of a 32-bit
//! reload) or several whole registers at once (a halfword store that starts
//! the channel and selects its count source), and the answer has to be
//! assembled a byte at a time.
//!
//! This file is only the map: which register owns a byte offset inside a
//! channel, and which byte of that register it is. The byte arithmetic is
//! `src/chip/periph/bytelanes.zig`, and what each register MEANS stays in
//! `src/chip/periph/ulpt/ulpt.zig`.

const std = @import("std");

/// The registers a channel answers for.
pub const Reg = enum { cnt, cma, cmb, cr, mr1, mr2, mr3, ioc };

/// A byte offset resolved: the register it belongs to, and which byte of that
/// register it is. `index` is 0 for the low byte.
pub const Place = struct {
    reg: Reg,
    index: u32,
};

/// Register offsets inside a channel (ra8_hal/regs/ulpt.zig; HUM Ch 25.1 p 1187).
pub const at = struct {
    pub const cnt: u32 = 0x00;
    pub const cma: u32 = 0x04;
    pub const cmb: u32 = 0x08;
    pub const cr: u32 = 0x0C;
    pub const mr1: u32 = 0x0D;
    pub const mr2: u32 = 0x0E;
    pub const mr3: u32 = 0x0F;
    pub const ioc: u32 = 0x10;
};

const bytes = struct {
    const wide: u32 = 4;
    const narrow: u32 = 1;
};

/// Which register owns `offset` bytes into the channel, or null when nothing
/// does: everything past ULPTIOC reads zero and holds nothing.
pub fn owner(offset: u32) ?Place {
    if (within(offset, at.cnt, bytes.wide)) |index| return .{ .reg = .cnt, .index = index };
    if (within(offset, at.cma, bytes.wide)) |index| return .{ .reg = .cma, .index = index };
    if (within(offset, at.cmb, bytes.wide)) |index| return .{ .reg = .cmb, .index = index };
    if (within(offset, at.cr, bytes.narrow)) |index| return .{ .reg = .cr, .index = index };
    if (within(offset, at.mr1, bytes.narrow)) |index| return .{ .reg = .mr1, .index = index };
    if (within(offset, at.mr2, bytes.narrow)) |index| return .{ .reg = .mr2, .index = index };
    if (within(offset, at.mr3, bytes.narrow)) |index| return .{ .reg = .mr3, .index = index };
    if (within(offset, at.ioc, bytes.narrow)) |index| return .{ .reg = .ioc, .index = index };
    return null;
}

/// Whether a register is one of the two compare values. The pair counts the
/// accesses that reach it, and an access is one touch however many of its
/// bytes land there.
pub fn isCompare(reg: Reg) bool {
    return reg == .cma or reg == .cmb;
}

fn within(offset: u32, base: u32, width: u32) ?u32 {
    if (offset < base or offset >= base + width) return null;
    return offset - base;
}

const regs = @This();

test "the counter owns four bytes, low byte first" {
    for (0..4) |byte| {
        const place = regs.owner(regs.at.cnt + @as(u32, @intCast(byte))).?;
        try std.testing.expectEqual(regs.Reg.cnt, place.reg);
        try std.testing.expectEqual(@as(u32, @intCast(byte)), place.index);
    }
}

test "the compare values sit above the counter, four bytes each" {
    try std.testing.expectEqual(regs.Reg.cma, regs.owner(regs.at.cma).?.reg);
    try std.testing.expectEqual(regs.Reg.cma, regs.owner(regs.at.cma + 3).?.reg);
    try std.testing.expectEqual(regs.Reg.cmb, regs.owner(regs.at.cmb).?.reg);
    try std.testing.expectEqual(@as(u32, 3), regs.owner(regs.at.cmb + 3).?.index);
}

test "the four control and mode bytes are four registers, not one word" {
    try std.testing.expectEqual(regs.Reg.cr, regs.owner(regs.at.cr).?.reg);
    try std.testing.expectEqual(regs.Reg.mr1, regs.owner(regs.at.mr1).?.reg);
    try std.testing.expectEqual(regs.Reg.mr2, regs.owner(regs.at.mr2).?.reg);
    try std.testing.expectEqual(regs.Reg.mr3, regs.owner(regs.at.mr3).?.reg);
    for ([_]u32{ regs.at.cr, regs.at.mr1, regs.at.mr2, regs.at.mr3, regs.at.ioc }) |offset| {
        try std.testing.expectEqual(@as(u32, 0), regs.owner(offset).?.index);
    }
}

test "nothing owns the bytes past the I/O control register" {
    try std.testing.expectEqual(regs.Reg.ioc, regs.owner(regs.at.ioc).?.reg);
    try std.testing.expect(regs.owner(regs.at.ioc + 1) == null);
    try std.testing.expect(regs.owner(0xFF) == null);
}

test "only the two compare registers are counted as compare touches" {
    try std.testing.expect(regs.isCompare(.cma));
    try std.testing.expect(regs.isCompare(.cmb));
    try std.testing.expect(!regs.isCompare(.cnt));
    try std.testing.expect(!regs.isCompare(.cr));
}
