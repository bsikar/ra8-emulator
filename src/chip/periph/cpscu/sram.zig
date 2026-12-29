//! CPSCU SRAM attribution: SRAMSAR, SRAMSABAR0..3 and SRAMESAR (RA8EMU-230).
//!
//! These words split each SRAM bank into a Secure part and a Non-Secure part
//! (SRAMSABARn, HUM Ch 58.2.1), give the per-bank register sets and SRAMWTSC
//! to the Non-Secure world (SRAMSAR, 58.2.2), and do the same for the ECC
//! region (SRAMESAR, 58.2.3). secure_boot_ns_hil's Secure boot writes all four
//! boundaries through ra8_sram_set_boundary before it enters the Non-Secure
//! image. Unmodelled, those stores fell to the sparse bus, whose cells read
//! back 0 and 0xFFFF_FFFF in turn.
//!
//! THREE WINDOWS, NOT ONE. The words sit at CPSCU offsets 0x010, 0x400..0x40C
//! and 0x510, and cpscu.zig, dtc/sar.zig and ipc/attr.zig already hold the
//! words between them, so each range is a block of its own on the bus.
//!
//! WRITABLE BITS come from the firmware's ra8_hal/regs/sram.zig, which quotes the
//! HUM pages: SRAMSAR 0x10F (SA0..SA3 and WTSA), SRAMSABARn 0x001F_E000 (the
//! 8 KB-granular boundary, b20..b13), SRAMESAR 0x1. Bits outside a mask are
//! dropped on the way in and read back zero.
//!
//! RESET AND THE GATE ARE NOT MODELLED FROM THE HUM. Every word resets to 0
//! and every store lands, whether or not PRCR_S.PRC4 is open. The rest of
//! CPSCU is PRC4-gated (cpscu.zig); whether these words are too was not read
//! from the manual, so RA8EMU-230 carries it as an open question rather than
//! this file inventing a refusal. Recorded, not enforced: nothing here stops
//! a Non-Secure access to SRAM a boundary left Secure.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

pub const cpscu_base: u32 = 0x4000_8000;

const sar_address: u32 = cpscu_base + 0x010;
const sabar_base: u32 = cpscu_base + 0x400;
const esar_address: u32 = cpscu_base + 0x510;
pub const bank_count: usize = 4;

const sar_mask: u32 = 0x0000_010F;
const sabar_mask: u32 = 0x001F_E000;
const esar_mask: u32 = 0x0000_0001;

