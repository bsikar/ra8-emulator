//! Folding the write-to-clear halves of the interrupt controller by hand.
//!
//! Its own file rather than a tail on src/chip/periph/nvic/nvic.zig for the reason
//! AGENTS.md gives: nvic.zig had reached the gate's 400 lines, and undoing a
//! clear-register write is one job with one shape, nothing to do with
//! picking or entering an exception.
const memmap = @import("../../core/memmap.zig");
const scs_mod = @import("../../core/machine/scs.zig");

/// ICSR's four pend and unpend bits, handed in rather than imported, so this
/// file does not have to import the module that imports it.
pub const Bits = struct {
    pendstclr: u32,
    pendstset: u32,
    pendsvclr: u32,
    pendsvset: u32,
    nmipendclr: u32 = 1 << 30,
    nmipendset: u32 = 1 << 31,
};

/// The clear-side registers only work on hardware because the NVIC sees the
/// write. Against a plain-RAM PPB the word just sits there, so the fold is
/// done here instead: whatever the firmware put in ICER is removed from ISER,
/// whatever it put in ICPR is removed from ISPR, and the clear register is
/// emptied. A firmware that disables a line therefore stops seeing it from
/// the next chunk boundary, which is the same seam everything else moves on.
///
/// The one behaviour this cannot give back is the read side: on hardware ICER
/// reads as the enable state, here it reads as zero.
/// Both halves: the IRQ lines' clear registers, then ICSR's.
pub fn registers(core: anytype, irq_words: u16, bits: Bits) !void {
    try lines(core, irq_words);
    try pends(core, bits);
}

pub fn registersFor(core: anytype, irq_lines: u16, bits: Bits) !void {
    try linesFor(core, irq_lines);
    try pends(core, bits);
}

/// ICER into ISER and ICPR into ISPR, word by word.
pub fn lines(core: anytype, irq_words: u16) !void {
    var word: u16 = 0;
    while (word < irq_words) : (word += 1) {
        const offset = 4 * @as(u32, word);
        try fold(core, memmap.nvic.icer + offset, memmap.nvic.iser + offset, 0xFFFF_FFFF);
        try fold(core, memmap.nvic.icpr + offset, memmap.nvic.ispr + offset, 0xFFFF_FFFF);
    }
}

/// ICER into ISER and ICPR into ISPR, masking unimplemented tail bits.
pub fn linesFor(core: anytype, irq_lines: u16) !void {
    const words = scs_mod.irqWordsOf(irq_lines);
    var word: u16 = 0;
    while (word < words) : (word += 1) {
        const offset = 4 * @as(u32, word);
        const mask = scs_mod.wordIrqMaskOf(irq_lines, word);
        try fold(core, memmap.nvic.icer + offset, memmap.nvic.iser + offset, mask);
        try fold(core, memmap.nvic.icpr + offset, memmap.nvic.ispr + offset, mask);
    }
}

/// ICSR's PENDSTCLR and PENDSVCLR into their set bits.
pub fn pends(core: anytype, bits: Bits) !void {
    const icsr = try core.readWord(memmap.scb.icsr);
    var next = icsr;
    if (icsr & bits.pendstclr != 0) next &= ~(bits.pendstclr | bits.pendstset);
    if (icsr & bits.pendsvclr != 0) next &= ~(bits.pendsvclr | bits.pendsvset);
    if (icsr & bits.nmipendclr != 0) next &= ~(bits.nmipendclr | bits.nmipendset);
    if (next != icsr) try core.writeWord(memmap.scb.icsr, next);
}

fn fold(core: anytype, clear_register: u32, set_register: u32, implemented: u32) !void {
    const clear = try core.readWord(clear_register);
    const current = try core.readWord(set_register);
    const masked = (current & ~clear) & implemented;
    if (masked != current) try core.writeWord(set_register, masked);
    if (clear != 0) try core.writeWord(clear_register, 0);
}

test "nvic clear linesFor folds ICER and ICPR and masks unimplemented tail bits" {
    var core: TestClearCore = .{};
    try core.writeWord(memmap.nvic.iser, 0xFFFF_00FF);
    try core.writeWord(memmap.nvic.icer, 0x00FF_000F);
    try core.writeWord(memmap.nvic.iser + 4, 0xFFFF_FFFF);
    try core.writeWord(memmap.nvic.icer + 4, 0x0000_0003);
    try core.writeWord(memmap.nvic.ispr + 4, 0x0000_00F5);
    try core.writeWord(memmap.nvic.icpr + 4, 0x0000_0001);
    try linesFor(&core, 37);
    try std.testing.expectEqual(@as(u32, 0xFF00_00F0), try core.readWord(memmap.nvic.iser));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(memmap.nvic.icer));
    try std.testing.expectEqual(@as(u32, 0x0000_001C), try core.readWord(memmap.nvic.iser + 4));
    try std.testing.expectEqual(@as(u32, 0x0000_0014), try core.readWord(memmap.nvic.ispr + 4));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(memmap.nvic.icpr + 4));
}

test "nvic clear pends clears requested pend bits and skips redundant writes" {
    const bits: Bits = .{
        .pendstclr = 1 << 25,
        .pendstset = 1 << 26,
        .pendsvclr = 1 << 27,
        .pendsvset = 1 << 28,
    };
    var core: TestClearCore = .{};
    const untouched: u32 = 0x0000_003F | bits.pendstset | bits.pendsvset;
    try core.writeWord(memmap.scb.icsr, untouched);
    const before_writes = core.writes;
    try pends(&core, bits);
    try std.testing.expectEqual(before_writes, core.writes);
    try core.writeWord(memmap.scb.icsr, untouched | bits.pendstclr);
    try pends(&core, bits);
    try std.testing.expectEqual(@as(u32, 0x0000_003F | bits.pendsvset), try core.readWord(memmap.scb.icsr));
    try core.writeWord(memmap.scb.icsr, (try core.readWord(memmap.scb.icsr)) | bits.pendsvclr);
    try registers(&core, 1, bits);
    try std.testing.expectEqual(@as(u32, 0x0000_003F), try core.readWord(memmap.scb.icsr));
}

const std = @import("std");

const TestClearCore = struct {
    words: [16]struct { addr: u32 = 0, val: u32 = 0, used: bool = false } = @splat(.{}),
    writes: u32 = 0,

    pub fn readWord(self: *const TestClearCore, addr: u32) !u32 {
        for (self.words) |slot| {
            if (slot.used and slot.addr == addr) return slot.val;
        }
        return 0;
    }

    pub fn writeWord(self: *TestClearCore, addr: u32, val: u32) !void {
        self.writes += 1;
        for (&self.words) |*slot| {
            if (slot.used and slot.addr == addr) {
                slot.val = val;
                return;
            }
        }
        for (&self.words) |*slot| {
            if (!slot.used) {
                slot.* = .{ .addr = addr, .val = val, .used = true };
                return;
            }
        }
        return error.OutOfMemory;
    }
};
