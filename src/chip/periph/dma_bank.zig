//! The shared DMA module bank at 0x4000_A800 (R_DMA): the activation gate
//! over all eight DMAC channels, and a shadow for the rest of it.
//!
//! Only the first register, DMAST.DMST, is modelled. It is the gate a driver
//! sets before arming any channel, and dev ignores it entirely: there the
//! whole bank is a transparent shadow, so an image that programmed a channel
//! and never started the module copies happily in the emulator and moves
//! nothing on a bench. The registers behind DMAST (DMECHR, the per-channel
//! event links) are shadowed rather than guessed at, because this part's
//! layout for them is not established here; an access to one reads back what
//! was written and does nothing else, and the count of those is reported.
const std = @import("std");

const periph = @import("registry.zig");

pub const win_base: u32 = 0x4000_A800;
pub const dmac1_win_base: u32 = 0x4000_B800;
pub const win_span: u32 = 0xA0;

pub const off = struct {
    pub const dmast: u32 = 0x00;
};

pub const field = struct {
    /// DMAST.DMST b0: with this clear, no channel transfers.
    pub const dmst: u8 = 0x01;
};

pub const Bank = struct {
    dmast: u8 = 0,
    shadow: [win_span]u8 = @splat(0),
    /// Accesses to a register in this bank that is shadowed and not modelled.
    unmodelled: u32 = 0,

    pub fn init() Bank {
        return .{};
    }

    pub fn started(self: *const Bank) bool {
        return self.dmast & field.dmst != 0;
    }

    pub fn quiet(self: *const Bank) bool {
        return self.dmast == 0 and self.unmodelled == 0;
    }

    pub fn read(self: *Bank, address: u32, width: u3) u32 {
        return self.readAt(win_base, address, width);
    }

    pub fn readAt(self: *Bank, base: u32, address: u32, width: u3) u32 {
        const offset = address -% base;
        if (offset >= win_span) return 0;
        if (offset == off.dmast) return self.dmast;
        self.unmodelled +%= 1;
        const span: usize = @min(@as(usize, width), 4);
        var value: u32 = 0;
        for (0..span) |i| {
            const at = offset + i;
            if (at < win_span) value |= @as(u32, self.shadow[at]) << @intCast(8 * i);
        }
        return value;
    }

    pub fn write(self: *Bank, address: u32, width: u3, value: u32) void {
        self.writeAt(win_base, address, width, value);
    }

    pub fn writeAt(self: *Bank, base: u32, address: u32, width: u3, value: u32) void {
        const offset = address -% base;
        if (offset >= win_span) return;
        if (offset == off.dmast) {
            self.dmast = @as(u8, @truncate(value)) & field.dmst;
            return;
        }
        self.unmodelled +%= 1;
        const span: usize = @min(@as(usize, width), 4);
        for (0..span) |i| {
            const at = offset + i;
            if (at < win_span) self.shadow[at] = @truncate(value >> @intCast(8 * i));
        }
    }

    pub fn block(self: *Bank) periph.Block {
        return .{
            .name = "DMA module",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    pub fn block1(self: *Bank) periph.Block {
        return .{
            .name = "DMA1 module",
            .base = dmac1_win_base,
            .size = win_span,
            .context = self,
            .readFn = read1Thunk,
            .writeFn = write1Thunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Bank = @ptrCast(@alignCast(context));
    return self.readAt(win_base, address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Bank = @ptrCast(@alignCast(context));
    self.writeAt(win_base, address, width, value);
}

fn read1Thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Bank = @ptrCast(@alignCast(context));
    return self.readAt(dmac1_win_base, address, width);
}

fn write1Thunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Bank = @ptrCast(@alignCast(context));
    self.writeAt(dmac1_win_base, address, width, value);
}

const dma_bank = @This();

test "the module is stopped out of reset" {
    var bank = dma_bank.Bank.init();
    try std.testing.expect(!bank.started());
    try std.testing.expect(bank.quiet());
}

test "DMAST.DMST starts the module and reads back" {
    var bank = dma_bank.Bank.init();
    bank.write(dma_bank.win_base, 1, dma_bank.field.dmst);
    try std.testing.expect(bank.started());
    try std.testing.expectEqual(
        @as(u32, dma_bank.field.dmst),
        bank.read(dma_bank.win_base, 1),
    );
}

test "a register behind DMAST is shadowed and counted, not modelled" {
    var bank = dma_bank.Bank.init();
    bank.write(dma_bank.win_base + 0x40, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), bank.read(dma_bank.win_base + 0x40, 4));
    try std.testing.expectEqual(@as(u32, 2), bank.unmodelled);
    try std.testing.expect(!bank.quiet());
}

test "an access past the end of the bank reads zero and writes nothing" {
    var bank = dma_bank.Bank.init();
    bank.write(dma_bank.win_base + dma_bank.win_span, 4, 0x55);
    try std.testing.expectEqual(@as(u32, 0), bank.read(dma_bank.win_base + dma_bank.win_span, 4));
}

test "out-of-window accesses stay quiet, oversized widths clamp, and DMAST masks reserved bits" {
    var bank = dma_bank.Bank.init();
    bank.write(dma_bank.win_base - 1, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), bank.read(dma_bank.win_base - 1, 4));
    try std.testing.expect(bank.quiet());
    bank.write(dma_bank.win_base + 0x40, 7, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), bank.read(dma_bank.win_base + 0x40, 7));
    bank.write(dma_bank.win_base, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, dma_bank.field.dmst), bank.read(dma_bank.win_base, 1));
}
