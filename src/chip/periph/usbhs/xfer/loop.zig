//! The USBHS transfer engine against whatever the board plugged into the far
//! end: the echo device, or the self-loop cable, where the answers the polled
//! host sees come from the USBFS driver on the other jack.
//!
//! A control transfer is asynchronous on the far. The SETUP goes across
//! at once, and every later answer appears only when the device driver has
//! run: a control-read packet once it commits one, a STALL once it sets
//! its DCP PID, a bulk-IN packet once it commits one on the endpoint's
//! pipe. BRDYSTS is the register the host spins on, so `ready` is called
//! from there and moves whatever the driver has committed since.
const regs = @import("../regs.zig");
const std = @import("std");
const usbhs_far = @import("../far.zig");
const usbhs_fifo = @import("../fifo.zig");
const usbhs_pipe = @import("../pipe.zig");
const usbhs_setup = @import("../setup.zig");
const usbhs_xfer = @import("xfer.zig");

/// The SETUP packet's eight wire bytes, little-endian fields.
pub fn bytes(packet: usbhs_setup.Packet) [8]u8 {
    return .{
        packet.request_type,      packet.code,
        @truncate(packet.value),  @truncate(packet.value >> 8),
        @truncate(packet.index),  @truncate(packet.index >> 8),
        @truncate(packet.length), @truncate(packet.length >> 8),
    };
}

/// BRDYSTS: the control reply, a device STALL, and a bulk-IN
/// packet on every armed IN pipe, each moved once the driver committed it.
pub fn ready(t: *usbhs_xfer.Transfer, far: usbhs_far.Far, pipes: *usbhs_pipe.Table) u16 {
    if (t.in_flight and far.answer() == .stall) t.stall();
    if (t.in_flight and t.control_read and fill(&t.port.in[0], far, null)) {
        t.raiseReady(regs.status.dcp);
    }
    var index: u32 = 1;
    while (index < regs.pipe.count) : (index += 1) {
        const pipe = pipes.pipes[index];
        if (!pipe.armed() or !pipe.in) continue;
        if (!fill(&t.port.in[index], far, @truncate(pipe.endpoint))) continue;
        t.raiseReady(@as(u16, 1) << @intCast(index));
    }
    return t.brdy;
}

/// Move one packet off the far end into an empty host buffer: the DCP's when
/// endpoint is null, otherwise that endpoint's pipe.
fn fill(staging: *usbhs_fifo.Staging, far: usbhs_far.Far, endpoint: ?u4) bool {
    if (staging.ready) return false;
    const len = if (endpoint) |ep|
        far.bulkIn(ep, &staging.data)
    else
        far.takeIn(&staging.data);
    staging.len = @min(len orelse return false, staging.data.len);
    staging.cursor = 0;
    staging.ready = true;
    return true;
}

/// BEMPSTS: every armed OUT pipe still holding a packet the
/// device NAKed tries it again. Taken, the buffer empties and BEMP rises;
/// NAKed again, the bytes stay where the host put them.
pub fn empty(t: *usbhs_xfer.Transfer, far: usbhs_far.Far, pipes: *usbhs_pipe.Table) void {
    const dcp_staging = &t.port.out[0];
    if (dcp_staging.len > 0 or (t.zlp_pending & regs.status.dcp) != 0) {
        if (far.controlOut(dcp_staging.staged())) {
            t.refused_bytes -|= dcp_staging.len;
            t.zlp_pending &= ~regs.status.dcp;
            dcp_staging.clear();
            t.raiseEmpty(regs.status.dcp);
        }
    }
    var index: u32 = 1;
    while (index < regs.pipe.count) : (index += 1) {
        const bit = @as(u16, 1) << @intCast(index);
        const pipe = pipes.pipes[index];
        const staging = &t.port.out[index];
        if (pipe.in or !pipe.armed()) continue;
        if (staging.len == 0 and (t.zlp_pending & bit) == 0) continue;
        if (!far.bulkOut(@truncate(pipe.endpoint), staging.staged())) continue;
        t.refused_bytes -|= staging.len;
        t.zlp_pending &= ~bit;
        staging.clear();
        t.raiseEmpty(bit);
    }
}

