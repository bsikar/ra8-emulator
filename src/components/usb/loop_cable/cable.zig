//! The cable between the two jacks on a self-loop board: what the USBHS host
//! sends reaches the USBFS device model, and what the USBFS driver commits
//! comes back to the host.
//!
//! usb_selftest_cdc runs a device stack on USBFS and a host stack on USBHS,
//! cabled together. This is the far end the USBHS host sees in that case, in
//! place of the echo device in src/components/usb/echo, through the chip's
//! far-end contract (usbhs/far.zig). It answers nothing on
//! its own: every reply is a packet the firmware's own USBFS driver wrote.
//! A control transfer is asynchronous here, because the device side answers
//! only when its driver runs, so the host side polls `answer`.
const std = @import("std");

const regs = @import("ra8_chip").periph.usbhs.regs;
const usbfs = @import("ra8_chip").periph.usbfs;
const usbhs_far = @import("ra8_chip").periph.usbhs.far;

/// How the device side has ended the control transfer so far.
pub const Answer = usbhs_far.Answer;

pub const Loop = struct {
    device: *usbfs.Device,
    setups: u32 = 0,
    ins: u32 = 0,
    outs: u32 = 0,
    bulk_ins: u32 = 0,
    bulk_outs: u32 = 0,
    /// Bulk tokens for an endpoint the device driver opened no pipe for.
    unopened: u32 = 0,
    resets: u32 = 0,

    /// A SETUP from the host lands on the device's DCP.
    pub fn setup(self: *Loop, packet: [8]u8) void {
        self.device.setup(packet);
        self.setups += 1;
    }

    /// An IN token on the control pipe: the packet the device driver last
    /// committed with BVAL, or null while it has committed none.
    pub fn takeIn(self: *Loop, into: []u8) ?u16 {
        const len = self.device.control.hostTake(into) orelse return null;
        self.ins += 1;
        return len;
    }

    /// An OUT data packet on the control pipe, for the device driver to read.
    pub fn out(self: *Loop, bytes: []const u8) void {
        self.device.control.hostOut(bytes);
        self.outs += 1;
    }

    /// The status-stage token after a data stage.
    pub fn statusStage(self: *Loop) void {
        self.device.statusStage();
    }

    /// Ack once the driver has set CCPL and CTSQ is back at idle, stall when
    /// it set the DCP PID to STALL, pending while it has done neither.
    pub fn answer(self: *Loop) Answer {
        const pid = self.device.read(self.device.base + regs.reg.dcpctr, 2);
        if (pid & regs.dcpctr.pid_stall != 0) return .stall;
        const stage = self.device.interruptStatus() & usbfs.intsts0.ctsq_mask;
        if (stage == usbfs.intsts0.ctsq_idle) return .ack;
        return .pending;
    }

    /// A bulk or interrupt OUT packet for an endpoint. True once it sits in
    /// the device pipe's buffer; false is a NAK: no pipe opened for the
    /// endpoint, or the driver has not drained the last packet yet.
    pub fn bulkOut(self: *Loop, endpoint: u4, bytes: []const u8) bool {
        const device = self.device;
        const n = device.pipes.find(endpoint, false) orelse {
            self.unopened += 1;
            return false;
        };
        if (!device.endpoints.hostOut(&device.pipes, n, bytes)) return false;
        self.bulk_outs += 1;
        return true;
    }

    /// A bulk or interrupt IN token for an endpoint: the packet the device
    /// driver committed on that endpoint's pipe, or null (a NAK) while it
    /// has committed none.
    pub fn bulkIn(self: *Loop, endpoint: u4, into: []u8) ?u16 {
        const n = self.device.pipes.find(endpoint, true) orelse {
            self.unopened += 1;
            return null;
        };
        const len = self.device.endpoints.hostTake(n, into) orelse return null;
        self.bulk_ins += 1;
        return len;
    }

    /// The device's state as the host would learn it: Default, Address or
    /// Configured, from DVSQ.
    pub fn deviceState(self: *const Loop) u16 {
        return self.device.interruptStatus() & usbfs.intsts0.dvsq_mask;
    }

    /// Deliver a USB bus reset across the cable to the USBFS device:
    /// drops to Default state, clears USBADDR and DCP/endpoint buffers, and
    /// latches DVST so the device driver sees the reset transition.
    pub fn busReset(self: *Loop) void {
        self.device.shadow[regs.reg.usbaddr / usbfs.window.word] = 0;
        self.device.shadow[regs.reg.dcpctr / usbfs.window.word] &= ~regs.dcpctr.pid_mask;
        const clear_mask = usbfs.intsts0.dvsq_mask | usbfs.intsts0.ctsq_mask | usbfs.intsts0.valid;
        self.device.status = (self.device.status & ~clear_mask) | usbfs.intsts0.dvsq_default | usbfs.intsts0.dvst;
        self.device.control = .{};
        self.device.endpoints = .{};
        self.resets +|= 1;
    }

    /// The cable as the HS host's far end.
    pub fn far(self: *Loop) usbhs_far.Far {
        return .{ .context = self, .vtable = &vtable };
    }
};

