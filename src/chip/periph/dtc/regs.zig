//! What each byte of the DTC window belongs to.
//!
//! The registers in this window are not one width. DTCCR is 8-bit at +0x00,
//! DTCVBR is 32-bit at +0x04, and DTCST (8-bit, +0x0C) and DTCSTS (16-bit,
//! +0x0E) SHARE THE WORD AT +0x0C. So an access here can name part of one
//! register (the high half of the vector base), or two whole registers at
//! once (the start bit and the status word in one word access), and the
//! answer has to be assembled a byte at a time.
//!
//! This file is only the map: which register owns a byte offset, which byte
//! of it that offset is, and whether the firmware may store there. The byte
//! arithmetic is `src/chip/periph/bytelanes.zig`, and what each register MEANS
//! stays in `src/chip/periph/dtc/dtc.zig`.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// The registers the window answers for.
pub const Reg = enum { dtccr, dtcvbr, dtcst, dtcsts };

/// A byte offset resolved: the register it belongs to, and which byte of that
/// register it is. `index` is 0 for the low byte, so DTCSTS.ACT (bit 15) is
/// index 1.
pub const Place = struct {
    reg: Reg,
    index: u32,
};

/// Register offsets and widths inside the window, as ra8_hal/regs/dtc.zig has them.
pub const at = struct {
    pub const dtccr: u32 = 0x00;
    pub const dtcvbr: u32 = 0x04;
    pub const dtcst: u32 = 0x0C;
    pub const dtcsts: u32 = 0x0E;
};

const bytes = struct {
    const dtccr: u32 = 1;
    const dtcvbr: u32 = 4;
    const dtcst: u32 = 1;
    const dtcsts: u32 = 2;
};

/// Which register owns `offset` bytes into the window, or null when nothing
/// does: the reserved gaps at +0x01..0x03, +0x08..0x0B, +0x0D and everything
/// past DTCSTS read zero and hold nothing.
pub fn owner(offset: u32) ?Place {
    if (within(offset, at.dtccr, bytes.dtccr)) |index| return .{ .reg = .dtccr, .index = index };
    if (within(offset, at.dtcvbr, bytes.dtcvbr)) |index| return .{ .reg = .dtcvbr, .index = index };
    if (within(offset, at.dtcst, bytes.dtcst)) |index| return .{ .reg = .dtcst, .index = index };
    if (within(offset, at.dtcsts, bytes.dtcsts)) |index| return .{ .reg = .dtcsts, .index = index };
    return null;
}

/// Whether a store reaches the register at all. DTCSTS is written by the
/// controller, not by the firmware, so a store there is dropped rather than
/// shadowed: a driver that tries to clear ACT by hand does not get to.
pub fn writable(reg: Reg) bool {
    return reg != .dtcsts;
}

fn within(offset: u32, base: u32, width: u32) ?u32 {
    if (offset < base or offset >= base + width) return null;
    return offset - base;
}

const dtc = chip_root.periph.dtc;

const regs = @This();

fn unit() dtc.Dtc {
    return dtc.Dtc.init();
}

test "each register owns its own bytes, and the gaps own none" {
    try std.testing.expectEqual(regs.Reg.dtccr, regs.owner(0x00).?.reg);
    try std.testing.expectEqual(@as(u32, 0), regs.owner(0x00).?.index);
    try std.testing.expect(regs.owner(0x01) == null);
    try std.testing.expect(regs.owner(0x03) == null);
    try std.testing.expectEqual(regs.Reg.dtcvbr, regs.owner(0x04).?.reg);
    try std.testing.expectEqual(@as(u32, 3), regs.owner(0x07).?.index);
    try std.testing.expect(regs.owner(0x08) == null);
    try std.testing.expect(regs.owner(0x0B) == null);
    try std.testing.expectEqual(regs.Reg.dtcst, regs.owner(0x0C).?.reg);
    try std.testing.expect(regs.owner(0x0D) == null);
    try std.testing.expectEqual(regs.Reg.dtcsts, regs.owner(0x0E).?.reg);
    try std.testing.expectEqual(@as(u32, 1), regs.owner(0x0F).?.index);
    try std.testing.expect(regs.owner(0x10) == null);
}

test "only the controller writes DTCSTS" {
    try std.testing.expect(regs.writable(.dtccr));
    try std.testing.expect(regs.writable(.dtcvbr));
    try std.testing.expect(regs.writable(.dtcst));
    try std.testing.expect(!regs.writable(.dtcsts));
}

test "the vector base can be programmed in two halfword stores" {
    var block = unit();
    block.write(dtc.win_base + dtc.off.dtcvbr, 2, 0x4000);
    block.write(dtc.win_base + dtc.off.dtcvbr + 2, 2, 0x2000);
    try std.testing.expectEqual(
        @as(u32, 0x2000_4000),
        block.read(dtc.win_base + dtc.off.dtcvbr, 4),
    );
}

