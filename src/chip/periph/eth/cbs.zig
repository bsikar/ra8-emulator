//! ETHA's credit-based shaper configuration and monitoring registers
//! (HUM Ch 32.3.4, 32.4.2.7-32.4.2.8).
//!
//! Configuration-change writes copy admin enable, increment, and upper-limit
//! values into their operational mirrors when the port is in CONFIG or
//! OPERATION mode; writes in DISABLE or RESET mode are ignored. EACGSM resets
//! to 0xFF (all gates open, HUM Ch 32.3.4.8). Credit evolution is not modeled.
const std = @import("std");

const eth_mode = @import("mode.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

pub const off = struct {
    pub const admin_enable: u32 = 0x0200;
    pub const config_change: u32 = 0x0204;
    pub const increment: u32 = 0x0220;
    pub const upper_limit: u32 = 0x0240;
    pub const oper_enable: u32 = 0x0260;
    pub const oper_increment: u32 = 0x0280;
    pub const oper_upper_limit: u32 = 0x02a0;
    pub const gate_state: u32 = 0x02c0;
    pub const class_count: usize = 8;
    pub const word_bytes: u32 = 4;
    pub const span: u32 = gate_state + word_bytes - admin_enable;
    pub const increment_mask: u32 = 0x000f_ffff;
    pub const upper_limit_mask: u32 = 0x7fff_ffff;
    pub const gate_state_reset: u32 = 0x0000_00ff;
};

pub const Cbs = struct {
    base: u32,
    admin_enabled: u32 = 0,
    enabled: u32 = 0,
    admin_increment: [off.class_count]u32 = @splat(0),
    admin_upper_limit: [off.class_count]u32 = @splat(off.upper_limit_mask),
    increment: [off.class_count]u32 = @splat(0),
    upper_limit: [off.class_count]u32 = @splat(off.upper_limit_mask),
    credits: [off.class_count]i64 = @splat(0),
    writes: u32 = 0,
    refused_mode: u32 = 0,
    mode: eth_mode.Mode = .disable,

    pub fn init(base: u32) Cbs {
        return .{ .base = base };
    }

    pub fn enterMode(self: *Cbs, mode: eth_mode.Mode) void {
        self.mode = mode;
        if (mode == .reset) {
            self.enabled = 0;
            self.increment = @splat(0);
            self.upper_limit = @splat(off.upper_limit_mask);
            self.credits = @splat(0);
        }
    }

    pub fn read(self: *Cbs, address: u32, width: u3) u32 {
        const relative = address -% self.base;
        if (!inWindow(relative)) return 0;
        const offset = lanes.word(relative);
        const whole = switch (offset) {
            off.admin_enable => self.admin_enabled,
            off.config_change => 0,
            off.oper_enable => self.enabled,
            off.gate_state => self.gateState(),
            else => self.classWord(offset) orelse 0,
        };
        return lanes.part(whole, lanes.lane(relative), width);
    }

    pub fn write(self: *Cbs, address: u32, width: u3, value: u32) void {
        const relative = address -% self.base;
        if (!inWindow(relative)) return;
        if (self.mode != .config and self.mode != .operation) {
            self.refused_mode +|= 1;
            return;
        }
        self.writes +|= 1;
        const offset = lanes.word(relative);
        const asked = lanes.merge(self.word(offset), lanes.lane(relative), width, value);
        switch (offset) {
            off.admin_enable => self.admin_enabled = asked & 0xff,
            off.config_change => self.apply(asked & 0xff),
            else => self.setAdminClass(offset, asked),
        }
    }

    /// Live EACGSM gate bitmap: bit i is open (1) when class i is unshaped or credit >= 0.
    pub fn gateState(self: *const Cbs) u32 {
        var gates: u32 = off.gate_state_reset;
        for (0..off.class_count) |index| {
            const bit: u32 = @as(u32, 1) << @intCast(index);
            if ((self.enabled & bit) != 0 and self.credits[index] < 0) gates &= ~bit;
        }
        return gates;
    }

    pub fn onTransmit(self: *Cbs, class: usize, send_slope: u32, ticks: u32) void {
        if (class >= off.class_count) return;
        const bit: u32 = @as(u32, 1) << @intCast(class);
        if ((self.enabled & bit) == 0) return;
        self.credits[class] -= @as(i64, send_slope) * @as(i64, ticks);
    }

    pub fn onIdle(self: *Cbs, class: usize, ticks: u32) void {
        if (class >= off.class_count) return;
        const bit: u32 = @as(u32, 1) << @intCast(class);
        if ((self.enabled & bit) == 0) return;
        const next = self.credits[class] + @as(i64, self.increment[class]) * @as(i64, ticks);
        self.credits[class] = @min(next, @as(i64, self.upper_limit[class]));
    }

    pub fn quiet(self: *const Cbs) bool {
        return self.writes == 0 and self.refused_mode == 0;
    }

    pub fn block(self: *Cbs) periph.Block {
        return .{
            .name = "ETHA-CBS",
            .base = self.base + off.admin_enable,
            .size = off.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    fn apply(self: *Cbs, changed: u32) void {
        for (0..off.class_count) |index| {
            const bit: u32 = @as(u32, 1) << @intCast(index);
            if (changed & bit == 0) continue;
            self.enabled = (self.enabled & ~bit) | (self.admin_enabled & bit);
            self.increment[index] = self.admin_increment[index];
            self.upper_limit[index] = self.admin_upper_limit[index];
        }
    }

    fn word(self: *const Cbs, offset: u32) u32 {
        return switch (offset) {
            off.admin_enable => self.admin_enabled,
            off.config_change => 0,
            off.oper_enable => self.enabled,
            off.gate_state => self.gateState(),
            else => self.classWord(offset) orelse 0,
        };
    }

    fn classWord(self: *const Cbs, offset: u32) ?u32 {
        if (slot(offset, off.increment)) |index| return self.admin_increment[index];
        if (slot(offset, off.upper_limit)) |index| return self.admin_upper_limit[index];
        if (slot(offset, off.oper_increment)) |index| return self.increment[index];
        if (slot(offset, off.oper_upper_limit)) |index| return self.upper_limit[index];
        return null;
    }

    fn setAdminClass(self: *Cbs, offset: u32, value: u32) void {
        if (slot(offset, off.increment)) |index| {
            self.admin_increment[index] = value & off.increment_mask;
            return;
        }
        if (slot(offset, off.upper_limit)) |index| {
            self.admin_upper_limit[index] = value & off.upper_limit_mask;
        }
    }
};

fn inWindow(relative: u32) bool {
    return relative >= off.admin_enable and relative < off.admin_enable + off.span;
}

fn slot(offset: u32, first: u32) ?usize {
    if (offset < first or offset >= first + off.word_bytes * off.class_count) return null;
    return (offset - first) / off.word_bytes;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Cbs = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Cbs = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

test "cbs reset values expose open gates, max upper limits, and quiet state" {
    var cbs = Cbs.init(0x4047_0000);
    try std.testing.expect(cbs.quiet());
    try std.testing.expectEqual(off.gate_state_reset, cbs.read(0x4047_0000 + off.gate_state, 4));
    try std.testing.expectEqual(@as(u32, 0), cbs.read(0x4047_0000 + off.admin_enable, 4));
    try std.testing.expectEqual(@as(u32, 0), cbs.read(0x4047_0000 + off.oper_enable, 4));
    for (0..off.class_count) |i| {
        const delta: u32 = @intCast(i * off.word_bytes);
        try std.testing.expectEqual(@as(u32, 0), cbs.read(0x4047_0000 + off.increment + delta, 4));
        try std.testing.expectEqual(off.upper_limit_mask, cbs.read(0x4047_0000 + off.upper_limit + delta, 4));
        try std.testing.expectEqual(off.upper_limit_mask, cbs.read(0x4047_0000 + off.oper_upper_limit + delta, 4));
    }
}

test "cbs refuses writes in disable and reset modes and saturates counters" {
    const base: u32 = 0x4047_0000;
    var cbs = Cbs.init(base);
    cbs.write(base + off.admin_enable, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), cbs.refused_mode);
    try std.testing.expectEqual(@as(u32, 0), cbs.writes);
    try std.testing.expect(!cbs.quiet());
    try std.testing.expectEqual(@as(u32, 0), cbs.admin_enabled);

    cbs.refused_mode = std.math.maxInt(u32);
    cbs.enterMode(.reset);
    cbs.write(base + off.admin_enable, 4, 0x01);
    try std.testing.expectEqual(std.math.maxInt(u32), cbs.refused_mode);
    try std.testing.expect(!cbs.quiet());
}

test "cbs config_change selectively copies masked admin class fields into operational mirrors" {
    const base: u32 = 0x4047_0000;
    var cbs = Cbs.init(base);
    cbs.enterMode(.config);

    cbs.write(base + off.admin_enable, 4, 0xFFFF_FF05); // classes 0 and 2 masked to 0x05
    cbs.write(base + off.increment + 0 * 4, 4, 0xFFFF_1234); // masked to 0x000F_1234
    cbs.write(base + off.upper_limit + 0 * 4, 4, 0xFFFF_5678); // masked to 0x7FFF_5678
    cbs.write(base + off.increment + 2 * 4, 4, 0x0001_ABCD);
    cbs.write(base + off.upper_limit + 2 * 4, 4, 0x0000_0200);

    // Before config_change, operational mirrors still hold reset defaults.
    try std.testing.expectEqual(@as(u32, 0), cbs.read(base + off.oper_enable, 4));
    try std.testing.expectEqual(@as(u32, 0), cbs.read(base + off.oper_increment, 4));

    // Apply only class 0 -> class 2 stays untouched.
    cbs.write(base + off.config_change, 4, 0x01);
    try std.testing.expectEqual(@as(u32, 0), cbs.read(base + off.config_change, 4));
    try std.testing.expectEqual(@as(u32, 0x01), cbs.read(base + off.oper_enable, 4));
    try std.testing.expectEqual(@as(u32, 0x000F_1234), cbs.read(base + off.oper_increment, 4));
    try std.testing.expectEqual(@as(u32, 0x7FFF_5678), cbs.read(base + off.oper_upper_limit, 4));
    try std.testing.expectEqual(@as(u32, 0), cbs.read(base + off.oper_increment + 2 * 4, 4));
    try std.testing.expectEqual(off.upper_limit_mask, cbs.read(base + off.oper_upper_limit + 2 * 4, 4));

    // Switch to operation mode and apply class 2.
    cbs.enterMode(.operation);
    cbs.write(base + off.config_change, 4, 0x04);
    try std.testing.expectEqual(@as(u32, 0x05), cbs.read(base + off.oper_enable, 4));
    try std.testing.expectEqual(@as(u32, 0x0001_ABCD), cbs.read(base + off.oper_increment + 2 * 4, 4));
    try std.testing.expectEqual(@as(u32, 0x0000_0200), cbs.read(base + off.oper_upper_limit + 2 * 4, 4));
}

test "cbs narrow byte and halfword lanes and reset clearing operational state" {
    const base: u32 = 0x4047_0000;
    var cbs = Cbs.init(base);
    cbs.enterMode(.config);
    const inc1 = base + off.increment + 4;
    cbs.write(inc1, 2, 0x3456);
    cbs.write(inc1 + 2, 1, 0xAB); // masked to low nibble 0x0B by increment_mask
    try std.testing.expectEqual(@as(u32, 0x000B_3456), cbs.read(inc1, 4));
    try std.testing.expectEqual(@as(u32, 0x34), cbs.read(inc1 + 1, 1));
    try std.testing.expectEqual(@as(u32, 0x000B), cbs.read(inc1 + 2, 2));

    cbs.write(base + off.admin_enable, 1, 0x02);
    cbs.write(base + off.config_change, 1, 0x02);
    try std.testing.expectEqual(@as(u32, 0x02), cbs.enabled);

    cbs.enterMode(.reset);
    try std.testing.expectEqual(@as(u32, 0), cbs.enabled);
    try std.testing.expectEqual(@as(u32, 0), cbs.increment[1]);
    try std.testing.expectEqual(off.upper_limit_mask, cbs.upper_limit[1]);
    try std.testing.expectEqual(@as(u32, 0x02), cbs.admin_enabled);
}

test "cbs ignores out-of-window addresses without aliasing or disturbing quiet state" {
    const base: u32 = 0x4047_0000;
    var cbs = Cbs.init(base);
    cbs.enterMode(.config);
    const blk = cbs.block();
    try std.testing.expectEqual(base + off.admin_enable, blk.base);
    try std.testing.expectEqual(off.span, blk.size);

    cbs.write(base, 4, 0xFF);
    cbs.write(base + off.admin_enable - 4, 4, 0xFF);
    cbs.write(base + off.admin_enable + off.span, 4, 0xFF);
    try std.testing.expect(cbs.quiet());
    try std.testing.expectEqual(@as(u32, 0), cbs.read(base, 4));
    try std.testing.expectEqual(@as(u32, 0), cbs.read(base + off.admin_enable + off.span, 4));
}

test "CBS credit evolution closes EACGSM gate while negative and reopens on idle recovery" {
    var c = Cbs.init(0x4036_0000);
    c.enterMode(.operation);
    c.write(0x4036_0000 + off.admin_enable, 4, 1 << 2);
    c.write(0x4036_0000 + off.increment + 8, 4, 25);
    c.write(0x4036_0000 + off.upper_limit + 8, 4, 500);
    c.write(0x4036_0000 + off.config_change, 4, 1 << 2);
    try std.testing.expectEqual(off.gate_state_reset, c.read(0x4036_0000 + off.gate_state, 4));
    c.onTransmit(2, 75, 4);
    try std.testing.expectEqual(off.gate_state_reset & ~@as(u32, 1 << 2), c.read(0x4036_0000 + off.gate_state, 4));
    c.onIdle(2, 12);
    try std.testing.expectEqual(off.gate_state_reset, c.read(0x4036_0000 + off.gate_state, 4));
}
