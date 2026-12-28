//! ETHA agent registers beyond the mode pair (RA8EMU-291): the per-class TX
//! queue depth words and the three error-interrupt groups.
//!
//! Offsets are the firmware's ra8_hal/regs/etha.zig ra8_etha_off_t, from each
//! port's ETHA base (0x403C_A000, 0x403C_C000):
//!   EATDQDC0..7      +0x060..+0x07C  per-class queue depth configuration
//!   EAEIS/E/D 0..2   +0x500..+0x528  error IRQ status, enable, disable
//! eth_loopback and eth_tsn_tas_demo write both groups while bringing a port
//! up; unmodelled, the stores fell to the sparse bus.
//!
//! EAEIEn AND EAEIDn ARE A SET/CLEAR PAIR over one enable mask: a 1 written
//! to EAEIEn turns that error source on, a 1 written to EAEIDn turns it off,
//! and EAEIEn reads the mask back. EAEIDn reads 0. The driver writes all ones
//! to EAEIDn and then its own mask to EAEIEn (ra8_hal/etha.zig).
//!
//! NO ERRORS ARE RAISED. EAEISn reads 0 and a store to it changes nothing,
//! because the model has no queue overflow or frame error to report. The
//! queue depth words are held as written: nothing here limits a queue.
//!
//! The ESWM power domain gate that eth.zig applies to EAMC/EAMS is not
//! applied here. Recorded, not enforced.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const off = struct {
    pub const eatdqdc0: u32 = 0x060;
    pub const class_count: u32 = 8;
    pub const queue_span: u32 = class_count * 4;
    pub const eaeis0: u32 = 0x500;
    /// EAEIS, EAEIE and EAEID repeat every 0x10 for groups 0..2.
    pub const group_stride: u32 = 0x10;
    pub const group_count: u32 = 3;
    pub const error_span: u32 = 0x2C;
    /// Inside a group: status +0x0, enable +0x4, disable +0x8.
    pub const status: u32 = 0x0;
    pub const enable: u32 = 0x4;
    pub const disable: u32 = 0x8;
};

