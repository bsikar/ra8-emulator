//! The USBFS CFIFO port aimed at a bulk or interrupt pipe: CFIFOSEL.CURPIPE
//! 1 through 9, the way the USBX device driver moves endpoint data
//! (port/usbx ux_dcd_ra8_usb_xfer.c).
//!
//! For these pipes ISEL does not pick the side; the pipe's PIPECFG.DIR does.
//! An IN pipe is the one the driver writes: it stages a packet and commits
//! it with BVAL, and the host on the other jack takes it, which sets the
//! pipe's BEMPSTS bit. An OUT pipe is the one the driver reads: a packet
//! from the host lands there and sets the pipe's BRDYSTS bit. Each pipe has
//! one buffer, so an IN pipe is not ready while a committed packet waits,
//! and a host packet for an OUT pipe still holding one is refused.
//! The byte handling is the USBHS port's, as on the DCP.
const std = @import("std");

const fifo = @import("../usbhs/fifo.zig");
const pipe = @import("pipe.zig");
const regs = @import("../usbhs/regs.zig");

const chip_root = @import("../../root.zig");

const count = pipe.count;

pub const Bulk = struct {
    /// What the driver is staging on each IN pipe.
    in: [count]fifo.Staging = @splat(.{}),
    /// The packet committed with BVAL on each IN pipe, until the host takes it.
    sent: [count]fifo.Staging = @splat(.{}),
    /// What the host sent on each OUT pipe, waiting for the driver.
    out: [count]fifo.Staging = @splat(.{}),
    /// BRDYSTS and BEMPSTS, one bit per pipe with bit n for PIPEn.
    brdy: u16 = 0,
    bemp: u16 = 0,
    packets_sent: u32 = 0,

    /// Accesses refused, each for its own reason.
    bad_pipe: u32 = 0,
    not_ready: u32 = 0,
    overdrain: u32 = 0,
    oversize: u32 = 0,
    overrun: u32 = 0,

    /// CFIFOCTR for pipe n: FRDY and DTLN for the pipe's own side.
    pub fn status(self: *const Bulk, pipes: *const pipe.Pipes, n: u4) u16 {
        const p = opened(pipes, n) orelse return 0;
        const i = n - 1;
        if (p.in()) {
            const length = self.in[i].len & regs.fifo.dtln_mask;
            return if (self.sent[i].ready) length else regs.fifo.frdy | length;
        }
        return regs.fifo.frdy | (self.out[i].remaining() & regs.fifo.dtln_mask);
    }

    /// CFIFOCTR writes: BCLR empties the pipe's side, BVAL commits an IN packet.
    pub fn control(self: *Bulk, pipes: *const pipe.Pipes, n: u4, value: u16) void {
        const p = opened(pipes, n) orelse {
            self.bad_pipe += 1;
            return;
        };
        const i = n - 1;
        if (value & regs.fifo.bclr != 0) {
            if (p.in()) self.in[i].clear() else self.out[i].clear();
        }
        if (value & regs.fifo.bval != 0 and p.in()) {
            if (self.sent[i].ready) {
                self.overrun += 1;
                return;
            }
            self.sent[i].fill(self.in[i].staged());
            self.in[i].clear();
            self.packets_sent += 1;
        }
    }

    pub fn writeData(self: *Bulk, pipes: *const pipe.Pipes, n: u4, value: u32, width: u3) void {
        const p = opened(pipes, n) orelse {
            self.bad_pipe += 1;
            return;
        };
        if (!p.in()) {
            self.bad_pipe += 1;
            return;
        }
        fifo.fillWord(&self.in[n - 1], value, width, p.max_packet, &self.oversize);
    }

    pub fn readData(self: *Bulk, pipes: *const pipe.Pipes, n: u4, width: u3) u32 {
        const p = opened(pipes, n) orelse {
            self.bad_pipe += 1;
            return 0;
        };
        if (p.in()) {
            self.bad_pipe += 1;
            return 0;
        }
        const staging = &self.out[n - 1];
        if (!staging.ready) {
            self.not_ready += 1;
            return 0;
        }
        return fifo.drainWord(staging, width, &self.overdrain);
    }

    /// A packet from the host for pipe n. False when the pipe is not an
    /// opened OUT pipe or its buffer still holds the last packet.
    pub fn hostOut(self: *Bulk, pipes: *const pipe.Pipes, n: u4, bytes: []const u8) bool {
        const p = opened(pipes, n) orelse return false;
        if (p.in()) return false;
        if (self.out[n - 1].ready) {
            self.overrun += 1;
            return false;
        }
        if (bytes.len > self.out[n - 1].data.len or (p.max_packet > 0 and bytes.len > p.max_packet)) {
            self.oversize += 1;
            return false;
        }
        self.out[n - 1].fill(bytes);
        self.brdy |= bit(n);
        return true;
    }

    /// The host takes the packet committed on pipe n, if there is one.
    pub fn hostTake(self: *Bulk, n: u4, into: []u8) ?u16 {
        if (n == 0 or n > count) return null;
        if (!self.sent[n - 1].ready) return null;
        self.bemp |= bit(n);
        return self.sent[n - 1].drain(into);
    }

    /// INTSTS0.BRDY and BEMP while any pipe's bit stands.
    pub fn summary(self: *const Bulk) u16 {
        const ready: u16 = if (self.brdy != 0) regs.int0.brdy else 0;
        const empty: u16 = if (self.bemp != 0) regs.int0.bemp else 0;
        return ready | empty;
    }

    pub fn refusals(self: *const Bulk) u32 {
        return self.bad_pipe + self.not_ready + self.overdrain + self.oversize + self.overrun;
    }
};

