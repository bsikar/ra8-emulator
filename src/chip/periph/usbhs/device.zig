//! USBHS peripheral (device) role engine (`SYSCFG.DCFM = 0`, HUM Ch 37).
//!
//! Handles VBUS detection (`VBSTS`/`VBINT`), High-Speed chirp negotiation
//! (`SYSCFG.HSE` -> `DVSTCTR0.RHST = HS`, otherwise `FS`), Default Control Pipe
//! (DCP) SETUP/IN/OUT/STATUS/CCPL/STALL sequencing, Bulk/Interrupt/Isochronous
//! pipes 1..9 over both `CFIFO` and `D0FIFO`/`D1FIFO` (including `MBW`,
//! `DCLRM`, and `DREQE` DMA handshake), and `INTSTS0`/`BRDY`/`BEMP`/`NRDY`.
const std = @import("std");

const dfifo = @import("dfifo.zig");
const fifo = @import("fifo.zig");
const phy = @import("phy.zig");
const regs = @import("regs.zig");

pub const pipe_count: u4 = regs.reg.pipectr_count;

/// PIPECFG.TYPE encoding (HUM Ch 37.2.26).
pub const PipeKind = enum(u2) { none, bulk, interrupt, isochronous };

/// Standard requests the SIE acts on directly.
const request = struct {
    const set_address: u8 = 0x05;
    const set_configuration: u8 = 0x09;
    const address_mask: u8 = 0x7F;

    fn standardOut(packet: [8]u8, code: u8) bool {
        return packet[0] == 0x00 and packet[1] == code;
    }
};

/// One device-mode pipe (PIPE1..PIPE9).
pub const DevicePipe = struct {
    config: u16 = 0,
    buf: u16 = 0,
    max_packet: u16 = 0,
    period: u16 = 0,
    control: u16 = 0,

    pub fn endpoint(self: DevicePipe) u4 {
        return @truncate(self.config & regs.pipe.epnum_mask);
    }

    /// PIPECFG.DIR: 1 = transmit (IN in device role), 0 = receive (OUT in device role).
    pub fn in(self: DevicePipe) bool {
        return self.config & regs.pipe.dir_transmit != 0;
    }

    pub fn kind(self: DevicePipe) PipeKind {
        return @fromBackingInt(@intCast(@as(u2, @truncate(self.config >> regs.pipe.type_shift))));
    }

    pub fn stalled(self: DevicePipe) bool {
        return self.control & regs.pipe.pid_stall != 0;
    }

    pub fn pid(self: DevicePipe) u16 {
        return self.control & regs.pipe.pid_mask;
    }

    pub fn toggle(self: DevicePipe) bool {
        return self.control & regs.pipe.sqmon != 0;
    }

    pub fn setControl(self: *DevicePipe, value: u16) void {
        const kept = regs.pipe.pid_mask | regs.pipe.aclrm;
        self.control = (self.control & ~kept) | (value & kept);
        if (value & regs.pipe.sqclr != 0) self.control &= ~regs.pipe.sqmon;
        if (value & regs.pipe.sqset != 0) self.control |= regs.pipe.sqmon;
    }

    pub fn readControl(self: DevicePipe, ready: bool) u16 {
        return if (ready) self.control | regs.pipe.bsts else self.control;
    }
};

