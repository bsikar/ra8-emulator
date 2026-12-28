//! MFWD, the R-Switch forwarding engine (RA8EMU-291 slice 2): its control
//! words and the per-port forwarding configuration.
//!
//! Offsets are the firmware's, from the MFWD base 0x403C_0000:
//!   MFWD_CTRL +0x00, MFWD_STS +0x04, MFWD_IE +0x08, MFWD_ICLR +0x0C
//!     (r_mfwd_regs_t in ra8_hal/regs/ether.zig)
//!   FWPBFC0[p] +0x4A00 + 0x10*p, FWPBFCSDC0[p] +0x4A04 + 0x10*p, p = 0..2
//!     (ra8_hal/eth_mfwd.zig, quoting the CMSIS R7KA8D2KF_core0.h layout)
//! eth_l3switch_forward_demo writes all of them; unmodelled, the stores fell
//! to the sparse bus.
//!
//! NOTHING IS FORWARDED BY THESE WORDS. PBDV (FWPBFC0 bits 6:0, the ports a
//! frame may go to) and PBCSD (FWPBFCSDC0 bits 6:0, the host queue) are held
//! as written so the driver's read-modify-write keeps its other bits, but the
//! frames the gateway moves take no route from them.
//!
//! STATUS: MFWD_STS holds what was written and MFWD_ICLR clears the bits it
//! is given, so the driver's clear sequence ends with STS 0. The model raises
//! no forwarding events, so nothing ever sets a bit on its own. ICLR reads 0.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const base: u32 = 0x403C_0000;

pub const off = struct {
    pub const ctrl: u32 = 0x00;
    pub const sts: u32 = 0x04;
    pub const ie: u32 = 0x08;
    pub const iclr: u32 = 0x0C;
    pub const control_span: u32 = 0x10;
    pub const fwpbfc0: u32 = 0x4A00;
    pub const fwpbfcsdc0: u32 = 0x4A04;
    pub const port_stride: u32 = 0x10;
    /// FWPBFC and FWPBFCSDC: the two words of one port's slot.
    pub const port_span: u32 = 0x8;
    pub const port_count: usize = 3;
    pub const fwpc10: u32 = 0x104;
    pub const fwpc11: u32 = 0x114;
    pub const fwpc12: u32 = 0x124;
    pub const dde: u32 = 1;
};

