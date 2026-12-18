//! The USBFS pipe registers: PIPE1 through PIPE9, the pipes a device driver
//! opens for its bulk and interrupt endpoints once SET_CONFIGURATION lands.
//!
//! PIPESEL is a window: it picks one pipe, and PIPECFG, PIPEMAXP and
//! PIPEPERI then read and write that pipe's settings. PIPEnCTR sits outside
//! the window, one register per pipe. With no pipe selected the window reads
//! zero and drops writes, which is what the driver relies on when it
//! deselects after configuring (ra8_usb_device.c).
//!
//! find() is the routing side: the board loop asks which pipe carries an
//! endpoint before it moves a packet.
const std = @import("std");

const regs = @import("../usbhs/regs.zig");

const chip_root = @import("../../root.zig");

pub const count: u4 = regs.reg.pipectr_count;

/// PIPECFG fields.
pub const cfg = struct {
    pub const epnum: u16 = 0x000F;
    pub const dir_in: u16 = 1 << 4;
    pub const kind_shift: u4 = 14;
};

/// PIPEnCTR fields.
pub const ctr = struct {
    pub const pid: u16 = 0x0003;
    pub const sqmon: u16 = 1 << 6;
    pub const sqset: u16 = 1 << 7;
    pub const sqclr: u16 = 1 << 8;
    pub const aclrm: u16 = 1 << 9;
    /// The bits that read back as written.
    pub const kept: u16 = pid | aclrm;
};

/// PIPECFG.TYPE. Zero means the pipe is not in use.
pub const Kind = enum(u2) { none, bulk, interrupt, isochronous };

/// PID as the SIE reads it.
const Pid = enum(u2) { nak, buf, stall, stall_too };

pub const Pipe = struct {
    config: u16 = 0,
    max_packet: u16 = 0,
    period: u16 = 0,
    control: u16 = 0,

    pub fn endpoint(self: Pipe) u4 {
        return @truncate(self.config & cfg.epnum);
    }

    pub fn in(self: Pipe) bool {
        return self.config & cfg.dir_in != 0;
    }

    pub fn kind(self: Pipe) Kind {
        return @fromBackingInt(@intCast(@as(u2, @truncate(self.config >> cfg.kind_shift))));
    }

    pub fn pid(self: Pipe) Pid {
        return @fromBackingInt(@intCast(@as(u2, @truncate(self.control & ctr.pid))));
    }

    /// The data toggle the next packet carries.
    pub fn toggle(self: Pipe) bool {
        return self.control & ctr.sqmon != 0;
    }

    fn setControl(self: *Pipe, value: u16) void {
        self.control = (self.control & ~ctr.kept) | (value & ctr.kept);
        if (value & ctr.sqclr != 0) self.control &= ~ctr.sqmon;
        if (value & ctr.sqset != 0) self.control |= ctr.sqmon;
    }
};

pub const Pipes = struct {
    sel: u16 = 0,
    pipes: [count]Pipe = @splat(Pipe{}),
    /// Window writes that landed with no pipe selected.
    unselected: u32 = 0,

    /// Whether an offset is one of the pipe registers.
    pub fn owns(offset: u32) bool {
        return switch (offset) {
            regs.reg.pipesel, regs.reg.pipecfg, regs.reg.pipemaxp, regs.reg.pipeperi => true,
            else => controlIndex(offset) != null,
        };
    }

    /// Pipe n, for n in 1..9.
    pub fn get(self: *Pipes, n: u4) ?*Pipe {
        if (n == 0 or n > count) return null;
        return &self.pipes[n - 1];
    }

    pub fn read(self: *Pipes, offset: u32) u16 {
        if (offset == regs.reg.pipesel) return self.sel;
        if (controlIndex(offset)) |i| return self.pipes[i].control;
        const pipe = self.selected() orelse return 0;
        return switch (offset) {
            regs.reg.pipecfg => pipe.config,
            regs.reg.pipemaxp => pipe.max_packet,
            regs.reg.pipeperi => pipe.period,
            else => 0,
        };
    }

    pub fn write(self: *Pipes, offset: u32, value: u16) void {
        if (offset == regs.reg.pipesel) {
            self.sel = value & 0x000F;
            return;
        }
        if (controlIndex(offset)) |i| return self.pipes[i].setControl(value);
        const pipe = self.selected() orelse {
            self.unselected += 1;
            return;
        };
        switch (offset) {
            regs.reg.pipecfg => pipe.config = value,
            regs.reg.pipemaxp => pipe.max_packet = value,
            regs.reg.pipeperi => pipe.period = value,
            else => {},
        }
    }

    /// The pipe the driver opened for an endpoint and direction.
    pub fn find(self: *const Pipes, endpoint: u4, in: bool) ?u4 {
        for (self.pipes, 1..) |pipe, n| {
            if (pipe.kind() == .none) continue;
            if (pipe.endpoint() == endpoint and pipe.in() == in) return @intCast(n);
        }
        return null;
    }

    fn selected(self: *Pipes) ?*Pipe {
        return self.get(@truncate(self.sel));
    }
};