/// Device-role state for USBHS when `SYSCFG.DCFM == 0`.
pub const Device = struct {
    vbus: bool = false,
    status: u16 = 0,
    speed: phy.Speed = .none,
    usbaddr: u16 = 0,

    usbreq: u16 = 0,
    usbval: u16 = 0,
    usbindx: u16 = 0,
    usbleng: u16 = 0,

    dcpcfg: u16 = 0,
    dcpmaxp: u16 = 64,
    dcpctr: u16 = 0,

    dcp_in: fifo.Staging = .{},
    dcp_out: fifo.Staging = .{},
    dcp_sent: fifo.Staging = .{},

    pipesel: u16 = 0,
    pipes: [pipe_count]DevicePipe = @splat(.{}),
    pipe_in: [pipe_count]fifo.Staging = @splat(.{}),
    pipe_sent: [pipe_count]fifo.Staging = @splat(.{}),
    pipe_out: [pipe_count]fifo.Staging = @splat(.{}),

    cfifosel: u16 = 0,
    dfifo: dfifo.Ports = .{},

    brdy: u16 = 0,
    bemp: u16 = 0,
    nrdy: u16 = 0,

    packets_sent: u32 = 0,
    resets: u32 = 0,

    /// Refusal counters.
    bad_pipe: u32 = 0,
    not_ready: u32 = 0,
    overdrain: u32 = 0,
    oversize: u32 = 0,
    overrun: u32 = 0,
    unselected: u32 = 0,

    pub fn connectVbus(self: *Device, syscfg: u16) void {
        if (!self.vbus) self.status |= regs.int0.vbint;
        self.vbus = true;
        self.settle(syscfg);
    }

    pub fn disconnectVbus(self: *Device, syscfg: u16) void {
        if (self.vbus) self.status |= regs.int0.vbint;
        self.vbus = false;
        self.settle(syscfg);
    }

    pub fn attached(self: *const Device, syscfg: u16) bool {
        const device_role = syscfg & regs.syscfg.dcfm == 0;
        const powered = syscfg & regs.syscfg.usbe != 0;
        const receiving = syscfg & regs.syscfg.cnen != 0;
        const pulled_up = syscfg & regs.syscfg.dprpu != 0;
        return self.vbus and device_role and powered and receiving and pulled_up;
    }

    pub fn lineState(self: *const Device, syscfg: u16) u16 {
        return if (self.attached(syscfg)) regs.port.lnst_j else 0;
    }

    pub fn portStatus(self: *const Device) u16 {
        return switch (self.speed) {
            .none => 0,
            .full => regs.port.rhst_full,
            .high => regs.port.rhst_high,
        };
    }

    /// Re-evaluate bus state after SYSCFG or VBUS changes.
    /// High-Speed chirp succeeds when SYSCFG.HSE is set; otherwise settles at FS.
    pub fn settle(self: *Device, syscfg: u16) void {
        if (!self.attached(syscfg)) {
            self.speed = .none;
            self.moveTo(regs.int0.dvsq_powered);
            return;
        }
        self.speed = if (syscfg & regs.syscfg.hse != 0) .high else .full;
        if (self.status & regs.int0.dvsq_mask == regs.int0.dvsq_powered) {
            self.moveTo(regs.int0.dvsq_default);
        }
    }

    /// Deliver a USB bus reset from the host: reset address, control stage,
    /// FIFOs, and re-negotiate HS/FS speed based on SYSCFG.HSE.
    pub fn busReset(self: *Device, syscfg: u16) void {
        self.usbaddr = 0;
        self.dcpctr &= ~regs.dcpctr.pid_mask;
        const clear_mask = regs.int0.dvsq_mask | regs.int0.ctsq_mask | regs.int0.valid;
        self.status = (self.status & ~clear_mask) | regs.int0.dvsq_default | regs.int0.dvst;
        self.speed = if (self.attached(syscfg))
            (if (syscfg & regs.syscfg.hse != 0) .high else .full)
        else
            .none;
        self.dcp_in.clear();
        self.dcp_out.clear();
        self.dcp_sent.clear();
        for (&self.pipe_in) |*s| {
            s.clear();
        }
        for (&self.pipe_sent) |*s| {
            s.clear();
        }
        for (&self.pipe_out) |*s| {
            s.clear();
        }
        self.dfifo.release();
        self.brdy = 0;
        self.bemp = 0;
        self.nrdy = 0;
        self.resets +|= 1;
    }

    fn moveTo(self: *Device, want: u16) void {
        if (self.status & regs.int0.dvsq_mask == want) return;
        self.status = (self.status & ~regs.int0.dvsq_mask) | want | regs.int0.dvst;
    }

    /// Host delivers an 8-byte SETUP packet to the DCP.
    pub fn setup(self: *Device, packet: [8]u8) void {
        self.dcpctr &= ~regs.dcpctr.pid_mask;
        if (request.standardOut(packet, request.set_address)) return self.addressed(packet[2]);
        if (request.standardOut(packet, request.set_configuration)) self.configured(packet[2]);
        self.usbreq = std.mem.readInt(u16, packet[0..2], .little);
        self.usbval = std.mem.readInt(u16, packet[2..4], .little);
        self.usbindx = std.mem.readInt(u16, packet[4..6], .little);
        self.usbleng = std.mem.readInt(u16, packet[6..8], .little);
        const stage = if (self.usbleng == 0)
            regs.int0.ctsq_no_data_status
        else if (packet[0] & regs.setup.dir_in != 0)
            regs.int0.ctsq_read_data
        else
            regs.int0.ctsq_write_data;
        self.status = (self.status & ~regs.int0.ctsq_mask) | stage | regs.int0.valid | regs.int0.ctrt;
    }

    /// Host ends the control data stage and begins the status stage.
    pub fn statusStage(self: *Device) void {
        const next = switch (self.status & regs.int0.ctsq_mask) {
            regs.int0.ctsq_read_data => regs.int0.ctsq_read_status,
            regs.int0.ctsq_write_data => regs.int0.ctsq_write_status,
            else => return,
        };
        self.status = (self.status & ~regs.int0.ctsq_mask) | next | regs.int0.ctrt;
    }

    fn addressed(self: *Device, value: u8) void {
        const addr = value & request.address_mask;
        self.usbaddr = addr;
        self.moveTo(if (addr != 0) regs.int0.dvsq_address else regs.int0.dvsq_default);
    }

    fn configured(self: *Device, value: u8) void {
        const state = self.status & regs.int0.dvsq_mask;
        if (state != regs.int0.dvsq_address and state != regs.int0.dvsq_configured) return;
        self.moveTo(if (value != 0) regs.int0.dvsq_configured else regs.int0.dvsq_address);
    }

    /// Firmware writes DCPCTR.
    pub fn writeDcpCtr(self: *Device, value: u16) void {
        const kept = regs.dcpctr.pid_mask | regs.pipe.sqmon;
        var next = (self.dcpctr & ~regs.dcpctr.pid_mask) | (value & regs.dcpctr.pid_mask);
        if (value & regs.pipe.sqclr != 0) next &= ~regs.pipe.sqmon;
        if (value & regs.pipe.sqset != 0) next |= regs.pipe.sqmon;
        self.dcpctr = next & kept;
        if (value & regs.dcpctr.ccpl == 0) return;
        if (self.status & regs.int0.ctsq_mask == regs.int0.ctsq_idle) return;
        self.status = (self.status & ~regs.int0.ctsq_mask) | regs.int0.ctsq_idle | regs.int0.ctrt;
    }

    pub fn readDcpCtr(self: *const Device) u16 {
        return self.dcpctr | regs.dcpctr.bsts;
    }

    pub fn dcpStalled(self: *const Device) bool {
        return self.dcpctr & regs.dcpctr.pid_stall != 0;
    }

    pub fn writeIntSts0(self: *Device, value: u16) void {
        self.status &= value | ~regs.int0.write_zero_clears;
    }

    pub fn interruptStatus(self: *const Device) u16 {
        const live_vbus: u16 = if (self.vbus) regs.int0.vbsts else 0;
        const brdy_bit: u16 = if (self.brdy != 0) regs.int0.brdy else 0;
        const bemp_bit: u16 = if (self.bemp != 0) regs.int0.bemp else 0;
        const nrdy_bit: u16 = if (self.nrdy != 0) regs.int0.nrdy else 0;
        return (self.status & ~regs.int0.vbsts) | live_vbus | brdy_bit | bemp_bit | nrdy_bit;
    }

    // --- Pipe configuration window (PIPESEL / PIPECFG / PIPEBUF / PIPEMAXP / PIPEPERI / PIPEnCTR) ---

    pub fn selectPipe(self: *Device, value: u16) void {
        self.pipesel = value & regs.fifo.curpipe_mask;
    }

    pub fn pipePtr(self: *Device, n: u4) ?*DevicePipe {
        if (n == 0 or n > pipe_count) return null;
        return &self.pipes[n - 1];
    }

    pub fn openedPipe(self: *const Device, n: u4) ?DevicePipe {
        if (n == 0 or n > pipe_count) return null;
        const p = self.pipes[n - 1];
        if (p.kind() == .none) return null;
        return p;
    }

    fn selectedPipe(self: *Device) ?*DevicePipe {
        return self.pipePtr(@truncate(self.pipesel));
    }

    pub fn readPipeCfg(self: *Device) u16 {
        const p = self.selectedPipe() orelse return 0;
        return p.config;
    }

    pub fn writePipeCfg(self: *Device, value: u16) void {
        const p = self.selectedPipe() orelse {
            self.unselected +|= 1;
            return;
        };
        p.config = value;
    }

    pub fn readPipeBuf(self: *Device) u16 {
        const p = self.selectedPipe() orelse return 0;
        return p.buf;
    }

    pub fn writePipeBuf(self: *Device, value: u16) void {
        const p = self.selectedPipe() orelse {
            self.unselected +|= 1;
            return;
        };
        p.buf = value;
    }

    pub fn readPipeMaxp(self: *Device) u16 {
        const p = self.selectedPipe() orelse return 0;
        return p.max_packet;
    }

    pub fn writePipeMaxp(self: *Device, value: u16) void {
        const p = self.selectedPipe() orelse {
            self.unselected +|= 1;
            return;
        };
        const size = value & regs.pipe.maxp_mask;
        const limit: u16 = if (p.kind() == .isochronous) regs.pipe.maxp_iso_limit else regs.pipe.maxp_limit;
        if (size > limit) {
            self.oversize +|= 1;
            return;
        }
        p.max_packet = value;
    }

    pub fn readPipePeri(self: *Device) u16 {
        const p = self.selectedPipe() orelse return 0;
        return p.period;
    }

    pub fn writePipePeri(self: *Device, value: u16) void {
        const p = self.selectedPipe() orelse {
            self.unselected +|= 1;
            return;
        };
        p.period = value;
    }

    pub fn readPipeCtr(self: *const Device, index: u32) u16 {
        if (index == 0 or index > pipe_count) return 0;
        const i = index - 1;
        const p = self.pipes[i];
        const ready = if (p.kind() == .none)
            false
        else if (p.in())
            !self.pipe_sent[i].ready
        else
            self.pipe_out[i].ready;
        return p.readControl(ready);
    }

    pub fn writePipeCtr(self: *Device, index: u32, value: u16) void {
        if (index == 0 or index > pipe_count) {
            self.bad_pipe +|= 1;
            return;
        }
        const i = index - 1;
        const prev_aclrm = self.pipes[i].control & regs.pipe.aclrm != 0;
        self.pipes[i].setControl(value);
        if (!prev_aclrm and value & regs.pipe.aclrm != 0) {
            self.pipe_in[i].clear();
            self.pipe_sent[i].clear();
            self.pipe_out[i].clear();
        }
    }

    pub fn findPipe(self: *const Device, endpoint: u4, in: bool) ?u4 {
        for (self.pipes, 1..) |p, n| {
            if (p.kind() == .none) continue;
            if (p.endpoint() == endpoint and p.in() == in) return @intCast(n);
        }
        return null;
    }

    // --- CFIFO port (DCP or opened PIPE1..PIPE9) ---

    fn cfifoPipe(self: *const Device) u4 {
        return @truncate(self.cfifosel & regs.fifo.curpipe_mask);
    }

    fn cfifoWritingDcp(self: *const Device) bool {
        return self.cfifosel & regs.fifo.isel != 0;
    }

    fn cfifoHeldPipe(self: *const Device) ?u32 {
        const n = self.cfifoPipe();
        if (n == 0) return null;
        if (self.openedPipe(n) == null) return null;
        return n;
    }

    pub fn selectCfifo(self: *Device, value: u16) void {
        const n: u4 = @truncate(value & regs.fifo.curpipe_mask);
        self.cfifosel = value;
        if (n != 0 and self.openedPipe(n) == null) self.bad_pipe +|= 1;
    }

    pub fn cfifoStatus(self: *const Device) u16 {
        const n = self.cfifoPipe();
        if (n == 0) {
            if (self.cfifoWritingDcp()) {
                const len = self.dcp_in.len & regs.fifo.dtln_mask;
                return if (self.dcp_sent.ready) len else regs.fifo.frdy | len;
            }
            return regs.fifo.frdy | (self.dcp_out.remaining() & regs.fifo.dtln_mask);
        }
        const p = self.openedPipe(n) orelse return 0;
        const i = n - 1;
        if (p.in()) {
            const len = self.pipe_in[i].len & regs.fifo.dtln_mask;
            return if (self.pipe_sent[i].ready) len else regs.fifo.frdy | len;
        }
        return regs.fifo.frdy | (self.pipe_out[i].remaining() & regs.fifo.dtln_mask);
    }

    pub fn cfifoControl(self: *Device, value: u16) void {
        const n = self.cfifoPipe();
        if (n == 0) {
            if (value & regs.fifo.bclr != 0) {
                if (self.cfifoWritingDcp()) self.dcp_in.clear() else self.dcp_out.clear();
            }
            if (value & regs.fifo.bval != 0 and self.cfifoWritingDcp()) {
                self.dcp_sent.fill(self.dcp_in.staged());
                self.dcp_in.clear();
                self.packets_sent +|= 1;
            }
            return;
        }
        self.pipeControl(n, value);
    }

    pub fn cfifoWrite(self: *Device, value: u32, width: u3) void {
        const n = self.cfifoPipe();
        if (n == 0) {
            if (!self.cfifoWritingDcp()) {
                self.bad_pipe +|= 1;
                return;
            }
            const maxp = self.dcpmaxp & 0x007F;
            fifo.fillWord(&self.dcp_in, value, width, if (maxp == 0) 64 else maxp, &self.oversize);
            return;
        }
        const p = self.openedPipe(n) orelse {
            self.bad_pipe +|= 1;
            return;
        };
        if (!p.in()) {
            self.bad_pipe +|= 1;
            return;
        }
        const maxp = p.max_packet & regs.pipe.maxp_mask;
        fifo.fillWord(&self.pipe_in[n - 1], value, width, maxp, &self.oversize);
    }

    pub fn cfifoRead(self: *Device, width: u3) u32 {
        const n = self.cfifoPipe();
        if (n == 0) {
            if (self.cfifoWritingDcp()) {
                self.bad_pipe +|= 1;
                return 0;
            }
            if (!self.dcp_out.ready) {
                self.not_ready +|= 1;
                return 0;
            }
            return fifo.drainWord(&self.dcp_out, width, &self.overdrain);
        }
        const p = self.openedPipe(n) orelse {
            self.bad_pipe +|= 1;
            return 0;
        };
        if (p.in()) {
            self.bad_pipe +|= 1;
            return 0;
        }
        const staging = &self.pipe_out[n - 1];
        if (!staging.ready) {
            self.not_ready +|= 1;
            return 0;
        }
        return fifo.drainWord(staging, width, &self.overdrain);
    }

    fn pipeControl(self: *Device, n: u4, value: u16) void {
        const p = self.openedPipe(n) orelse {
            self.bad_pipe +|= 1;
            return;
        };
        const i = n - 1;
        if (value & regs.fifo.bclr != 0) {
            if (p.in()) self.pipe_in[i].clear() else self.pipe_out[i].clear();
        }
        if (value & regs.fifo.bval != 0 and p.in()) {
            self.commitPipeIn(i);
        }
    }

    fn commitPipeIn(self: *Device, i: usize) void {
        if (self.pipe_sent[i].ready) {
            self.overrun +|= 1;
            return;
        }
        self.pipe_sent[i].fill(self.pipe_in[i].staged());
        self.pipe_in[i].clear();
        self.packets_sent +|= 1;
    }

    // --- D0FIFO / D1FIFO data ports (PIPE1..PIPE9 + DREQE DMA handshake) ---

    pub fn selectDataPort(self: *Device, which: u32, value: u16) void {
        self.dfifo.select(which, value, self.cfifoHeldPipe());
    }

    pub fn dataPortStatus(self: *const Device, which: u32) u16 {
        const idx = self.dfifo.ports[which].pipe() orelse return 0;
        const n: u4 = @intCast(idx);
        const p = self.openedPipe(n) orelse return 0;
        const i = n - 1;
        if (p.in()) {
            const len = self.pipe_in[i].len & regs.fifo.dtln_mask;
            return if (self.pipe_sent[i].ready) len else regs.fifo.frdy | len;
        }
        if (!self.pipe_out[i].ready) return 0;
        return regs.fifo.frdy | (self.pipe_out[i].remaining() & regs.fifo.dtln_mask);
    }

    pub fn dataPortRead(self: *Device, which: u32, access: u3) u32 {
        const idx = self.dfifo.ports[which].pipe() orelse {
            self.dfifo.ports[which].bad_pipe +|= 1;
            return 0;
        };
        const n: u4 = @intCast(idx);
        const p = self.openedPipe(n) orelse {
            self.bad_pipe +|= 1;
            return 0;
        };
        if (!self.dfifo.accepts(which, access)) return 0;
        // Device OUT pipe is read by firmware/DMA (`pipe_is_in = !p.in()` for dfifo.runs).
        if (!self.dfifo.runs(which, !p.in(), true)) return 0;
        const staging = &self.pipe_out[n - 1];
        if (!staging.ready) {
            self.not_ready +|= 1;
            return 0;
        }
        const value = fifo.drainWord(staging, access, &self.overdrain);
        if (!staging.ready and self.dfifo.ports[which].autoClears()) staging.clear();
        return value;
    }

    pub fn dataPortWrite(self: *Device, which: u32, access: u3, value: u32) void {
        const idx = self.dfifo.ports[which].pipe() orelse {
            self.dfifo.ports[which].bad_pipe +|= 1;
            return;
        };
        const n: u4 = @intCast(idx);
        const p = self.openedPipe(n) orelse {
            self.bad_pipe +|= 1;
            return;
        };
        if (!self.dfifo.accepts(which, access)) return;
        if (!self.dfifo.runs(which, !p.in(), false)) return;
        const maxp = p.max_packet & regs.pipe.maxp_mask;
        const i = n - 1;
        fifo.fillWord(&self.pipe_in[i], value, access, maxp, &self.oversize);
        if (self.dfifo.ports[which].dmaEnabled() and maxp > 0 and self.pipe_in[i].len >= maxp) {
            self.commitPipeIn(i);
        }
    }

    pub fn dataPortControl(self: *Device, which: u32, value: u16) void {
        const idx = self.dfifo.ports[which].pipe() orelse {
            self.dfifo.ports[which].bad_pipe +|= 1;
            return;
        };
        self.pipeControl(@intCast(idx), value);
    }

    /// True when data port `which` has DREQE set and its aimed pipe buffer is
    /// ready for a DMA/DTC transfer.
    pub fn dmaRequestActive(self: *const Device, which: u32) bool {
        if (!self.dfifo.dmaEnabled(which)) return false;
        const idx = self.dfifo.ports[which].pipe() orelse return false;
        const n: u4 = @intCast(idx);
        const p = self.openedPipe(n) orelse return false;
        const i = n - 1;
        if (p.in()) {
            const maxp = p.max_packet & regs.pipe.maxp_mask;
            return !self.pipe_sent[i].ready and maxp > 0 and self.pipe_in[i].len < maxp;
        }
        return self.pipe_out[i].ready;
    }

    // --- Far-end (host-side) packet entry points ---

    pub fn hostControlOut(self: *Device, bytes: []const u8) bool {
        if (self.dcpStalled()) {
            self.nrdy |= regs.status.dcp;
            return false;
        }
        self.dcp_out.fill(bytes);
        self.brdy |= regs.status.dcp;
        return true;
    }

    pub fn hostTakeControlIn(self: *Device, into: []u8) ?u16 {
        if (self.dcpStalled() or !self.dcp_sent.ready) {
            self.nrdy |= regs.status.dcp;
            return null;
        }
        self.bemp |= regs.status.dcp;
        return self.dcp_sent.drain(into);
    }

    pub fn hostBulkOut(self: *Device, endpoint: u4, bytes: []const u8) bool {
        const n = self.findPipe(endpoint, false) orelse return false;
        const i = n - 1;
        const p = self.pipes[i];
        const bit: u16 = @as(u16, 1) << n;
        if (p.stalled()) {
            self.nrdy |= bit;
            return false;
        }
        if (self.pipe_out[i].ready) {
            self.overrun +|= 1;
            self.nrdy |= bit;
            return false;
        }
        const maxp = p.max_packet & regs.pipe.maxp_mask;
        if (bytes.len > self.pipe_out[i].data.len or (maxp > 0 and bytes.len > maxp)) {
            self.oversize +|= 1;
            return false;
        }
        self.pipe_out[i].fill(bytes);
        self.brdy |= bit;
        return true;
    }

    pub fn hostBulkIn(self: *Device, endpoint: u4, into: []u8) ?u16 {
        const n = self.findPipe(endpoint, true) orelse return null;
        const i = n - 1;
        const p = self.pipes[i];
        const bit: u16 = @as(u16, 1) << n;
        if (p.stalled() or !self.pipe_sent[i].ready) {
            self.nrdy |= bit;
            return null;
        }
        self.bemp |= bit;
        return self.pipe_sent[i].drain(into);
    }

    pub fn refusals(self: *const Device) u32 {
        return self.bad_pipe +| self.not_ready +| self.overdrain +|
            self.oversize +| self.overrun +| self.unselected +| self.dfifo.refusals();
    }

    pub fn quiet(self: *const Device) bool {
        const active_status = regs.int0.dvsq_mask | regs.int0.ctsq_mask | regs.int0.valid | regs.int0.ctrt;
        return self.packets_sent == 0 and self.resets == 0 and
            self.brdy == 0 and self.bemp == 0 and self.nrdy == 0 and
            self.cfifosel == 0 and self.dfifo.quiet() and self.refusals() == 0 and
            (self.status & active_status) == 0;
    }
};