/// The pipe bit in BRDYSTS and BEMPSTS.
pub fn bit(n: u4) u16 {
    return @as(u16, 1) << n;
}

/// Pipe n when it is in range and the driver opened it.
pub fn opened(pipes: *const pipe.Pipes, n: u4) ?pipe.Pipe {
    if (n == 0 or n > count) return null;
    const p = pipes.pipes[n - 1];
    if (p.kind() == .none) return null;
    return p;
}

const usbfs = chip_root.periph.usbfs;

const test_pipe = usbfs.pipe;

const test_regs = chip_root.periph.usbhs.regs;

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn open(device: *usbfs.Device, n: u16, endpoint: u16, in: bool) void {
    const dir: u16 = if (in) test_pipe.cfg.dir_in else 0;
    device.write(at(test_regs.reg.pipesel), 2, n);
    device.write(at(test_regs.reg.pipecfg), 2, (1 << test_pipe.cfg.kind_shift) | dir | endpoint);
    device.write(at(test_regs.reg.pipemaxp), 2, 64);
    device.write(at(test_regs.reg.pipesel), 2, 0);
}

test "an IN pipe stages, commits with BVAL and the host takes the packet" {
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    device.write(at(test_regs.reg.cfifosel), 2, 2);
    device.write(at(test_regs.reg.cfifo), 2, 0x6968);
    try std.testing.expectEqual(@as(u32, test_regs.fifo.frdy | 2), device.read(at(test_regs.reg.cfifoctr), 2));
    device.write(at(test_regs.reg.cfifoctr), 2, test_regs.fifo.bval);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.cfifoctr), 2));
    var into: [64]u8 = undefined;
    const len = device.endpoints.hostTake(2, &into).?;
    try std.testing.expectEqualSlices(u8, "hi", into[0..len]);
    try std.testing.expectEqual(@as(u32, 1 << 2), device.read(at(test_regs.reg.bempsts), 2));
    try std.testing.expect(device.read(at(test_regs.reg.intsts0), 2) & test_regs.int0.bemp != 0);
    try std.testing.expectEqual(@as(?u16, null), device.endpoints.hostTake(2, &into));
    try std.testing.expectEqual(@as(u32, 0), device.refusals());
}