const FakeFar = struct {
    ans: usbhs_far.Answer = .pending,
    ctrl_in: ?[]const u8 = null,
    bulk_in_ep: u4 = 0,
    bulk_in_data: ?[]const u8 = null,
    accept_out: bool = false,
    out_received: usize = 0,

    fn far(self: *FakeFar) usbhs_far.Far {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: usbhs_far.Far.VTable = .{
        .setupFn = setupFn,
        .statusStageFn = noopFn,
        .answerFn = answerFn,
        .takeInFn = takeInFn,
        .bulkInFn = bulkInFn,
        .bulkOutFn = bulkOutFn,
        .busResetFn = noopFn,
    };

    fn setupFn(_: *anyopaque, _: [8]u8) void {}
    fn noopFn(_: *anyopaque) void {}
    fn answerFn(ctx: *anyopaque) usbhs_far.Answer {
        const self: *FakeFar = @ptrCast(@alignCast(ctx));
        return self.ans;
    }
    fn takeInFn(ctx: *anyopaque, into: []u8) ?u16 {
        const self: *FakeFar = @ptrCast(@alignCast(ctx));
        const src = self.ctrl_in orelse return null;
        const n = @min(src.len, into.len);
        @memcpy(into[0..n], src[0..n]);
        self.ctrl_in = null;
        return @intCast(n);
    }
    fn bulkInFn(ctx: *anyopaque, ep: u4, into: []u8) ?u16 {
        const self: *FakeFar = @ptrCast(@alignCast(ctx));
        if (ep != self.bulk_in_ep) return null;
        const src = self.bulk_in_data orelse return null;
        const n = @min(src.len, into.len);
        @memcpy(into[0..n], src[0..n]);
        self.bulk_in_data = null;
        return @intCast(n);
    }
    fn bulkOutFn(ctx: *anyopaque, _: u4, payload: []const u8) bool {
        const self: *FakeFar = @ptrCast(@alignCast(ctx));
        if (!self.accept_out) return false;
        self.out_received += payload.len;
        return true;
    }
};

test "usbhs xfer loop bytes encodes little-endian SETUP packet" {
    const wire = bytes(.{
        .request_type = 0x80,
        .code = 0x06,
        .value = 0x0100,
        .index = 0x0409,
        .length = 0x0012,
    });
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x06, 0x00, 0x01, 0x09, 0x04, 0x12, 0x00 }, &wire);
}

test "usbhs xfer loop ready and empty pump control, stall, bulk-IN, and retried bulk-OUT" {
    var peer = FakeFar{
        .ctrl_in = &.{ 0xDE, 0xAD },
        .bulk_in_ep = 2,
        .bulk_in_data = &.{ 0x11, 0x22, 0x33 },
    };
    var pipes = usbhs_pipe.Table{};
    // Pipe 1: IN ep 2 armed.
    pipes.select(1);
    try std.testing.expect(pipes.configure(2));
    try std.testing.expect(pipes.setMaxPacket(64));
    try std.testing.expect(pipes.setControl(1, regs.pipe.pid_buf));
    // Pipe 2: OUT ep 3 armed.
    pipes.select(2);
    try std.testing.expect(pipes.configure(regs.pipe.dir_transmit | 3));
    try std.testing.expect(pipes.setMaxPacket(64));
    try std.testing.expect(pipes.setControl(2, regs.pipe.pid_buf));

    var t = usbhs_xfer.Transfer{};
    t.in_flight = true;
    t.control_read = true;

    const brdy = ready(&t, peer.far(), &pipes);
    try std.testing.expect(brdy & regs.status.dcp != 0);
    try std.testing.expect(brdy & (@as(u16, 1) << 1) != 0);
    try std.testing.expectEqual(@as(usize, 2), t.port.in[0].len);
    try std.testing.expectEqual(@as(usize, 3), t.port.in[1].len);

    // STALL on far clears in_flight.
    peer.ans = .stall;
    _ = ready(&t, peer.far(), &pipes);
    try std.testing.expect(!t.in_flight);

    // Retry NAKed OUT staging on pipe 2.
    t.port.out[2].data[0] = 0x55;
    t.port.out[2].data[1] = 0x66;
    t.port.out[2].len = 2;
    t.refused_bytes = 2;
    empty(&t, peer.far(), &pipes);
    try std.testing.expectEqual(@as(usize, 2), t.port.out[2].len);
    try std.testing.expectEqual(@as(u32, 2), t.refused_bytes);

    peer.accept_out = true;
    empty(&t, peer.far(), &pipes);
    try std.testing.expectEqual(@as(usize, 0), t.port.out[2].len);
    try std.testing.expectEqual(@as(u32, 0), t.refused_bytes);
    try std.testing.expectEqual(@as(usize, 2), peer.out_received);
    try std.testing.expect(t.bemp & (@as(u16, 1) << 2) != 0);
}