test "usbhs device settles to High-Speed with HSE and Full-Speed without HSE" {
    var dev: Device = .{};
    const syscfg_hs = regs.syscfg.usbe | regs.syscfg.cnen | regs.syscfg.dprpu | regs.syscfg.hse;
    dev.connectVbus(0);
    try std.testing.expect(dev.interruptStatus() & regs.int0.vbint != 0);
    try std.testing.expect(dev.interruptStatus() & regs.int0.vbsts != 0);
    try std.testing.expectEqual(@as(u16, regs.int0.dvsq_powered), dev.interruptStatus() & regs.int0.dvsq_mask);

    dev.settle(syscfg_hs);
    try std.testing.expectEqual(@as(u16, regs.int0.dvsq_default), dev.interruptStatus() & regs.int0.dvsq_mask);
    try std.testing.expectEqual(@as(u16, regs.port.rhst_high), dev.portStatus());
    try std.testing.expectEqual(@as(u16, regs.port.lnst_j), dev.lineState(syscfg_hs));

    // Drop pull-up and re-attach without HSE -> Full-Speed.
    dev.settle(regs.syscfg.usbe | regs.syscfg.cnen);
    try std.testing.expectEqual(@as(u16, 0), dev.portStatus());
    const syscfg_fs = regs.syscfg.usbe | regs.syscfg.cnen | regs.syscfg.dprpu;
    dev.settle(syscfg_fs);
    try std.testing.expectEqual(@as(u16, regs.port.rhst_full), dev.portStatus());
}

