//! Endpoint 0 over usbip (RA8EMU-75): a control URB walks the DCP the way
//! the scripted host does, one stage per `advance`. The SETUP goes out on
//! its own boundary; a read takes IN packets until the length is in or a
//! short packet ends it, and a write hands OUT packets over once the driver
//! has read the last one. The status-stage token follows a data stage, then
//! the URB completes on the driver's CCPL or fails on its STALL.
//! SET_ADDRESS is answered here and never reaches the device: the scripted
//! host already addressed it, the way usbip's own stub keeps the address.
//! The bridge offers the device only once the scripted host is done, so the
//! two never share endpoint 0.
const std = @import("std");

const regs = @import("ra8_chip").periph.usbhs.regs;
const urb = @import("urb.zig");
const usbfs = @import("ra8_chip").periph.usbfs;

pub const Stage = enum { setup, data, status, finish };

const max_packet = 64;

pub fn advance(transfer: *urb.Transfer, device: *usbfs.Device, out_data: []const u8, in_buf: []u8) ?urb.Reply {
    const packet = transfer.submit.setup;
    if (packet[0] == 0x00 and packet[1] == 5) return .{ .status = 0, .actual = 0 };
    switch (transfer.stage) {
        .setup => {
            device.setup(packet);
            transfer.stage = if (wanted(transfer, out_data, in_buf) == 0) .finish else .data;
            return null;
        },
        .data => {
            if (stalled(device)) return .{ .status = urb.epipe, .actual = 0 };
            if (packet[0] & 0x80 != 0) read(transfer, device, in_buf) else write(transfer, device, out_data);
            return null;
        },
        .status => {
            device.statusStage();
            transfer.stage = .finish;
            return null;
        },
        .finish => {
            if (stalled(device)) return .{ .status = urb.epipe, .actual = 0 };
            if (idle(device)) return .{ .status = 0, .actual = transfer.moved };
            return null;
        },
    }
}

/// wLength, cut to what the URB can carry in its direction.
fn wanted(transfer: *const urb.Transfer, out_data: []const u8, in_buf: []const u8) u32 {
    const packet = transfer.submit.setup;
    const length: u32 = @as(u32, packet[6]) | (@as(u32, packet[7]) << 8);
    const room = if (packet[0] & 0x80 != 0) @min(in_buf.len, transfer.submit.length) else out_data.len;
    return @intCast(@min(length, room));
}

fn read(transfer: *urb.Transfer, device: *usbfs.Device, in_buf: []u8) void {
    const want = wanted(transfer, &.{}, in_buf);
    if (transfer.moved >= want) {
        transfer.stage = .status;
        return;
    }
    var chunk: [max_packet]u8 = undefined;
    const len = device.control.hostTake(&chunk) orelse return;
    const n = @min(len, want - transfer.moved);
    @memcpy(in_buf[transfer.moved..][0..n], chunk[0..n]);
    transfer.moved += n;
    if (len < max_packet or transfer.moved >= want) transfer.stage = .status;
}

fn write(transfer: *urb.Transfer, device: *usbfs.Device, out_data: []const u8) void {
    if (device.control.out.ready) return;
    const want = wanted(transfer, out_data, &.{});
    if (transfer.moved >= want) {
        transfer.stage = .status;
        return;
    }
    const end = @min(want, transfer.moved +| max_packet);
    device.control.hostOut(out_data[transfer.moved..end]);
    transfer.moved = end;
}

fn stalled(device: *usbfs.Device) bool {
    return device.read(usbfs.window.base + regs.reg.dcpctr, 2) & regs.dcpctr.pid_stall != 0;
}

fn idle(device: *const usbfs.Device) bool {
    return device.interruptStatus() & usbfs.intsts0.ctsq_mask == usbfs.intsts0.ctsq_idle;
}

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn attached() usbfs.Device {
    var device = usbfs.Device{};
    device.connectVbus();
    device.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.dprpu);
    return device;
}

fn makeTransfer(setup: [8]u8, in: bool, length: u32) urb.Transfer {
    return .{
        .submit = .{
            .seqnum = 1,
            .devid = 0x10002,
            .direction = if (in) .in else .out,
            .ep = 0,
            .transfer_flags = 0,
            .length = length,
            .start_frame = 0,
            .packets = 0,
            .interval = 0,
            .setup = setup,
        },
    };
}

