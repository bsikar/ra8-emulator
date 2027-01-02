//! USBHS host control-transfer engine (SETUP, CFIFO data, status stages).
//!
//! Asserting SUREQ latches one outcome: SIGN if no device answers (3x failure),
//! or SACK when the token reaches an attached device. Refused requests park
//! DCP at PID=STALL (0x0002) until firmware writes a new PID into DCPCTR.
//! INTSTS0.BRDY/BEMP mirror per-pipe flags (`int.zig`). Bulk-pipe STALL is not
//! modelled.
const std = @import("std");

pub const loop = @import("loop.zig");
const regs = @import("../regs.zig");
const usbhs_dfifo = @import("../dfifo.zig");
const usbhs_far = @import("../far.zig");
const usbhs_fifo = @import("../fifo.zig");
const usbhs_int = @import("../int.zig");
const usbhs_pipe = @import("../pipe.zig");
const usbhs_setup = @import("../setup.zig");

pub const Transfer = struct {
    port: usbhs_fifo.Port = .{},
    data: usbhs_dfifo.Ports = .{},
    /// The part on the far end, which the board plugs in: the echo device,
    /// or the self-loop cable. With none, nothing answers a token.
    far: ?usbhs_far.Far = null,

    /// The SETUP staging registers, as the host wrote them.
    usbreq: u16 = 0,
    usbval: u16 = 0,
    usbindx: u16 = 0,
    usbleng: u16 = 0,

    /// The request in flight, and which way its data stage runs.
    packet: usbhs_setup.Packet = .{},
    control_read: bool = false,
    in_flight: bool = false,

    brdy: u16 = 0,
    bemp: u16 = 0,
    intsts0: usbhs_int.Summary = .{},
    intsts1: u16 = 0,
    dcpctr: u16 = 0,

    setups: u32 = 0,
    stalls: u32 = 0,
    /// Steps refused, each for its own reason.
    no_device: u32 = 0,
    stray_ccpl: u32 = 0,
    /// OUT packets the device would not take, and the bytes still staged
    /// behind them. They are not gone: the host can send them again.
    refused_out: u32 = 0,
    refused_bytes: u32 = 0,
    /// Pipes whose BVAL landed while PID was still NAK. The buffer is valid
    /// and waits for the host to arm the pipe; it is not a refusal.
    held: u16 = 0,
    /// Pipes with a NAKed Zero-Length Packet awaiting retry on BEMPSTS poll.
    zlp_pending: u16 = 0,

    /// DCPCTR.SUREQ: send the staged SETUP. A token needs something on the
    /// bus that has been through a reset; dev delivered it whatever the port
    /// said, so an image that never reset the port enumerated in the
    /// emulator and found nothing on a bench.
    pub fn launch(self: *Transfer, live: bool) void {
        const far = self.far orelse return self.unanswered();
        if (!live) return self.unanswered();
        self.packet = usbhs_setup.Packet.fromRegisters(
            self.usbreq,
            self.usbval,
            self.usbindx,
            self.usbleng,
        );
        self.control_read = self.packet.controlRead();
        self.in_flight = true;
        self.setups += 1;
        self.port.in[0].clear();
        // The SIE latches SACK when the token is ACKed, which anything on
        // the bus does at the token level. Whether the request itself can be
        // honoured is a later question and a later stage.
        self.intsts1 |= regs.int1.sack;
        far.setup(loop.bytes(self.packet));
        // A far end that refuses at once is seen at once. The cable answers
        // only once its driver has run, so it is pending here and BRDYSTS
        // picks the answer up.
        if (far.answer() == .stall) self.stall();
    }

    /// Nothing on the bus handshook the token.
    fn unanswered(self: *Transfer) void {
        self.no_device += 1;
        self.intsts1 |= regs.int1.sign;
    }

    /// The far end refused the request: park the DCP at PID=STALL. The
    /// refusal has to be readable, or the driver's data-stage wait has
    /// nothing to break out on but the clock.
    pub fn stall(self: *Transfer) void {
        self.stalls += 1;
        self.in_flight = false;
        self.dcpctr = (self.dcpctr & ~regs.dcpctr.pid_mask) | regs.dcpctr.pid_stall;
    }

    /// A pipe has an answer standing: raise its BRDYSTS bit and the INTSTS0
    /// summary above it together, so a dispatcher and a poller see the same
    /// packet.
    pub fn raiseReady(self: *Transfer, bits: u16) void {
        self.brdy |= bits;
        self.intsts0.ready();
    }

    /// The mirror on the empty side: a staged buffer has gone out.
    pub fn raiseEmpty(self: *Transfer, bits: u16) void {
        self.bemp |= bits;
        self.intsts0.empty();
    }

    /// INTSTS0. The reply materialises on a read of the summary exactly as it
    /// does on a read of BRDYSTS, so a driver that only ever reads the mask
    /// still sees the packet arrive.
    pub fn interruptStatus(self: *Transfer, pipes: *usbhs_pipe.Table) u16 {
        _ = self.readyStatus(pipes);
        _ = self.emptyStatus(pipes);
        return self.intsts0.value();
    }

    /// W0C, the same shape as INTSTS1.
    pub fn clearInterrupt(self: *Transfer, value: u16) void {
        self.intsts0.ack(value);
    }

    /// DCPCTR.CCPL: the host closes the transfer. dev ran this on any write
    /// with the bit set, so a driver that left CCPL standing completed the
    /// same transfer on every store.
    pub fn complete(self: *Transfer) void {
        if (!self.in_flight) {
            self.stray_ccpl += 1;
            return;
        }
        self.in_flight = false;
        if (self.far) |far| far.statusStage();
        if (self.control_read) {
            self.raiseEmpty(regs.status.dcp);
            return;
        }
        self.port.in[0].clear();
        self.port.in[0].ready = true;
        self.raiseReady(regs.status.dcp);
    }

    /// BEMPSTS is where the polled host waits for its OUT packet to go. On
    /// the cable a packet the device NAKed is sent again here, as the SIE
    /// retries the token until the device takes it.
    pub fn emptyStatus(self: *Transfer, pipes: *usbhs_pipe.Table) u16 {
        if (self.far) |far| loop.empty(self, far, pipes);
        return self.bemp;
    }

    /// BRDYSTS is the register the polled host spins on, so it is where the
    /// device's answers become visible: a control-read reply, and a bulk-IN
    /// packet on any pipe the host has armed.
    pub fn readyStatus(self: *Transfer, pipes: *usbhs_pipe.Table) u16 {
        const far = self.far orelse return self.brdy;
        return loop.ready(self, far, pipes);
    }

    /// W0C, and a cleared bit re-arms that pipe for the next packet.
    pub fn clearReady(self: *Transfer, value: u16) void {
        self.brdy &= value;
    }

    /// CFIFOCTR.BVAL: hand the staged OUT bytes to the device. A pipe the
    /// host has not armed moves nothing: dev committed whatever PIPECTR
    /// said, so a packet went out on a pipe the driver had left NAKing.
    pub fn commit(self: *Transfer, pipes: *usbhs_pipe.Table) void {
        const index = self.port.pipe() orelse {
            self.port.bad_pipe += 1;
            return;
        };
        self.commitPipe(index, pipes);
    }

    /// Hand one pipe's staged OUT bytes to the device, whichever port staged
    /// them. A pipe the host has not armed moves nothing: dev committed
    /// whatever PIPECTR said, so a packet went out on a pipe the driver had
    /// left NAKing.
    ///
    /// The buffer is emptied by the device taking it, never before. A device
    /// that refuses the packet, because it is not configured and has no bulk
    /// endpoint yet, leaves the bytes where the host put them: BEMP stays
    /// down, and the same BVAL after enumeration sends the same packet. The
    /// buffer was drained ahead of the answer before, so a refused packet was
    /// gone from both ends at once and the retry sent nothing.
    fn commitPipe(self: *Transfer, index: u32, pipes: *usbhs_pipe.Table) void {
        const bit = @as(u16, 1) << @intCast(index);
        if (index != 0 and !pipes.pipes[index].armed()) {
            self.held |= bit;
            return;
        }
        const staging = &self.port.out[index];
        const payload = staging.staged();
        const sent = if (index == 0)
            (if (self.far) |far| far.controlOut(payload) else true)
        else
            (if (self.far) |far| far.bulkOut(@truncate(pipes.pipes[index].endpoint), payload) else false);
        if (!sent) {
            self.refused_out += 1;
            self.refused_bytes +%= staging.len;
            if (payload.len == 0) self.zlp_pending |= bit;
            return;
        }
        self.zlp_pending &= ~bit;
        staging.clear();
        self.raiseEmpty(bit);
    }

    /// PIPEnCTR was written. The HAL marks a packet valid with BVAL and only
    /// then turns PID to BUF, so a held packet goes out the moment its pipe
    /// is armed, the way the SIE sends a valid buffer on the next token.
    pub fn pipeArmed(self: *Transfer, index: u32, pipes: *usbhs_pipe.Table) void {
        if (index == 0 or index >= regs.pipe.count) return;
        const bit = @as(u16, 1) << @intCast(index);
        if (self.held & bit == 0 or !pipes.pipes[index].armed()) return;
        self.held &= ~bit;
        self.commitPipe(index, pipes);
    }

    pub fn clearEmpty(self: *Transfer, value: u16) void {
        self.bemp &= value;
    }

    /// DnFIFOSEL. The CFIFO's own aim is passed in so the pair can refuse a
    /// data port aimed at the pipe the control port already holds.
    pub fn selectData(self: *Transfer, which: u32, value: u16) void {
        self.data.select(which, value, self.port.pipe());
    }

    /// DnFIFOCTR. A port aimed at nothing is never ready, and the length it
    /// reports is what its pipe's staging actually holds.
    pub fn dataStatus(self: *Transfer, which: u32, pipes: *usbhs_pipe.Table) u16 {
        const index = self.data.ports[which].pipe() orelse return 0;
        if (!pipes.pipes[index].in) return regs.fifo.frdy;
        const staging = &self.port.in[index];
        if (!staging.ready) return 0;
        return regs.fifo.frdy | (staging.remaining() & regs.fifo.dtln_mask);
    }

    /// A host load from a data port. Three gates the control port does not
    /// have: the access width MBW asked for, the direction the pipe was
    /// configured for, and DCLRM taking the buffer away once it runs dry.
    pub fn readData(self: *Transfer, which: u32, access: u3, pipes: *usbhs_pipe.Table) u32 {
        const index = self.data.ports[which].pipe() orelse {
            self.data.ports[which].bad_pipe += 1;
            return 0;
        };
        if (!self.data.accepts(which, access)) return 0;
        if (!self.data.runs(which, pipes.pipes[index].in, true)) return 0;
        const staging = &self.port.in[index];
        if (!staging.ready) {
            self.port.not_ready += 1;
            return 0;
        }
        const value = usbhs_fifo.drainWord(staging, access, &self.port.overdrain);
        if (!staging.ready and self.data.ports[which].autoClears()) staging.clear();
        return value;
    }

    /// A host store into a data port, staged against the pipe's own maximum
    /// packet size rather than the control pipe's reply cap.
    pub fn writeData(self: *Transfer, which: u32, access: u3, value: u32, pipes: *usbhs_pipe.Table) void {
        const index = self.data.ports[which].pipe() orelse {
            self.data.ports[which].bad_pipe += 1;
            return;
        };
        if (!self.data.accepts(which, access)) return;
        if (!self.data.runs(which, pipes.pipes[index].in, false)) return;
        const maxp = pipes.pipes[index].maxp;
        usbhs_fifo.fillWord(
            &self.port.out[index],
            value,
            access,
            maxp,
            &self.port.oversize,
        );
        // When DREQE is enabled, filling the FIFO to PIPEMAXP auto-validates the
        // packet so DMAC/DTC transfers can stream without per-packet CPU BVAL.
        if (self.data.ports[which].dmaEnabled() and maxp > 0 and self.port.out[index].len >= maxp) {
            self.commitPipe(index, pipes);
        }
    }

    /// True when data port `which` has DREQE set and its aimed pipe has a ready
    /// FIFO buffer waiting for a DMA/DTC transfer.
    pub fn dmaRequestActive(self: *const Transfer, which: u32, pipes: *const usbhs_pipe.Table) bool {
        if (!self.data.dmaEnabled(which)) return false;
        const index = self.data.ports[which].pipe() orelse return false;
        if (index == 0 or index >= regs.pipe.count) return false;
        const p = pipes.pipes[index];
        if (p.in) return self.port.in[index].ready;
        if (p.maxp == 0 or !p.armed()) return false;
        return self.port.out[index].len < p.maxp;
    }

    /// DnFIFOCTR: BCLR throws the aimed-at side away, BVAL hands a staged
    /// OUT packet to the device, the same two edges CFIFOCTR carries.
    pub fn dataControl(self: *Transfer, which: u32, value: u16, pipes: *usbhs_pipe.Table) void {
        const index = self.data.ports[which].pipe() orelse {
            self.data.ports[which].bad_pipe += 1;
            return;
        };
        if (value & regs.fifo.bclr != 0) {
            if (pipes.pipes[index].in) {
                self.port.in[index].clear();
            } else {
                self.port.out[index].clear();
                self.zlp_pending &= ~(@as(u16, 1) << @intCast(index));
            }
        }
        if (value & regs.fifo.bval != 0) self.commitPipe(index, pipes);
    }

    /// USBRST released: the device drops back to Default and every staged
    /// packet on the bus goes with it.
    pub fn busReset(self: *Transfer) void {
        if (self.far) |far| far.busReset();
        self.in_flight = false;
        self.brdy = 0;
        self.bemp = 0;
        self.intsts0.busReset();
        for (&self.port.in) |*staging| {
            staging.clear();
        }
        for (&self.port.out) |*staging| {
            staging.clear();
        }
        self.held = 0;
        self.zlp_pending = 0;
        self.data.release();
    }

    pub fn refusals(self: *const Transfer) u32 {
        return self.no_device + self.stray_ccpl + self.stalls +
            self.refused_out + self.port.refusals() + self.data.refusals();
    }

    pub fn quiet(self: *const Transfer) bool {
        return self.setups == 0 and self.refusals() == 0 and self.port.quiet() and
            self.data.quiet();
    }
};

