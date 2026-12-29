//! USB/IP URBs on the board's FS device (RA8EMU-75 slice 4a), with no
//! socket in sight. A bulk URB moves through the pipe the firmware opened
//! for its endpoint, one packet per `advance`: an OUT URB hands each
//! max-packet chunk to the pipe once the driver has emptied it, and an IN
//! URB takes each packet the driver commits, ending on a short packet or
//! the URB's length. `null` means the pipe is not ready yet: run the
//! firmware and advance again. Endpoint 0 goes through control.zig;
//! endpoints the firmware never opened stall, as the kernel's -EPIPE.
const std = @import("std");

const pipe = @import("ra8_chip").periph.usbfs.pipe;
const regs = @import("ra8_chip").periph.usbhs.regs;

const control = @import("control.zig");
const usbfs = @import("ra8_chip").periph.usbfs;
const wire = @import("wire.zig");

pub const epipe: i32 = -32;
pub const enosys: i32 = -38;
pub const econnreset: i32 = -104;
/// Linux `URB_ZERO_PACKET`: terminate an exact max-packet-multiple OUT URB with a ZLP.
pub const urb_zero_packet: u32 = 0x0040;

/// What goes back in USBIP_RET_SUBMIT.
pub const Reply = struct { status: i32, actual: u32 };

pub const Transfer = struct {
    submit: wire.Submit,
    moved: u32 = 0,
    /// Where an endpoint 0 URB is in its control transfer.
    stage: control.Stage = .setup,

    /// Move at most one packet. `out_data` is the URB's OUT payload and
    /// `in_buf` where IN data lands; the other one is ignored.
    pub fn advance(self: *Transfer, device: *usbfs.Device, out_data: []const u8, in_buf: []u8) ?Reply {
        if (self.submit.isIso()) return .{ .status = enosys, .actual = 0 };
        if (self.submit.ep == 0) return control.advance(self, device, out_data, in_buf);
        if (self.submit.ep > 15) return stalled();
        const in = self.submit.direction == .in;
        const n = device.pipes.find(@intCast(self.submit.ep), in) orelse return stalled();
        if (device.pipes.get(n).?.kind() == .isochronous) return .{ .status = enosys, .actual = 0 };
        const size = packetSize(device, n);
        return if (in) self.take(device, n, size, in_buf) else self.give(device, n, size, out_data);
    }

    fn needsTrailingZlp(self: Transfer, size: u32, total: usize) bool {
        if (self.submit.transfer_flags & urb_zero_packet == 0) return false;
        return total > 0 and size > 0 and (total % size) == 0;
    }

    fn give(self: *Transfer, device: *usbfs.Device, n: u4, size: u32, data: []const u8) ?Reply {
        if (device.endpoints.out[n - 1].ready) return null;
        if (data.len == 0) {
            if (!device.endpoints.hostOut(&device.pipes, n, &.{})) return null;
            return .{ .status = 0, .actual = 0 };
        }
        if (self.moved >= data.len) {
            if (!self.needsTrailingZlp(size, data.len)) return .{ .status = 0, .actual = self.moved };
            if (!device.endpoints.hostOut(&device.pipes, n, &.{})) return null;
            return .{ .status = 0, .actual = self.moved };
        }
        const end = @min(data.len, self.moved +| size);
        if (!device.endpoints.hostOut(&device.pipes, n, data[self.moved..end])) return null;
        self.moved = @intCast(end);
        if (self.moved == data.len and !self.needsTrailingZlp(size, data.len)) {
            return .{ .status = 0, .actual = self.moved };
        }
        return null;
    }

    fn take(self: *Transfer, device: *usbfs.Device, n: u4, size: u32, buf: []u8) ?Reply {
        const want: u32 = @intCast(@min(buf.len, self.submit.length));
        if (want == 0 or self.moved >= want) return .{ .status = 0, .actual = self.moved };
        const end = @min(want, self.moved +| size);
        const got = device.endpoints.hostTake(n, buf[self.moved..end]) orelse return null;
        self.moved +|= got;
        if (got < size or self.moved >= want) return .{ .status = 0, .actual = self.moved };
        return null;
    }
};

/// USBIP_CMD_UNLINK against the one URB in flight: -ECONNRESET when it
/// caught it (and it is dropped), 0 when that URB had already completed.
pub fn unlink(pending: *?Transfer, victim: u32) i32 {
    const transfer = pending.* orelse return 0;
    if (transfer.submit.seqnum != victim) return 0;
    pending.* = null;
    return econnreset;
}

fn stalled() Reply {
    return .{ .status = epipe, .actual = 0 };
}

fn packetSize(device: *usbfs.Device, n: u4) u32 {
    const size = device.pipes.get(n).?.max_packet;
    return if (size == 0) 64 else size;
}

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn open(device: *usbfs.Device, n: u16, endpoint: u16, in: bool) void {
    const dir: u16 = if (in) pipe.cfg.dir_in else 0;
    device.write(at(regs.reg.pipesel), 2, n);
    device.write(at(regs.reg.pipecfg), 2, (1 << pipe.cfg.kind_shift) | dir | endpoint);
    device.write(at(regs.reg.pipemaxp), 2, 64);
    device.write(at(regs.reg.pipesel), 2, 0);
}

