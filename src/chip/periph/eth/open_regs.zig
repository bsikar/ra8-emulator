//! Ancillary Ethernet setup registers touched by the GWCA open path.
//!
//! The firmware programs these configuration and interrupt words before it
//! starts the gateway. The modeled MAC, gateway, forwarding and timer blocks
//! own behavior; this bank only retains setup words with no modeled side effect.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

pub const addresses = [_]u32{
    0x403C_D004, 0x403C_D010, 0x403C_D020,
    0x403C_D080, 0x403C_D08C, 0x403C_D184,
    0x403C_D188, 0x403C_D204, 0x403C_D208,
    0x403C_D214, 0x403C_D218, 0x403C_D224,
    0x403C_D228, 0x403C_D234, 0x403C_D238,
    0x403C_E008, 0x403C_E00C, 0x403E_1400,
    0x403E_1408,
};

const windows = [_][2]u32{
    .{ 0x403C_D004, 0x7C },
    .{ 0x403C_D080, 0x04 },
    .{ 0x403C_D08C, 0x1B0 },
    .{ 0x403C_E008, 0x08 },
    .{ 0x403E_1400, 0x0C },
};

pub const Bank = struct {
    values: [addresses.len]u32 = @splat(0),
    writes: u32 = 0,

    pub fn read(self: *const Bank, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        const index = find(address) orelse return 0;
        const aligned = lanes.word(address);
        if (aligned == 0x403C_E008 or aligned == 0x403C_E00C) return 0;
        return lanes.part(self.values[index], address & 3, width);
    }

    pub fn write(self: *Bank, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        self.writes +|= 1;
        const index = find(address) orelse return;
        const aligned = lanes.word(address);
        if (aligned == 0x403C_E008 or aligned == 0x403C_E00C) return;
        self.values[index] = lanes.merge(self.values[index], address & 3, width, value);
    }

    pub fn blocks(self: *Bank) [windows.len]periph.Block {
        var result: [windows.len]periph.Block = undefined;
        for (&result, windows) |*block, window| {
            block.* = .{
                .name = "ETH-SETUP",
                .base = window[0],
                .size = window[1],
                .context = self,
                .readFn = readThunk,
                .writeFn = writeThunk,
                .peekFn = readThunk,
            };
        }
        return result;
    }

    pub fn quiet(self: *const Bank) bool {
        return self.writes == 0;
    }
};

fn find(address: u32) ?usize {
    for (addresses, 0..) |at, index| {
        if (address >= at and address < at + 4) return index;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Bank = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Bank = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const open_regs = @This();

test "setup words retain writes and reserved GWCA words read zero" {
    var bank: open_regs.Bank = .{};
    bank.write(0x403C_D204, 4, 0xA5);
    bank.write(0x403C_E008, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0xA5), bank.read(0x403C_D204, 4));
    try std.testing.expectEqual(@as(u32, 0), bank.read(0x403C_E008, 4));
    try std.testing.expectEqual(@as(usize, 5), bank.blocks().len);
}

test "narrow accesses to zeroed setup registers stay zero across all byte lanes" {
    var bank = Bank{};
    bank.write(0x403C_E009, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0), bank.read(0x403C_E009, 1));
    try std.testing.expectEqual(@as(u32, 0), bank.read(0x403C_E008, 4));
}

test "open_regs guards width zero without corrupting words or flipping quiet" {
    var bank: open_regs.Bank = .{};
    try std.testing.expect(bank.quiet());

    bank.write(0x403C_D004, 0, 0xDEAD_BEEF);
    try std.testing.expect(bank.quiet());
    try std.testing.expectEqual(@as(u32, 0), bank.read(0x403C_D004, 4));

    bank.write(0x403C_D004, 4, 0x1122_3344);
    try std.testing.expect(!bank.quiet());
    try std.testing.expectEqual(@as(u32, 0), bank.read(0x403C_D004, 0));
    bank.write(0x403C_D004, 0, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), bank.read(0x403C_D004, 4));
}

test "open_regs merges narrow byte and halfword writes across retained registers" {
    var bank: open_regs.Bank = .{};
    bank.write(0x403E_1400, 4, 0xAABB_CCDD);
    bank.write(0x403E_1401, 1, 0x55);
    bank.write(0x403E_1402, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0x1234_55DD), bank.read(0x403E_1400, 4));
    try std.testing.expectEqual(@as(u32, 0x55), bank.read(0x403E_1401, 1));
    try std.testing.expectEqual(@as(u32, 0x1234), bank.read(0x403E_1402, 2));
}

test "open_regs blocks expose read, peek, and write thunks across all five windows" {
    var bank: open_regs.Bank = .{};
    const blks = bank.blocks();
    const peek = blks[0].peekFn orelse return error.MissingPeek;

    blks[0].writeFn(blks[0].context, 0x403C_D010, 4, 0xCAFE_0001);
    try std.testing.expectEqual(@as(u32, 0xCAFE_0001), blks[0].readFn(blks[0].context, 0x403C_D010, 4));
    try std.testing.expectEqual(@as(u32, 0xCAFE_0001), peek(blks[0].context, 0x403C_D010, 4));

    // Unmapped gap addresses read 0 and ignore writes safely.
    try std.testing.expectEqual(@as(u32, 0), blks[0].readFn(blks[0].context, 0x403C_D008, 4));
    blks[0].writeFn(blks[0].context, 0x403C_D008, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), blks[0].readFn(blks[0].context, 0x403C_D008, 4));
}

test "open_regs retains all 17 non-zeroed addresses and saturates write counter" {
    var bank: open_regs.Bank = .{};
    for (open_regs.addresses, 0..) |addr, idx| {
        const pattern: u32 = 0x1000_0000 | @as(u32, @intCast(idx + 1));
        bank.write(addr, 4, pattern);
        const want: u32 = if (addr == 0x403C_E008 or addr == 0x403C_E00C) 0 else pattern;
        try std.testing.expectEqual(want, bank.read(addr, 4));
    }

    bank.writes = std.math.maxInt(u32);
    bank.write(0x403C_D004, 4, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), bank.writes);
    try std.testing.expect(!bank.quiet());
}