test "INTSTS0 read retries NAKed bulk-OUT pipe and raises BEMP" {
    const NakOnce = struct {
        accept: bool = false,
        fn setup(_: *anyopaque, _: [8]u8) void {}
        fn statusStage(_: *anyopaque) void {}
        fn answer(_: *anyopaque) usbhs_far.Answer {
            return .ack;
        }
        fn takeIn(_: *anyopaque, _: []u8) ?u16 {
            return null;
        }
        fn bulkIn(_: *anyopaque, _: u4, _: []u8) ?u16 {
            return null;
        }
        fn bulkOut(ctx: *anyopaque, _: u4, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.accept;
        }
        fn busReset(_: *anyopaque) void {}
        const vtable: usbhs_far.Far.VTable = .{
            .setupFn = setup,
            .statusStageFn = statusStage,
            .answerFn = answer,
            .takeInFn = takeIn,
            .bulkInFn = bulkIn,
            .bulkOutFn = bulkOut,
            .busResetFn = busReset,
        };
    };
    var peer = NakOnce{};
    var pipes = usbhs_pipe.Table{};
    pipes.select(1);
    try std.testing.expect(pipes.configure(regs.pipe.dir_transmit | 1));
    try std.testing.expect(pipes.setMaxPacket(64));
    try std.testing.expect(pipes.setControl(1, regs.pipe.pid_buf));

    var xfer = Transfer{ .far = .{ .context = &peer, .vtable = &NakOnce.vtable } };
    xfer.selectData(0, (regs.dfifo.mbw_8 << regs.dfifo.mbw_shift) | 1);
    xfer.writeData(0, 1, 0xAA, &pipes);
    xfer.dataControl(0, regs.fifo.bval, &pipes);
    try std.testing.expectEqual(@as(u16, 0), xfer.interruptStatus(&pipes) & regs.int0.bemp);

    peer.accept = true;
    try std.testing.expect(xfer.interruptStatus(&pipes) & regs.int0.bemp != 0);
}