test "a narrow read of the vector base answers the lane it names" {
    var block = unit();
    block.write(dtc.win_base + dtc.off.dtcvbr, 4, 0x2000_4080);
    try std.testing.expectEqual(
        @as(u32, 0x80),
        block.read(dtc.win_base + dtc.off.dtcvbr, 1),
    );
    try std.testing.expectEqual(
        @as(u32, 0x2000),
        block.read(dtc.win_base + dtc.off.dtcvbr + 2, 2),
    );
    try std.testing.expectEqual(
        @as(u32, 0x20),
        block.read(dtc.win_base + dtc.off.dtcvbr + 3, 1),
    );
}

test "a word read at DTCST answers the start bit and the status word" {
    var block = unit();
    block.write(dtc.win_base + dtc.off.dtcst, 1, dtc.field.start);
    block.dtcsts = dtc.field.active | 0x12;
    const pair = block.read(dtc.win_base + dtc.off.dtcst, 4);
    try std.testing.expectEqual(@as(u32, dtc.field.start), pair & 0xFF);
    try std.testing.expectEqual(
        @as(u32, dtc.field.active | 0x12),
        pair >> 16,
    );
}

test "the ACT byte is readable on its own" {
    var block = unit();
    block.dtcsts = dtc.field.active | 0x34;
    try std.testing.expectEqual(
        @as(u32, 0x34),
        block.read(dtc.win_base + dtc.off.dtcsts, 1),
    );
    try std.testing.expectEqual(
        @as(u32, 0x80),
        block.read(dtc.win_base + dtc.off.dtcsts + 1, 1),
    );
}

test "a store the firmware makes at DTCSTS changes nothing" {
    var block = unit();
    block.dtcsts = dtc.field.active | 0x56;
    block.write(dtc.win_base + dtc.off.dtcsts, 2, 0);
    block.write(dtc.win_base + dtc.off.dtcst, 4, 0x0000_0001);
    try std.testing.expectEqual(
        @as(u32, dtc.field.active | 0x56),
        block.read(dtc.win_base + dtc.off.dtcsts, 2),
    );
    try std.testing.expectEqual(
        @as(u32, dtc.field.start),
        block.read(dtc.win_base + dtc.off.dtcst, 1),
    );
}

test "a byte a reserved gap owns holds nothing and reads zero" {
    var block = unit();
    block.write(dtc.win_base + 0x0D, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(dtc.win_base + 0x0D, 1));
    block.write(dtc.win_base + 0x01, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(dtc.win_base + 0x01, 1));
    try std.testing.expectEqual(@as(u32, 0), block.read(dtc.win_base + dtc.off.dtccr, 1));
}

test "a whole-word read at DTCCR is still DTCCR alone" {
    var block = unit();
    block.write(dtc.win_base + dtc.off.dtccr, 1, 0x08);
    try std.testing.expectEqual(
        @as(u32, 0x08),
        block.read(dtc.win_base + dtc.off.dtccr, 4),
    );
}

test "the register map matches the block's own offsets" {
    try std.testing.expectEqual(dtc.off.dtccr, regs.at.dtccr);
    try std.testing.expectEqual(dtc.off.dtcvbr, regs.at.dtcvbr);
    try std.testing.expectEqual(dtc.off.dtcst, regs.at.dtcst);
    try std.testing.expectEqual(dtc.off.dtcsts, regs.at.dtcsts);
}

test "CPU1 reaches DTC1 and CPU0 reaches DTC0 at the same address" {
    var dtc0 = unit();
    var dtc1 = unit();
    var issuer: chip_root.periph.registry.Issuer = .cpu0;
    dtc0.twin = &dtc1;
    dtc0.issuer = &issuer;
    const window = dtc0.block();
    const vbr = dtc.win_base + regs.at.dtcvbr;

    issuer = .cpu1;
    window.writeFn(window.context, vbr, 4, 0x2200_0400);
    try std.testing.expectEqual(@as(u32, 0x2200_0400), dtc1.dtcvbr);
    try std.testing.expectEqual(@as(u32, 0), dtc0.dtcvbr);

    issuer = .cpu0;
    try std.testing.expectEqual(@as(u32, 0), window.readFn(window.context, vbr, 4));
    window.writeFn(window.context, vbr, 4, 0x2200_0800);
    try std.testing.expectEqual(@as(u32, 0x2200_0800), dtc0.dtcvbr);
    try std.testing.expectEqual(@as(u32, 0x2200_0400), dtc1.dtcvbr);
}

test "with no twin the window is DTC0 whoever asks" {
    var dtc0 = unit();
    var issuer: chip_root.periph.registry.Issuer = .cpu1;
    dtc0.issuer = &issuer;
    const window = dtc0.block();
    window.writeFn(window.context, dtc.win_base + regs.at.dtcvbr, 4, 0x2200_0400);
    try std.testing.expectEqual(@as(u32, 0x2200_0400), dtc0.dtcvbr);
}