const vtable: usbhs_far.Far.VTable = .{
    .setupFn = setupOf,
    .statusStageFn = statusStageOf,
    .answerFn = answerOf,
    .takeInFn = takeInOf,
    .bulkInFn = bulkInOf,
    .bulkOutFn = bulkOutOf,
    .busResetFn = busResetOf,
};

fn cast(context: *anyopaque) *Loop {
    return @ptrCast(@alignCast(context));
}

fn setupOf(context: *anyopaque, packet: [8]u8) void {
    cast(context).setup(packet);
}

fn statusStageOf(context: *anyopaque) void {
    cast(context).statusStage();
}

fn answerOf(context: *anyopaque) Answer {
    return cast(context).answer();
}

fn takeInOf(context: *anyopaque, into: []u8) ?u16 {
    return cast(context).takeIn(into);
}

fn bulkInOf(context: *anyopaque, endpoint: u4, into: []u8) ?u16 {
    return cast(context).bulkIn(endpoint, into);
}

fn bulkOutOf(context: *anyopaque, endpoint: u4, bytes: []const u8) bool {
    return cast(context).bulkOut(endpoint, bytes);
}

fn busResetOf(context: *anyopaque) void {
    cast(context).busReset();
}

const get_device = [8]u8{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 };
const set_config = [8]u8{ 0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 };
const set_line_coding = [8]u8{ 0x21, 0x20, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00 };

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn attached() usbfs.Device {
    var device = usbfs.Device{};
    device.connectVbus();
    device.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.dprpu);
    return device;
}

/// The device driver commits one IN packet on the DCP.
fn commit(device: *usbfs.Device, bytes: []const u8) void {
    device.write(at(regs.reg.cfifosel), 2, regs.fifo.isel);
    for (bytes) |byte| {
        device.write(at(regs.reg.cfifo), 1, byte);
    }
    device.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
}

fn complete(device: *usbfs.Device) void {
    device.write(at(regs.reg.dcpctr), 2, regs.dcpctr.ccpl);
}

test "a SETUP from the host reaches the device driver's registers" {
    var device = attached();
    var loop = Loop{ .device = &device };
    loop.setup(get_device);
    try std.testing.expectEqual(@as(u32, 0x0680), device.read(at(regs.reg.usbreq), 2));
    try std.testing.expectEqual(@as(u32, 0x0100), device.read(at(regs.reg.usbval), 2));
    try std.testing.expectEqual(@as(u32, 18), device.read(at(regs.reg.usbleng), 2));
    try std.testing.expectEqual(usbfs.intsts0.ctsq_read_data, device.interruptStatus() & usbfs.intsts0.ctsq_mask);
    try std.testing.expectEqual(@as(u32, 1), loop.setups);
}

test "the host's IN token takes only what the driver committed" {
    var device = attached();
    var loop = Loop{ .device = &device };
    loop.setup(get_device);
    var into: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?u16, null), loop.takeIn(&into));
    const descriptor = [_]u8{ 18, 1, 0x00, 0x02, 2, 0, 0, 64 };
    commit(&device, &descriptor);
    const len = loop.takeIn(&into) orelse return error.NoPacket;
    try std.testing.expectEqualSlices(u8, &descriptor, into[0..len]);
    try std.testing.expectEqual(@as(?u16, null), loop.takeIn(&into));
    try std.testing.expectEqual(@as(u32, 1), loop.ins);
}

test "a control read is pending until the driver sets CCPL" {
    var device = attached();
    var loop = Loop{ .device = &device };
    loop.setup(get_device);
    try std.testing.expectEqual(.pending, loop.answer());
    loop.statusStage();
    try std.testing.expectEqual(.pending, loop.answer());
    complete(&device);
    try std.testing.expectEqual(.ack, loop.answer());
}

test "an OUT data stage lands in the DCP buffer for the driver" {
    var device = attached();
    var loop = Loop{ .device = &device };
    loop.setup(set_line_coding);
    const coding = [_]u8{ 0x00, 0xC2, 0x01, 0x00, 0x00, 0x00, 0x08 };
    loop.out(&coding);
    try std.testing.expect(device.control.brdy);
    device.write(at(regs.reg.cfifosel), 2, 0);
    var got: [coding.len]u8 = undefined;
    for (&got) |*byte| {
        byte.* = @truncate(device.read(at(regs.reg.cfifo), 1));
    }
    try std.testing.expectEqualSlices(u8, &coding, &got);
}