pub const Agent = struct {
    base: u32,
    depth: [off.class_count]u32 = @splat(0),
    enabled: [off.group_count]u32 = @splat(0),
    /// Stores that landed on either window.
    writes: u32 = 0,

    pub fn init(base: u32) Agent {
        return .{ .base = base };
    }

    pub fn quiet(self: *const Agent) bool {
        return self.writes == 0;
    }

    pub fn read(self: *const Agent, address: u32, width: u3) u32 {
        if (width == 0 or address < self.base) return 0;
        const offset = address - self.base;
        const lane = offset & 0x3;
        if (depthIndex(offset)) |idx| return lanes.part(self.depth[idx], lane, width);
        const at = errorSlot(offset) orelse return 0;
        if (at.kind != off.enable) return 0;
        return lanes.part(self.enabled[at.group], lane, width);
    }

    pub fn write(self: *Agent, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < self.base) return;
        const offset = address - self.base;
        const lane = offset & 0x3;
        if (depthIndex(offset)) |idx| {
            self.depth[idx] = lanes.merge(self.depth[idx], lane, width, value);
            self.writes +|= 1;
            return;
        }
        const at = errorSlot(offset) orelse return;
        const bits = lanes.merge(0, lane, width, value);
        const mask = &self.enabled[at.group];
        switch (at.kind) {
            off.enable => mask.* |= bits,
            off.disable => mask.* &= ~bits,
            else => {},
        }
        self.writes +|= 1;
    }

    fn depthIndex(offset: u32) ?usize {
        if (offset < off.eatdqdc0 or offset >= off.eatdqdc0 + off.queue_span) return null;
        return (offset - off.eatdqdc0) / 4;
    }

    /// The queue depth window and the error-interrupt window.
    pub fn blocks(self: *Agent) [2]periph.Block {
        return .{
            self.window("ETHA-EATDQDC", off.eatdqdc0, off.queue_span),
            self.window("ETHA-EAEI", off.eaeis0, off.error_span),
        };
    }

    fn window(self: *Agent, name: []const u8, at: u32, size: u32) periph.Block {
        return .{
            .name = name,
            .base = self.base + at,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

const Slot = struct { group: usize, kind: u32 };

fn errorSlot(offset: u32) ?Slot {
    if (offset < off.eaeis0 or offset >= off.eaeis0 + off.error_span) return null;
    const inside = offset - off.eaeis0;
    return .{
        .group = inside / off.group_stride,
        .kind = (inside % off.group_stride) & ~@as(u32, 0x3),
    };
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Agent = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Agent = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const agent = @This();

const test_base: u32 = 0x403C_A000;

fn reg(offset: u32) u32 {
    return test_base + offset;
}

test "a port nothing touched stays out of the report" {
    var unit = agent.Agent.init(test_base);
    try std.testing.expect(unit.quiet());
}

test "each class keeps its own queue depth word" {
    var unit = agent.Agent.init(test_base);
    for (0..agent.off.class_count) |i| {
        const at: u32 = @intCast(i);
        unit.write(reg(agent.off.eatdqdc0 + 4 * at), 4, 0x100 + at);
    }
    try std.testing.expectEqual(@as(u32, 0x100), unit.read(reg(agent.off.eatdqdc0), 4));
    try std.testing.expectEqual(@as(u32, 0x107), unit.read(reg(agent.off.eatdqdc0 + 0x1C), 4));
    try std.testing.expect(!unit.quiet());
}

test "enable sets bits, disable clears them, enable reads the mask" {
    var unit = agent.Agent.init(test_base);
    const group1 = agent.off.eaeis0 + agent.off.group_stride;
    unit.write(reg(group1 + agent.off.disable), 4, 0xFFFF_FFFF);
    unit.write(reg(group1 + agent.off.enable), 4, 0x0000_00F0);
    unit.write(reg(group1 + agent.off.enable), 4, 0x0000_0003);
    unit.write(reg(group1 + agent.off.disable), 4, 0x0000_0010);
    try std.testing.expectEqual(@as(u32, 0xE3), unit.read(reg(group1 + agent.off.enable), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(group1 + agent.off.disable), 4));
}

test "the three groups hold separate masks" {
    var unit = agent.Agent.init(test_base);
    for (0..agent.off.group_count) |g| {
        const at = agent.off.eaeis0 + agent.off.group_stride * @as(u32, @intCast(g));
        unit.write(reg(at + agent.off.enable), 4, @as(u32, 1) << @intCast(g));
    }
    const last = agent.off.eaeis0 + 2 * agent.off.group_stride;
    try std.testing.expectEqual(@as(u32, 1), unit.read(reg(agent.off.eaeis0 + agent.off.enable), 4));
    try std.testing.expectEqual(@as(u32, 4), unit.read(reg(last + agent.off.enable), 4));
}

test "error status reads 0 and ignores stores" {
    var unit = agent.Agent.init(test_base);
    unit.write(reg(agent.off.eaeis0), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(agent.off.eaeis0), 4));
}

test "both windows sit on the bus at the port's base" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = agent.Agent.init(test_base);
    for (unit.blocks()) |block| {
        try bus.add(block);
    }
    bus.write(reg(agent.off.eatdqdc0 + 4), 4, 0x55);
    bus.write(reg(agent.off.eaeis0 + agent.off.enable), 4, 0x9);
    try std.testing.expectEqual(@as(u32, 0x55), unit.depth[1]);
    try std.testing.expectEqual(@as(u32, 0x9), unit.enabled[0]);
}

test "eth agent guards width zero and below-base addresses without mutating state or quiet" {
    var unit = agent.Agent.init(test_base);
    unit.write(reg(agent.off.eatdqdc0), 0, 0xFFFF_FFFF);
    unit.write(reg(agent.off.eaeis0 + agent.off.enable), 0, 0xFFFF_FFFF);
    unit.write(test_base - 4, 4, 0xFFFF_FFFF);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_base - 4, 4));

    unit.write(reg(agent.off.eatdqdc0), 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(agent.off.eatdqdc0), 0));
    unit.write(reg(agent.off.eatdqdc0), 0, 0);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.read(reg(agent.off.eatdqdc0), 4));
}

test "eth agent supports narrow lane access and exposes peekFn on both windows" {
    var unit = agent.Agent.init(test_base);
    const blks = unit.blocks();
    const peek0 = blks[0].peekFn orelse return error.MissingPeek;
    const peek1 = blks[1].peekFn orelse return error.MissingPeek;

    blks[0].writeFn(blks[0].context, reg(agent.off.eatdqdc0), 4, 0x1122_3344);
    blks[0].writeFn(blks[0].context, reg(agent.off.eatdqdc0 + 1), 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0x1122_AA44), peek0(blks[0].context, reg(agent.off.eatdqdc0), 4));

    blks[1].writeFn(blks[1].context, reg(agent.off.eaeis0 + agent.off.enable + 1), 1, 0x0F);
    try std.testing.expectEqual(@as(u32, 0x0000_0F00), peek1(blks[1].context, reg(agent.off.eaeis0 + agent.off.enable), 4));
    blks[1].writeFn(blks[1].context, reg(agent.off.eaeis0 + agent.off.disable + 1), 1, 0x05);
    try std.testing.expectEqual(@as(u32, 0x0000_0A00), unit.read(reg(agent.off.eaeis0 + agent.off.enable), 4));
}

test "eth agent saturates writes counter near maxInt across both depth and error paths" {
    var unit = agent.Agent.init(test_base);
    unit.writes = std.math.maxInt(u32);
    unit.write(reg(agent.off.eatdqdc0), 4, 1);
    unit.write(reg(agent.off.eaeis0 + agent.off.enable), 4, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expect(!unit.quiet());
}