fn submit(direction: wire.Direction, ep: u32, length: u32) Transfer {
    return .{
        .submit = .{
            .seqnum = 7,
            .devid = 0x10002,
            .direction = direction,
            .ep = ep,
            .transfer_flags = 0,
            .length = length,
            .start_frame = 0,
            .packets = 0,
            .interval = 0,
            .setup = @as([8]u8, @splat(0)),
        },
    };
}

test "a short bulk OUT URB lands in the driver's pipe in one packet" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var transfer = submit(.out, 2, 3);
    const reply = transfer.advance(&device, "abc", &.{}).?;
    try std.testing.expectEqual(Reply{ .status = 0, .actual = 3 }, reply);
    try std.testing.expectEqual(@as(u32, 1 << 1), device.read(at(regs.reg.brdysts), 2));
}

test "a long OUT URB waits while the pipe still holds its first packet" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var transfer = submit(.out, 2, 100);
    const data = @as([100]u8, @splat(0x5A));
    try std.testing.expectEqual(@as(?Reply, null), transfer.advance(&device, &data, &.{}));
    try std.testing.expectEqual(@as(u32, 64), transfer.moved);
    try std.testing.expectEqual(@as(?Reply, null), transfer.advance(&device, &data, &.{}));
    try std.testing.expectEqual(@as(u32, 64), transfer.moved);
    try std.testing.expectEqual(@as(u32, 0), device.refusals());
}

test "a bulk IN URB waits for the driver, then ends on its short packet" {
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    var transfer = submit(.in, 1, 64);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?Reply, null), transfer.advance(&device, &.{}, &buf));
    device.write(at(regs.reg.cfifosel), 2, 2);
    device.write(at(regs.reg.cfifo), 2, 0x6968);
    device.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
    const reply = transfer.advance(&device, &.{}, &buf).?;
    try std.testing.expectEqual(Reply{ .status = 0, .actual = 2 }, reply);
    try std.testing.expectEqualSlices(u8, "hi", buf[0..2]);
}

test "an endpoint nobody opened stalls" {
    var device = usbfs.Device{};
    var stray = submit(.out, 3, 1);
    try std.testing.expectEqual(Reply{ .status = epipe, .actual = 0 }, stray.advance(&device, "x", &.{}).?);
}

test "unlink catches the URB in flight and leaves a finished one alone" {
    var pending: ?Transfer = submit(.in, 1, 64);
    try std.testing.expectEqual(@as(i32, 0), unlink(&pending, 8));
    try std.testing.expect(pending != null);
    try std.testing.expectEqual(econnreset, unlink(&pending, 7));
    try std.testing.expectEqual(@as(?Transfer, null), pending);
    try std.testing.expectEqual(@as(i32, 0), unlink(&pending, 7));
}

test "a 0-byte bulk OUT URB explicitly delivers a ZLP to firmware" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var transfer = submit(.out, 2, 0);
    const reply = transfer.advance(&device, &.{}, &.{}).?;
    try std.testing.expectEqual(Reply{ .status = 0, .actual = 0 }, reply);
    try std.testing.expect(device.endpoints.out[0].ready);
    try std.testing.expectEqual(@as(u16, 0), device.endpoints.out[0].len);
    try std.testing.expectEqual(@as(u32, 1 << 1), device.read(at(regs.reg.brdysts), 2));
}

test "URB_ZERO_PACKET sends a trailing ZLP after an exact max-packet OUT transfer" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var transfer = submit(.out, 2, 64);
    transfer.submit.transfer_flags = urb_zero_packet;
    const data: [64]u8 = @splat(0x42);
    try std.testing.expectEqual(@as(?Reply, null), transfer.advance(&device, &data, &.{}));
    try std.testing.expectEqual(@as(u32, 64), transfer.moved);
    try std.testing.expectEqual(@as(u16, 64), device.endpoints.out[0].len);
    // Firmware drains the 64-byte packet; next advance delivers the trailing ZLP.
    device.endpoints.out[0].clear();
    const reply = transfer.advance(&device, &data, &.{}).?;
    try std.testing.expectEqual(Reply{ .status = 0, .actual = 64 }, reply);
    try std.testing.expect(device.endpoints.out[0].ready);
    try std.testing.expectEqual(@as(u16, 0), device.endpoints.out[0].len);
}

test "isochronous URBs and isochronous pipes are explicitly rejected with ENOSYS" {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var iso = submit(.out, 2, 16);
    iso.submit.packets = 2;
    try std.testing.expectEqual(Reply{ .status = enosys, .actual = 0 }, iso.advance(&device, &.{}, &.{}).?);

    // Open pipe 3 as isochronous (kind = 3).
    device.write(at(regs.reg.pipesel), 2, 3);
    device.write(at(regs.reg.pipecfg), 2, (3 << pipe.cfg.kind_shift) | 4);
    device.write(at(regs.reg.pipemaxp), 2, 64);
    device.write(at(regs.reg.pipesel), 2, 0);
    var on_iso = submit(.out, 4, 4);
    try std.testing.expectEqual(Reply{ .status = enosys, .actual = 0 }, on_iso.advance(&device, "abcd", &.{}).?);
}