pub const Unit = struct {
    sar: u32 = 0,
    sabar: [bank_count]u32 = @splat(0),
    esar: u32 = 0,
    /// Stores that landed on any of the words.
    writes: u32 = 0,

    pub fn isNonSecureAddress(self: *const Unit, bank: usize, offset_in_bank: u32) bool {
        if (bank >= bank_count) return false;
        if (self.sar & (@as(u32, 1) << @intCast(bank)) != 0) return true;
        return offset_in_bank >= self.sabar[bank];
    }

    pub fn quiet(self: *const Unit) bool {
        return self.writes == 0;
    }

    /// The word an address names and the bits it keeps, or null for none.
    fn slot(self: *Unit, address: u32) ?struct { word: *u32, mask: u32 } {
        const aligned = address & ~@as(u32, 0x3);
        if (aligned == sar_address) return .{ .word = &self.sar, .mask = sar_mask };
        if (aligned == esar_address) return .{ .word = &self.esar, .mask = esar_mask };
        if (aligned >= sabar_base and aligned < sabar_base + 4 * bank_count) {
            return .{ .word = &self.sabar[(aligned - sabar_base) / 4], .mask = sabar_mask };
        }
        return null;
    }

    fn readWord(self: *const Unit, address: u32) ?u32 {
        const aligned = address & ~@as(u32, 0x3);
        if (aligned == sar_address) return self.sar;
        if (aligned == esar_address) return self.esar;
        if (aligned >= sabar_base and aligned < sabar_base + 4 * bank_count) {
            return self.sabar[(aligned - sabar_base) / 4];
        }
        return null;
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        const word = self.readWord(address) orelse return 0;
        return lanes.part(word, address & 0x3, width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const found = self.slot(address) orelse return;
        found.word.* = lanes.merge(found.word.*, address & 0x3, width, value) & found.mask;
        self.writes +|= 1;
    }

    /// SRAMSAR, SRAMSABAR0..3 and SRAMESAR, one block each window.
    pub fn blocks(self: *Unit) [3]periph.Block {
        return .{
            self.block("CPSCU-SRAMSAR", sar_address, 4),
            self.block("CPSCU-SRAMSABAR", sabar_base, 4 * bank_count),
            self.block("CPSCU-SRAMESAR", esar_address, 4),
        };
    }

    fn block(self: *Unit, name: []const u8, base: u32, size: u32) periph.Block {
        return .{
            .name = name,
            .base = base,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const sram = @This();

test "reset leaves every word zero and the unit quiet" {
    var unit = sram.Unit{};
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(sram.sar_address, 4));
    for (0..sram.bank_count) |bank| {
        try std.testing.expectEqual(@as(u32, 0), unit.read(sram.sabar_base + @as(u32, @intCast(bank)) * 4, 4));
    }
    try std.testing.expectEqual(@as(u32, 0), unit.read(sram.esar_address, 4));
}

test "each boundary reads back what its bank was given" {
    var unit = sram.Unit{};
    const bounds = [_]u32{ 0x0004_0000, 0x000A_0000, 0x0010_0000, 0x0018_0000 };
    for (bounds, 0..) |bound, bank| {
        unit.write(sram.sabar_base + @as(u32, @intCast(bank)) * 4, 4, bound);
    }
    for (bounds, 0..) |bound, bank| {
        try std.testing.expectEqual(bound, unit.sabar[bank]);
        try std.testing.expectEqual(bound, unit.read(sram.sabar_base + @as(u32, @intCast(bank)) * 4, 4));
    }
    try std.testing.expectEqual(@as(u32, 4), unit.writes);
    try std.testing.expect(!unit.quiet());
}

test "bits outside each word's mask are dropped" {
    var unit = sram.Unit{};
    unit.write(sram.sar_address, 4, 0xFFFF_FFFF);
    unit.write(sram.sabar_base, 4, 0xFFFF_FFFF);
    unit.write(sram.esar_address, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(sram.sar_mask, unit.read(sram.sar_address, 4));
    try std.testing.expectEqual(sram.sabar_mask, unit.read(sram.sabar_base, 4));
    try std.testing.expectEqual(sram.esar_mask, unit.read(sram.esar_address, 4));
}

test "a narrow store changes only the bytes it names" {
    var unit = sram.Unit{};
    unit.write(sram.sabar_base + 4, 4, 0x000A_0000);
    unit.write(sram.sabar_base + 5, 1, 0xE0);
    try std.testing.expectEqual(@as(u32, 0x000A_E000), unit.read(sram.sabar_base + 4, 4));
    try std.testing.expectEqual(@as(u32, 0x0A), unit.read(sram.sabar_base + 6, 1));
}

test "the three windows sit at their CPSCU offsets" {
    var unit = sram.Unit{};
    const blocks = unit.blocks();
    try std.testing.expectEqual(@as(u32, 0x4000_8010), blocks[0].base);
    try std.testing.expectEqual(@as(u32, 0x4000_8400), blocks[1].base);
    try std.testing.expectEqual(@as(u32, 0x10), blocks[1].size);
    try std.testing.expectEqual(@as(u32, 0x4000_8510), blocks[2].base);
    for (blocks) |block| {
        try std.testing.expect(block.size >= 4);
    }
}

test "cpscu sram guards width zero without corrupting attribution words or flipping quiet" {
    var unit: sram.Unit = .{};
    unit.write(sram.sar_address, 0, 0xFFFF_FFFF);
    unit.write(sram.sabar_base, 0, 0xFFFF_FFFF);
    unit.write(sram.esar_address, 0, 0xFFFF_FFFF);
    try std.testing.expect(unit.quiet());

    unit.write(sram.sar_address, 4, 0x10F);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sram.sar_address, 0));
    unit.write(sram.sar_address, 0, 0);
    try std.testing.expectEqual(@as(u32, 0x10F), unit.read(sram.sar_address, 4));
}

test "cpscu sram blocks expose read, peek, and write thunks and ignore unmapped addresses" {
    var unit: sram.Unit = .{};
    const blks = unit.blocks();
    const peek0 = blks[0].peekFn orelse return error.MissingPeek;
    const peek2 = blks[2].peekFn orelse return error.MissingPeek;

    blks[0].writeFn(blks[0].context, sram.sar_address, 4, 0x105);
    blks[2].writeFn(blks[2].context, sram.esar_address, 4, 1);
    try std.testing.expectEqual(@as(u32, 0x105), peek0(blks[0].context, sram.sar_address, 4));
    try std.testing.expectEqual(@as(u32, 1), peek2(blks[2].context, sram.esar_address, 4));
    try std.testing.expectEqual(@as(u32, 0), blks[1].readFn(blks[1].context, sram.sabar_base + 0x20, 4));
    blks[1].writeFn(blks[1].context, sram.sabar_base + 0x20, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 2), unit.writes);
}

test "cpscu sram saturates writes counter near maxInt keeping quiet false" {
    var unit: sram.Unit = .{ .writes = std.math.maxInt(u32) };
    unit.write(sram.esar_address, 4, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expect(!unit.quiet());
}

test "CPSCU SRAM SRAMSABAR and SRAMSAR classify Secure vs Non-Secure offsets" {
    var unit: Unit = .{};
    unit.write(cpscu_base + 0x400, 4, 0x0000_4000);
    try std.testing.expect(!unit.isNonSecureAddress(0, 0x0000));
    try std.testing.expect(!unit.isNonSecureAddress(0, 0x3FFF));
    try std.testing.expect(unit.isNonSecureAddress(0, 0x4000));
    unit.write(cpscu_base + 0x010, 4, 0x0000_0001);
    try std.testing.expect(unit.isNonSecureAddress(0, 0x0000));
}