test "a STALL on the device's DCP is the host's failed transfer" {
    var device = attached();
    var loop = Loop{ .device = &device };
    loop.setup(set_line_coding);
    device.write(at(regs.reg.dcpctr), 2, regs.dcpctr.pid_stall);
    try std.testing.expectEqual(.stall, loop.answer());
}

test "SET_ADDRESS and SET_CONFIGURATION move the device the host enumerates" {
    var device = attached();
    var loop = Loop{ .device = &device };
    try std.testing.expectEqual(usbfs.intsts0.dvsq_default, loop.deviceState());
    loop.setup(.{ 0x00, 0x05, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 });
    try std.testing.expectEqual(usbfs.intsts0.dvsq_address, loop.deviceState());
    loop.setup(set_config);
    complete(&device);
    try std.testing.expectEqual(usbfs.intsts0.dvsq_configured, loop.deviceState());
    try std.testing.expectEqual(.ack, loop.answer());
}

/// The driver opens a bulk pipe the way ra8_usb_core does.
fn open(device: *usbfs.Device, n: u16, endpoint: u16, in: bool) void {
    const dir: u16 = if (in) usbfs.pipe.cfg.dir_in else 0;
    device.write(at(regs.reg.pipesel), 2, n);
    device.write(at(regs.reg.pipecfg), 2, (1 << usbfs.pipe.cfg.kind_shift) | dir | endpoint);
    device.write(at(regs.reg.pipemaxp), 2, 64);
    device.write(at(regs.reg.pipesel), 2, 0);
}

/// The CDC echo the selftest runs: bulk OUT on EP2, bulk IN on EP1.
fn echoDevice() usbfs.Device {
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    open(&device, 2, 1, true);
    return device;
}

test "a bulk OUT packet reaches the driver through its pipe" {
    var device = echoDevice();
    var loop = Loop{ .device = &device };
    try std.testing.expect(loop.bulkOut(2, "ping"));
    try std.testing.expectEqual(@as(u32, 1 << 1), device.read(at(regs.reg.brdysts), 2));
    device.write(at(regs.reg.cfifosel), 2, 1);
    try std.testing.expectEqual(@as(u32, 0x676E6970), device.read(at(regs.reg.cfifo), 4));
    try std.testing.expectEqual(@as(u32, 1), loop.bulk_outs);
}

test "the driver's echo comes back on the IN endpoint" {
    var device = echoDevice();
    var loop = Loop{ .device = &device };
    var into: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?u16, null), loop.bulkIn(1, &into));
    device.write(at(regs.reg.cfifosel), 2, 2);
    device.write(at(regs.reg.cfifo), 4, 0x676E6F70);
    device.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
    const len = loop.bulkIn(1, &into).?;
    try std.testing.expectEqualSlices(u8, "pong", into[0..len]);
    try std.testing.expectEqual(@as(u32, 1), loop.bulk_ins);
}

test "a full OUT pipe NAKs the next packet until the driver drains it" {
    var device = echoDevice();
    var loop = Loop{ .device = &device };
    try std.testing.expect(loop.bulkOut(2, "a"));
    try std.testing.expect(!loop.bulkOut(2, "b"));
    device.write(at(regs.reg.cfifosel), 2, 1);
    _ = device.read(at(regs.reg.cfifo), 1);
    try std.testing.expect(loop.bulkOut(2, "b"));
}

test "an endpoint with no opened pipe is NAKed and counted" {
    var device = usbfs.Device{};
    var loop = Loop{ .device = &device };
    var into: [8]u8 = undefined;
    try std.testing.expect(!loop.bulkOut(2, "x"));
    try std.testing.expectEqual(@as(?u16, null), loop.bulkIn(1, &into));
    try std.testing.expectEqual(@as(u32, 2), loop.unopened);
}

test "busReset across the loop cable returns an enumerated USBFS device to Default" {
    var device = attached();
    var loop = Loop{ .device = &device };
    loop.setup(.{ 0x00, 0x05, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00 });
    loop.setup(set_config);
    complete(&device);
    try std.testing.expectEqual(usbfs.intsts0.dvsq_configured, loop.deviceState());
    try std.testing.expectEqual(@as(u32, 5), device.read(at(regs.reg.usbaddr), 2));

    loop.far().busReset();
    try std.testing.expectEqual(@as(u32, 1), loop.resets);
    try std.testing.expectEqual(usbfs.intsts0.dvsq_default, loop.deviceState());
    try std.testing.expectEqual(@as(u32, 0), device.read(at(regs.reg.usbaddr), 2));
    try std.testing.expect((device.interruptStatus() & usbfs.intsts0.dvst) != 0);
}