test "usbhs device supports DCP SETUP, IN/OUT data, status stage, and bulk/iso pipes with NRDY" {
    var dev: Device = .{};
    const syscfg_hs = regs.syscfg.usbe | regs.syscfg.cnen | regs.syscfg.dprpu | regs.syscfg.hse;
    dev.connectVbus(syscfg_hs);

    // SET_ADDRESS -> Address state, USBADDR = 7
    dev.setup(.{ 0x00, 0x05, 7, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u16, 7), dev.usbaddr);
    try std.testing.expectEqual(@as(u16, regs.int0.dvsq_address), dev.interruptStatus() & regs.int0.dvsq_mask);

    // SET_CONFIGURATION -> Configured
    dev.setup(.{ 0x00, 0x09, 1, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u16, regs.int0.dvsq_configured), dev.interruptStatus() & regs.int0.dvsq_mask);
    dev.writeDcpCtr(regs.dcpctr.ccpl | regs.dcpctr.pid_buf);
    try std.testing.expectEqual(@as(u16, regs.int0.ctsq_idle), dev.interruptStatus() & regs.int0.ctsq_mask);

    // Open PIPE1 as HS bulk IN (512B) and PIPE2 as HS bulk OUT (512B) and PIPE3 as iso IN (1024B maxp)
    dev.selectPipe(1);
    dev.writePipeCfg(regs.pipe.type_bulk | regs.pipe.dir_transmit | 1);
    dev.writePipeMaxp(512);
    dev.selectPipe(2);
    dev.writePipeCfg(regs.pipe.type_bulk | 2);
    dev.writePipeMaxp(512);
    dev.selectPipe(3);
    dev.writePipeCfg(regs.pipe.type_iso | regs.pipe.dir_transmit | 3);
    dev.writePipeMaxp(1024);
    try std.testing.expectEqual(@as(u16, 1024), dev.readPipeMaxp());
    dev.selectPipe(0);

    // Host polls IN ep 1 before firmware commits -> NRDY raised
    var rx: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?u16, null), dev.hostBulkIn(1, &rx));
    try std.testing.expect(dev.nrdy & (1 << 1) != 0);
    try std.testing.expect(dev.interruptStatus() & regs.int0.nrdy != 0);
    dev.nrdy &= ~@as(u16, 1 << 1);

    // Firmware stages via D0FIFO with DREQE and commits via BVAL
    dev.selectDataPort(0, (regs.dfifo.mbw_16 << regs.dfifo.mbw_shift) | regs.dfifo.dreqe | 1);
    try std.testing.expect(dev.dmaRequestActive(0));
    dev.dataPortWrite(0, 2, 0x4241);
    dev.dataPortControl(0, regs.fifo.bval);
    try std.testing.expect(!dev.dmaRequestActive(0));
    const got = dev.hostBulkIn(1, &rx) orelse return error.NothingSent;
    try std.testing.expectEqualSlices(u8, "AB", rx[0..got]);
    try std.testing.expect(dev.bemp & (1 << 1) != 0);
    try std.testing.expect(dev.dmaRequestActive(0));

    // Host delivers OUT payload on ep 2 -> D1FIFO DREQE becomes active
    dev.selectDataPort(1, (regs.dfifo.mbw_16 << regs.dfifo.mbw_shift) | regs.dfifo.dreqe | regs.dfifo.dclrm | 2);
    try std.testing.expect(!dev.dmaRequestActive(1));
    try std.testing.expect(dev.hostBulkOut(2, "XY"));
    try std.testing.expect(dev.brdy & (1 << 2) != 0);
    try std.testing.expect(dev.dmaRequestActive(1));
    try std.testing.expectEqual(@as(u32, 0x5958), dev.dataPortRead(1, 2));
    try std.testing.expect(!dev.dmaRequestActive(1));
}