fn controlIndex(offset: u32) ?usize {
    const first = regs.reg.pipectr;
    if (offset < first or offset >= first + 2 * @as(u32, count)) return null;
    if (offset % 2 != 0) return null;
    return (offset - first) / 2;
}

const usbfs = chip_root.periph.usbfs;

const test_pipe = usbfs.pipe;

const test_regs = chip_root.periph.usbhs.regs;

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

/// PIPECFG for a bulk pipe on an endpoint, the way the driver composes it.
fn test_bulk(endpoint: u16, in: bool) u16 {
    const dir: u16 = if (in) test_pipe.cfg.dir_in else 0;
    return (1 << test_pipe.cfg.kind_shift) | dir | endpoint;
}

fn open(device: *usbfs.Device, n: u16, config: u16, max_packet: u16) void {
    device.write(at(test_regs.reg.pipesel), 2, n);
    device.write(at(test_regs.reg.pipecfg), 2, config);
    device.write(at(test_regs.reg.pipemaxp), 2, max_packet);
    device.write(at(test_regs.reg.pipesel), 2, 0);
}

test "the pipe registers are the pipe model's" {
    try std.testing.expect(test_pipe.Pipes.owns(test_regs.reg.pipesel));
    try std.testing.expect(test_pipe.Pipes.owns(test_regs.reg.pipecfg));
    try std.testing.expect(test_pipe.Pipes.owns(test_regs.reg.pipectr));
    try std.testing.expect(test_pipe.Pipes.owns(test_regs.reg.pipectr + 16));
    try std.testing.expect(!test_pipe.Pipes.owns(test_regs.reg.pipectr + 18));
    try std.testing.expect(!test_pipe.Pipes.owns(test_regs.reg.dcpctr));
}

test "PIPECFG and PIPEMAXP follow the selected pipe" {
    var device = usbfs.Device{};
    open(&device, 1, test_bulk(2, false), 64);
    open(&device, 2, test_bulk(1, true), 32);
    device.write(at(test_regs.reg.pipesel), 2, 1);
    try std.testing.expectEqual(@as(u32, test_bulk(2, false)), device.read(at(test_regs.reg.pipecfg), 2));
    try std.testing.expectEqual(@as(u32, 64), device.read(at(test_regs.reg.pipemaxp), 2));
    device.write(at(test_regs.reg.pipesel), 2, 2);
    try std.testing.expectEqual(@as(u32, test_bulk(1, true)), device.read(at(test_regs.reg.pipecfg), 2));
    try std.testing.expectEqual(@as(u32, 32), device.read(at(test_regs.reg.pipemaxp), 2));
    try std.testing.expectEqual(@as(u32, 2), device.read(at(test_regs.reg.pipesel), 2));
}

test "with no pipe selected the window reads zero and drops writes" {
    var device = usbfs.Device{};
    open(&device, 3, test_bulk(1, true), 64);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.pipecfg), 2));
    const before = device.refusals();
    device.write(at(test_regs.reg.pipecfg), 2, 0xFFFF);
    try std.testing.expectEqual(before + 1, device.refusals());
    try std.testing.expectEqual(test_bulk(1, true), device.pipes.get(3).?.config);
}

test "PIPEnCTR keeps PID and ACLRM per pipe" {
    var device = usbfs.Device{};
    const ctr4 = test_regs.reg.pipectr + 2 * 3;
    device.write(at(ctr4), 2, @backingInt(test_pipe.Pid.buf) | test_pipe.ctr.aclrm);
    try std.testing.expectEqual(test_pipe.Pid.buf, device.pipes.get(4).?.pid());
    try std.testing.expectEqual(@as(u32, 1 | test_pipe.ctr.aclrm), device.read(at(ctr4), 2));
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.pipectr), 2));
}

test "SQSET and SQCLR move the toggle and do not read back" {
    var device = usbfs.Device{};
    const ctr1 = test_regs.reg.pipectr;
    device.write(at(ctr1), 2, test_pipe.ctr.sqset);
    try std.testing.expect(device.pipes.get(1).?.toggle());
    try std.testing.expectEqual(@as(u32, test_pipe.ctr.sqmon), device.read(at(ctr1), 2));
    device.write(at(ctr1), 2, test_pipe.ctr.sqclr);
    try std.testing.expect(!device.pipes.get(1).?.toggle());
}

test "find routes an endpoint and direction to the pipe the driver opened" {
    var device = usbfs.Device{};
    open(&device, 1, test_bulk(2, false), 64);
    open(&device, 2, test_bulk(1, true), 64);
    open(&device, 3, (2 << test_pipe.cfg.kind_shift) | test_pipe.cfg.dir_in | 3, 8);
    try std.testing.expectEqual(@as(?u4, 1), device.pipes.find(2, false));
    try std.testing.expectEqual(@as(?u4, 2), device.pipes.find(1, true));
    try std.testing.expectEqual(@as(?u4, 3), device.pipes.find(3, true));
    try std.testing.expectEqual(test_pipe.Kind.interrupt, device.pipes.get(3).?.kind());
    try std.testing.expectEqual(@as(?u4, null), device.pipes.find(2, true));
}