test {
    _ = loop;
}

test "BVAL transmits Zero-Length Packets and delivers DCP Control-OUT payloads to far" {
    const SpyFar = struct {
        ctrl_out_calls: u32 = 0,
        ctrl_out_len: usize = 0,
        ctrl_out_first: u8 = 0,
        bulk_out_calls: u32 = 0,
        bulk_out_last_len: usize = 99,
        fn setup(_: *anyopaque, _: [8]u8) void {}
        fn statusStage(_: *anyopaque) void {}
        fn answer(_: *anyopaque) usbhs_far.Answer {
            return .ack;
        }
        fn takeIn(_: *anyopaque, _: []u8) ?u16 {
            return null;
        }
        fn bulkIn(_: *anyopaque, _: u4, _: []u8) ?u16 {
            return null;
        }
        fn bulkOut(ctx: *anyopaque, _: u4, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.bulk_out_calls += 1;
            self.bulk_out_last_len = bytes.len;
            return true;
        }
        fn controlOut(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.ctrl_out_calls += 1;
            self.ctrl_out_len = bytes.len;
            if (bytes.len > 0) self.ctrl_out_first = bytes[0];
            return true;
        }
        fn busReset(_: *anyopaque) void {}
        const vtable: usbhs_far.Far.VTable = .{
            .setupFn = setup,
            .statusStageFn = statusStage,
            .answerFn = answer,
            .takeInFn = takeIn,
            .bulkInFn = bulkIn,
            .bulkOutFn = bulkOut,
            .busResetFn = busReset,
            .controlOutFn = controlOut,
        };
    };

    var spy = SpyFar{};
    var pipes = usbhs_pipe.Table{};
    pipes.select(1);
    _ = pipes.configure(regs.pipe.dir_transmit | 1);
    _ = pipes.setMaxPacket(64);
    try std.testing.expect(pipes.setControl(1, regs.pipe.pid_buf));

    var xfer = Transfer{ .far = .{ .context = &spy, .vtable = &SpyFar.vtable } };
    // Bulk OUT ZLP via BVAL on empty staging
    xfer.selectData(0, (regs.dfifo.mbw_8 << regs.dfifo.mbw_shift) | 1);
    xfer.dataControl(0, regs.fifo.bval, &pipes);
    try std.testing.expectEqual(@as(u32, 1), spy.bulk_out_calls);
    try std.testing.expectEqual(@as(usize, 0), spy.bulk_out_last_len);
    try std.testing.expect(xfer.bemp & (@as(u16, 1) << 1) != 0);

    // DCP Control-OUT payload delivery via CFIFO BVAL
    xfer.port.select(0);
    xfer.port.writeData(0x42, 1, 64);
    xfer.commit(&pipes);
    try std.testing.expectEqual(@as(u32, 1), spy.ctrl_out_calls);
    try std.testing.expectEqual(@as(usize, 1), spy.ctrl_out_len);
    try std.testing.expectEqual(@as(u8, 0x42), spy.ctrl_out_first);
    try std.testing.expect(xfer.bemp & regs.status.dcp != 0);
}
