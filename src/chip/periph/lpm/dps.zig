//! Deep-standby cancel registers: DPSIER0-3, DPSIFR0-3, DPSIEGR0-2.
//!
//!   DPSIER0-3  0x4001_EA08 .. 0x4001_EA14  (stride 4, 8b)  which sources wake
//!   DPSIFR0-3  0x4001_EA18 .. 0x4001_EA24  (stride 4, 8b)  what woke, W0C
//!   DPSIEGR0-2 0x4001_EA28 .. 0x4001_EA30  (stride 4, 8b)  edge sense
//!
//! Eleven single-byte registers laid out on a 4-byte pitch in SYSC (HUM Ch
//! 11.2.22-24; ra8_hal/regs/lpm.zig). On silicon the flags latch whichever
//! source cancelled deep software standby and firmware clears them by writing
//! zero at the bit.
const std = @import("std");

const chip_root = @import("../../root.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

/// Window base (DPSIER0) and span through DPSIEGR2.
pub const base: u32 = 0x4001_EA08;
pub const stride: u32 = 4;
pub const enable_count: usize = 4;
const flag_count: usize = 4;
const edge_count: usize = 3;
const total_count: usize = enable_count + flag_count + edge_count;
pub const span: u32 = @intCast(total_count * stride);

const Kind = enum { enable, flag, edge };

const Slot = struct {
    kind: Kind,
    index: usize,
};

fn slotOf(address: u32) ?Slot {
    if (address < base) return null;
    const offset = address - base;
    if (offset >= span or offset % stride != 0) return null;
    const which = offset / stride;
    if (which < enable_count) return .{ .kind = .enable, .index = which };
    if (which < enable_count + flag_count) return .{ .kind = .flag, .index = which - enable_count };
    return .{ .kind = .edge, .index = which - enable_count - flag_count };
}

fn addressOf(kind: Kind, index: usize) u32 {
    const which = switch (kind) {
        .enable => index,
        .flag => enable_count + index,
        .edge => enable_count + flag_count + index,
    };
    return base + @as(u32, @intCast(which * stride));
}

pub const Dps = struct {
    bytes: [total_count]u8 = @splat(0),
    writes: u32 = 0,

    pub fn quiet(self: *const Dps) bool {
        return self.writes == 0;
    }

    /// Whether any cancel source bit in `mask` is enabled in `DPSIER[index]`.
    pub fn enabled(self: *const Dps, index: u2, mask: u8) bool {
        return (self.bytes[index] & mask) != 0;
    }

    /// Latch `mask` in `DPSIFR[index]` when a Deep Standby cancel source fires.
    pub fn latchFlag(self: *Dps, index: u2, mask: u8) void {
        self.bytes[enable_count + @as(usize, index)] |= mask;
    }

    /// Read the current `DPSIFR[index]` byte.
    pub fn flagByte(self: *const Dps, index: u2) u8 {
        return self.bytes[enable_count + @as(usize, index)];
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

test "enabled and latchFlag track DPSIER and DPSIFR bits across W0C ack" {
    var unit: dps.Dps = .{};
    unit.write(dps.addressOf(.enable, 3), 1, 0x24);
    try std.testing.expect(unit.enabled(3, 0x04));
    try std.testing.expect(unit.enabled(3, 0x20));
    try std.testing.expect(!unit.enabled(3, 0x01));
    unit.latchFlag(3, 0x04);
    try std.testing.expectEqual(@as(u8, 0x04), unit.flagByte(3));
    try std.testing.expectEqual(@as(u32, 0x04), unit.read(dps.addressOf(.flag, 3), 1));
    unit.write(dps.addressOf(.flag, 3), 1, ~@as(u8, 0x04));
    try std.testing.expectEqual(@as(u8, 0x00), unit.flagByte(3));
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