/// The driver's side: stage `bytes` on the DCP and commit them.
fn send(device: *usbfs.Device, bytes: []const u8) void {
    device.write(at(regs.reg.cfifosel), 2, regs.fifo.isel);
    for (bytes) |byte| {
        device.write(at(regs.reg.cfifo), 1, byte);
    }
    device.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
}

fn ccpl(device: *usbfs.Device) void {
    device.write(at(regs.reg.dcpctr), 2, regs.dcpctr.ccpl | regs.dcpctr.pid_buf);
}

const get_device = [8]u8{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 };
const descriptor = [18]u8{ 18, 1, 0, 2, 2, 0, 0, 64, 0x5B, 0x04, 0x10, 0x53, 0, 1, 1, 2, 3, 1 };

test "a GET_DESCRIPTOR read comes back with the driver's bytes" {
    var device = attached();
    var urb_in = makeTransfer(get_device, true, 18);
    var buf: [18]u8 = undefined;
    try std.testing.expect(urb_in.advance(&device, &.{}, &buf) == null);
    try std.testing.expectEqual(@as(u32, 0x0680), device.read(at(regs.reg.usbreq), 2));
    send(&device, &descriptor);
    try std.testing.expect(urb_in.advance(&device, &.{}, &buf) == null);
    try std.testing.expect(urb_in.advance(&device, &.{}, &buf) == null);
    try std.testing.expect(urb_in.advance(&device, &.{}, &buf) == null);
    ccpl(&device);
    try std.testing.expectEqual(urb.Reply{ .status = 0, .actual = 18 }, urb_in.advance(&device, &.{}, &buf).?);
    try std.testing.expectEqualSlices(u8, &descriptor, &buf);
}

test "a request the driver stalls fails as EPIPE" {
    var device = attached();
    var urb_in = makeTransfer(.{ 0x80, 0x06, 0x00, 0x0F, 0x00, 0x00, 0x05, 0x00 }, true, 5);
    var buf: [5]u8 = undefined;
    try std.testing.expect(urb_in.advance(&device, &.{}, &buf) == null);
    device.write(at(regs.reg.dcpctr), 2, regs.dcpctr.pid_stall);
    try std.testing.expectEqual(urb.Reply{ .status = urb.epipe, .actual = 0 }, urb_in.advance(&device, &.{}, &buf).?);
}

test "a no-data request completes on CCPL" {
    var device = attached();
    var urb_out = makeTransfer(.{ 0x01, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, false, 0);
    try std.testing.expect(urb_out.advance(&device, &.{}, &.{}) == null);
    try std.testing.expect(urb_out.advance(&device, &.{}, &.{}) == null);
    ccpl(&device);
    try std.testing.expectEqual(urb.Reply{ .status = 0, .actual = 0 }, urb_out.advance(&device, &.{}, &.{}).?);
}

test "a control write hands its data to the driver before the status stage" {
    var device = attached();
    var urb_out = makeTransfer(.{ 0x21, 0x20, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00 }, false, 3);
    try std.testing.expect(urb_out.advance(&device, "abc", &.{}) == null);
    try std.testing.expect(urb_out.advance(&device, "abc", &.{}) == null);
    try std.testing.expect(device.control.out.ready);
    device.control.out.clear();
    try std.testing.expect(urb_out.advance(&device, "abc", &.{}) == null);
    try std.testing.expect(urb_out.advance(&device, "abc", &.{}) == null);
    try std.testing.expectEqual(usbfs.intsts0.ctsq_write_status, device.interruptStatus() & usbfs.intsts0.ctsq_mask);
    ccpl(&device);
    try std.testing.expectEqual(urb.Reply{ .status = 0, .actual = 3 }, urb_out.advance(&device, "abc", &.{}).?);
}

test "SET_ADDRESS is answered without touching the device" {
    var device = attached();
    var urb_out = makeTransfer(.{ 0x00, 0x05, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00 }, false, 0);
    try std.testing.expectEqual(urb.Reply{ .status = 0, .actual = 0 }, urb_out.advance(&device, &.{}, &.{}).?);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(regs.reg.usbaddr), 2));
}

test "control read completes status stage without underflow when moved exceeds want" {
    var device = attached();
    var urb_in = makeTransfer(get_device, true, 18);
    urb_in.stage = .data;
    urb_in.moved = 20;
    var buf: [18]u8 = undefined;
    try std.testing.expect(urb_in.advance(&device, &.{}, &buf) == null);
    try std.testing.expectEqual(Stage.status, urb_in.stage);
}