test "an OUT pipe hands the host's packet to the driver and raises BRDY" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    try std.testing.expect(device.endpoints.hostOut(&device.pipes, 1, "abc"));
    try std.testing.expectEqual(@as(u32, 1 << 1), device.read(at(test_regs.reg.brdysts), 2));
    device.write(at(test_regs.reg.cfifosel), 2, 1);
    try std.testing.expectEqual(@as(u32, test_regs.fifo.frdy | 3), device.read(at(test_regs.reg.cfifoctr), 2));
    try std.testing.expectEqual(@as(u32, 0x6261), device.read(at(test_regs.reg.cfifo), 2));
    try std.testing.expectEqual(@as(u32, 0x63), device.read(at(test_regs.reg.cfifo), 1));
    device.write(at(test_regs.reg.brdysts), 2, ~@as(u16, 1 << 1));
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.brdysts), 2));
    try std.testing.expectEqual(@as(u32, 0), device.refusals());
}

test "a second host packet before the driver drained the first is refused" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    try std.testing.expect(device.endpoints.hostOut(&device.pipes, 1, "a"));
    try std.testing.expect(!device.endpoints.hostOut(&device.pipes, 1, "b"));
    try std.testing.expectEqual(@as(u32, 1), device.endpoints.overrun);
}

test "the wrong side of a pipe is refused" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    open(&device, 2, 1, true);
    device.write(at(test_regs.reg.cfifosel), 2, 1);
    device.write(at(test_regs.reg.cfifo), 2, 0x1234);
    device.write(at(test_regs.reg.cfifosel), 2, 2);
    _ = device.read(at(test_regs.reg.cfifo), 2);
    try std.testing.expectEqual(@as(u32, 2), device.endpoints.bad_pipe);
    try std.testing.expect(!device.endpoints.hostOut(&device.pipes, 2, "x"));
}

test "selecting an opened pipe leaves the DCP alone" {
    var device = usbfs.Device{};
    open(&device, 3, 1, true);
    device.write(at(test_regs.reg.cfifosel), 2, 3);
    try std.testing.expectEqual(@as(u32, 0), device.control.bad_pipe);
    device.write(at(test_regs.reg.cfifosel), 2, 0);
    try std.testing.expectEqual(
        @as(u32, test_regs.fifo.frdy),
        device.read(at(test_regs.reg.cfifoctr), 2) & test_regs.fifo.frdy,
    );
}

test "BCLR throws away a staged IN packet" {
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    device.write(at(test_regs.reg.cfifosel), 2, 2);
    device.write(at(test_regs.reg.cfifo), 2, 0xAAAA);
    device.write(at(test_regs.reg.cfifoctr), 2, test_regs.fifo.bclr);
    try std.testing.expectEqual(@as(u32, test_regs.fifo.frdy), device.read(at(test_regs.reg.cfifoctr), 2));
}

test "BVAL while prior IN packet is still pending counts overrun without overwriting" {
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    device.write(at(test_regs.reg.cfifosel), 2, 2);
    device.write(at(test_regs.reg.cfifo), 2, 0x3130);
    device.write(at(test_regs.reg.cfifoctr), 2, test_regs.fifo.bval);
    device.write(at(test_regs.reg.cfifo), 2, 0x3332);
    device.write(at(test_regs.reg.cfifoctr), 2, test_regs.fifo.bval);
    try std.testing.expectEqual(@as(u32, 1), device.endpoints.overrun);
    var into: [64]u8 = undefined;
    const len = device.endpoints.hostTake(2, &into).?;
    try std.testing.expectEqualSlices(u8, "01", into[0..len]);
}

test "hostOut rejects packets larger than PIPEMAXP" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    const too_big: [65]u8 = @splat(0xAB);
    try std.testing.expect(!device.endpoints.hostOut(&device.pipes, 1, &too_big));
    try std.testing.expectEqual(@as(u32, 1), device.endpoints.oversize);
}
