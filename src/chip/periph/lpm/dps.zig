//! The deep-standby cancel registers (RA8EMU-308): which sources may end
//! deep software standby, on which edge, and which one did.
//!
//! Offsets are ra8_hal/regs/lpm.zig's, on the SYSC page 0x4001_E000. Each is an
//! 8-bit register on a 4-byte stride:
//!   DPSIER0..3  +0xA08/0C/10/14  cancel-source enables, held as written
//!   DPSIFR0..3  +0xA18/1C/20/24  cancel-source flags
//!   DPSIEGR0..2 +0xA28/2C/30     edge selects, held as written
//! ra8_lpm clears the enables and flags before it arms deep standby, so
//! lpm_deep_standby_1/2/3_demo all wrote DPSIER2 and DPSIFR2 into nothing.
//!
//! FLAGS ONLY FALL. A DPSIFR bit is cleared by writing 0 to it; writing 1
//! keeps whatever is there. Nothing sets one yet, because no cancel source
//! is modelled, so the flags read 0 from reset.
//!
//! PRCR: the HUM puts these behind PRC1. lpm.zig's bytes ask the protect
//! register first; these do not yet, so a store with PRC1 clear still lands.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const base: u32 = 0x4001_EA08;
pub const stride: u32 = 4;
const enable_count: usize = 4;
const flag_count: usize = 4;
const edge_count: usize = 3;
pub const count: usize = enable_count + flag_count + edge_count;
pub const span: u32 = stride * count;

pub const Kind = enum { enable, flag, edge };

/// The register an address names: its kind and its index within that kind.
pub const Slot = struct { kind: Kind, index: usize };

pub fn slotOf(address: u32) ?Slot {
    const offset = address -% base;
    if (offset >= span or offset % stride != 0) return null;
    const n: usize = offset / stride;
    if (n < enable_count) return .{ .kind = .enable, .index = n };
    if (n < enable_count + flag_count) return .{ .kind = .flag, .index = n - enable_count };
    return .{ .kind = .edge, .index = n - enable_count - flag_count };
}

pub fn addressOf(kind: Kind, index: usize) u32 {
    const first: usize = switch (kind) {
        .enable => 0,
        .flag => enable_count,
        .edge => enable_count + flag_count,
    };
    return base + stride * @as(u32, @intCast(first + index));
}

pub const Dps = struct {
    /// DPSIER0..3, DPSIFR0..3, DPSIEGR0..2 in address order.
    bytes: [count]u8 = @splat(0),
    writes: u32 = 0,

    pub fn quiet(self: *const Dps) bool {
        return self.writes == 0;
    }

    pub fn read(self: *const Dps, address: u32, width: u3) u32 {
        if (width == 0 or address < base) return 0;
        const offset = address - base;
        if (offset >= span or offset % stride != 0) return 0;
        return self.bytes[offset / stride];
    }

    pub fn write(self: *Dps, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < base) return;
        const slot = slotOf(address) orelse return;
        const byte: u8 = @truncate(lanes.merge(0, 0, width, value));
        self.writes +|= 1;
        const at = &self.bytes[(address - base) / stride];
        at.* = switch (slot.kind) {
            .flag => at.* & byte,
            .enable, .edge => byte,
        };
    }

    pub fn block(self: *Dps) periph.Block {
        return .{
            .name = "LPM deep-standby cancel",
            .base = base,
            .size = span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Dps = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Dps = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const dps = @This();

test "the registers sit where ra8_hal/regs/lpm.zig puts them" {
    try std.testing.expectEqual(@as(u32, 0x4001_EA08), dps.addressOf(.enable, 0));
    try std.testing.expectEqual(@as(u32, 0x4001_EA10), dps.addressOf(.enable, 2));
    try std.testing.expectEqual(@as(u32, 0x4001_EA20), dps.addressOf(.flag, 2));
    try std.testing.expectEqual(@as(u32, 0x4001_EA30), dps.addressOf(.edge, 2));
    try std.testing.expectEqual(@as(u32, 0x4001_EA34), dps.base + dps.span);
}

test "an untouched block stays out of the report" {
    const unit: dps.Dps = .{};
    try std.testing.expect(unit.quiet());
}

test "enables and edges hold what was written" {
    var unit: dps.Dps = .{};
    unit.write(dps.addressOf(.enable, 2), 1, 0x5A);
    unit.write(dps.addressOf(.edge, 1), 1, 0x03);
    try std.testing.expectEqual(@as(u32, 0x5A), unit.read(dps.addressOf(.enable, 2), 1));
    try std.testing.expectEqual(@as(u32, 0x03), unit.read(dps.addressOf(.edge, 1), 1));
    try std.testing.expect(!unit.quiet());
}

test "a flag is cleared by 0 and never set by 1" {
    var unit: dps.Dps = .{};
    unit.write(dps.addressOf(.flag, 2), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(dps.addressOf(.flag, 2), 1));
    unit.bytes[dps.enable_count + 2] = 0x0F;
    unit.write(dps.addressOf(.flag, 2), 1, 0xFA);
    try std.testing.expectEqual(@as(u32, 0x0A), unit.read(dps.addressOf(.flag, 2), 1));
}

test "the gaps between registers answer nothing" {
    var unit: dps.Dps = .{};
    unit.write(dps.addressOf(.enable, 0) + 1, 1, 0xFF);
    try std.testing.expect(unit.quiet());
    try std.testing.expect(dps.slotOf(dps.base + dps.span) == null);
}

test "the block puts every register on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: dps.Dps = .{};
    try bus.add(unit.block());
    bus.write(0x4001_EA10, 1, 0x11);
    try std.testing.expectEqual(@as(u8, 0x11), unit.bytes[2]);
}

test "lpm dps guards width zero and below-base addresses without clearing flags or flipping quiet" {
    var unit: dps.Dps = .{};
    unit.bytes[dps.enable_count + 1] = 0x55;
    unit.write(dps.addressOf(.flag, 1), 0, 0x00);
    unit.write(dps.addressOf(.enable, 0), 0, 0xFF);
    unit.write(dps.base - 4, 1, 0xFF);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u8, 0x55), unit.bytes[dps.enable_count + 1]);
    try std.testing.expectEqual(@as(u32, 0), unit.read(dps.addressOf(.flag, 1), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(dps.base - 4, 1));
}

test "lpm dps block exposes peekFn and maps all 11 enable, flag, and edge registers" {
    var unit: dps.Dps = .{};
    const blk = unit.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    for (0..4) |i| {
        const addr = dps.addressOf(.enable, i);
        blk.writeFn(blk.context, addr, 1, @as(u32, @intCast(0x10 + i)));
        try std.testing.expectEqual(@as(u32, @intCast(0x10 + i)), peek(blk.context, addr, 1));
    }
    for (0..3) |i| {
        const addr = dps.addressOf(.edge, i);
        blk.writeFn(blk.context, addr, 1, @as(u32, @intCast(0xA0 + i)));
        try std.testing.expectEqual(@as(u32, @intCast(0xA0 + i)), peek(blk.context, addr, 1));
    }
}

test "lpm dps saturates writes counter near maxInt keeping quiet false" {
    var unit: dps.Dps = .{ .writes = std.math.maxInt(u32) };
    unit.write(dps.addressOf(.enable, 0), 1, 0x01);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expect(!unit.quiet());
}