pub const Forward = struct {
    ctrl: u32 = 0,
    sts: u32 = 0,
    ie: u32 = 0,
    /// FWPBFC0 and FWPBFCSDC0 for ports 0, 1 and the host port.
    ports: [off.port_count][2]u32 = @splat(.{ 0, 0 }),
    /// FWPC10/11/12.DDE selects the extended descriptor format per agent.
    fwpc: [3]u32 = .{ 0, 0, 0 },
    /// Stores that landed anywhere here.
    writes: u32 = 0,

    pub fn quiet(self: *const Forward) bool {
        return self.writes == 0;
    }

    fn slot(self: *Forward, offset: u32) ?*u32 {
        const aligned = offset & ~@as(u32, 0x3);
        switch (aligned) {
            off.ctrl => return &self.ctrl,
            off.sts => return &self.sts,
            off.ie => return &self.ie,
            off.fwpc10 => return &self.fwpc[0],
            off.fwpc11 => return &self.fwpc[1],
            off.fwpc12 => return &self.fwpc[2],
            else => {},
        }
        if (aligned < off.fwpbfc0) return null;
        const inside = aligned - off.fwpbfc0;
        const port = inside / off.port_stride;
        const word = inside % off.port_stride;
        if (port >= off.port_count or word >= off.port_span) return null;
        return &self.ports[port][word / 4];
    }

    pub fn read(self: *Forward, address: u32, width: u3) u32 {
        const offset = address -% base;
        const found = self.slot(offset) orelse return 0;
        return lanes.part(found.*, offset & 0x3, width);
    }

    pub fn write(self: *Forward, address: u32, width: u3, value: u32) void {
        const offset = address -% base;
        if (offset & ~@as(u32, 0x3) == off.iclr) {
            self.writes +%= 1;
            self.sts &= ~lanes.merge(0, offset & 0x3, width, value);
            return;
        }
        const found = self.slot(offset) orelse return;
        self.writes +%= 1;
        found.* = lanes.merge(found.*, offset & 0x3, width, value);
    }

    /// The control window and one window per port slot.
    pub fn blocks(self: *Forward) [2 + off.port_count]periph.Block {
        var out: [2 + off.port_count]periph.Block = undefined;
        out[0] = self.window("MFWD", base, off.control_span);
        out[1] = self.window("MFWD-FWPC", base + off.fwpc10, 0x24);
        for (0..off.port_count) |p| {
            const at = base + off.fwpbfc0 + off.port_stride * @as(u32, @intCast(p));
            out[2 + p] = self.window("MFWD-FWPBFC", at, off.port_span);
        }
        return out;
    }

    fn window(self: *Forward, name: []const u8, at: u32, size: u32) periph.Block {
        return .{
            .name = name,
            .base = at,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Forward = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Forward = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const forward = @This();

fn reg(offset: u32) u32 {
    return forward.base + offset;
}

fn test_port(p: u32, word: u32) u32 {
    return reg(forward.off.fwpbfc0 + forward.off.port_stride * p + word);
}

test "an engine nothing touched stays out of the report" {
    var unit: forward.Forward = .{};
    try std.testing.expect(unit.quiet());
}

test "control and enable read back what was written" {
    var unit: forward.Forward = .{};
    unit.write(reg(forward.off.ctrl), 4, 0x1);
    unit.write(reg(forward.off.ie), 4, 0xF0);
    try std.testing.expectEqual(@as(u32, 0x1), unit.read(reg(forward.off.ctrl), 4));
    try std.testing.expectEqual(@as(u32, 0xF0), unit.read(reg(forward.off.ie), 4));
    try std.testing.expect(!unit.quiet());
}

test "ICLR clears the status bits it is given and reads 0" {
    var unit: forward.Forward = .{ .sts = 0x0F };
    unit.write(reg(forward.off.iclr), 4, 0x05);
    try std.testing.expectEqual(@as(u32, 0x0A), unit.read(reg(forward.off.sts), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(forward.off.iclr), 4));
}

test "each port keeps its own PBDV and PBCSD words" {
    var unit: forward.Forward = .{};
    unit.write(test_port(0, 0), 4, 0x03);
    unit.write(test_port(0, 4), 4, 0x11);
    unit.write(test_port(1, 0), 4, 0x05);
    unit.write(test_port(2, 0), 4, 0x06);
    try std.testing.expectEqual(@as(u32, 0x03), unit.read(test_port(0, 0), 4));
    try std.testing.expectEqual(@as(u32, 0x11), unit.read(test_port(0, 4), 4));
    try std.testing.expectEqual(@as(u32, 0x05), unit.read(test_port(1, 0), 4));
    try std.testing.expectEqual(@as(u32, 0x06), unit.read(test_port(2, 0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_port(1, 4), 4));
}

test "the driver's read-modify-write keeps the bits above PBDV" {
    var unit: forward.Forward = .{};
    unit.write(test_port(1, 0), 4, 0x0001_0000);
    const cur = unit.read(test_port(1, 0), 4) & ~@as(u32, 0x7F);
    unit.write(test_port(1, 0), 4, cur | 0x02);
    try std.testing.expectEqual(@as(u32, 0x0001_0002), unit.read(test_port(1, 0), 4));
}

test "the blocks put every slot on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: forward.Forward = .{};
    for (unit.blocks()) |block| {
        try bus.add(block);
    }
    bus.write(reg(forward.off.ctrl), 4, 0x1);
    bus.write(test_port(2, 4), 4, 0x1F);
    try std.testing.expectEqual(@as(u32, 0x1), unit.ctrl);
    try std.testing.expectEqual(@as(u32, 0x1F), unit.ports[2][1]);
}

test "writes to unmapped MFWD offsets leave the unit quiet" {
    var unit = forward.Forward{};
    unit.write(reg(0x0040), 4, 0x1234_5678);
    unit.write(forward.base - 4, 4, 0x1234_5678);
    try std.testing.expect(unit.quiet());
}
