//! The USBFS controller in device role: the window at 0x40250000 and the
//! registers a device driver reads back during bring-up.
//!
//! USBFS shares its register layout with USBHS (ra8_hal/regs/usb.zig), so the
//! offsets come from usbhs/regs.zig. What differs is the role: this side is
//! the device half of the board's USB loop, so what it reports is whether
//! VBUS is present and what the line looks like once the driver pulls D+ up.
//!
//! Everything the model does not own lands in a 16-bit shadow and reads back,
//! which is what the sparse register file did, minus the alternating
//! 0/all-ones answers to reads.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const bulk = @import("bulk.zig");
pub const dcp = @import("dcp.zig");
pub const host = @import("host.zig");
const periph = @import("../registry.zig");
pub const pipe = @import("pipe.zig");
const regs = @import("../usbhs/regs.zig");
const usbhs_dfifo = @import("../usbhs/dfifo.zig");
const usbhs_far = @import("../usbhs/far.zig");
const usbhs_fifo = @import("../usbhs/fifo.zig");
const usbhs_phy = @import("../usbhs/phy.zig");
const usbhs_pipe = @import("../usbhs/pipe.zig");
const usbhs_xfer = @import("../usbhs/xfer/xfer.zig");

pub const window = struct {
    pub const base: u32 = 0x4025_0000;
    pub const span: u32 = 0x200;
    pub const word: u32 = 2;
    pub const words: u32 = span / word;
};

/// INTSTS0: the bits a device driver polls and clears.
pub const intsts0 = struct {
    pub const vbint: u16 = 1 << 15;
    const resm: u16 = 1 << 14;
    const sofr: u16 = 1 << 13;
    pub const dvst: u16 = 1 << 12;
    pub const ctrt: u16 = 1 << 11;
    const vbsts: u16 = 1 << 7;
    pub const valid: u16 = 1 << 3;
    /// DVSQ[2:0]: the device state the controller tracks on its own.
    pub const dvsq_mask: u16 = 0x0070;
    pub const dvsq_powered: u16 = 0x0000;
    pub const dvsq_default: u16 = 0x0010;
    pub const dvsq_address: u16 = 0x0020;
    pub const dvsq_configured: u16 = 0x0030;
    /// Status flags the driver clears by writing 0; a 1 leaves them alone.
    /// CTSQ[2:0]: the control-transfer stage the controller is in.
    pub const ctsq_mask: u16 = 0x0007;
    pub const ctsq_idle: u16 = 0b000;
    pub const ctsq_read_data: u16 = 0b001;
    pub const ctsq_read_status: u16 = 0b010;
    const ctsq_write_data: u16 = 0b011;
    pub const ctsq_write_status: u16 = 0b100;
    const ctsq_no_data_status: u16 = 0b101;
    const write_zero_clears: u16 = vbint | resm | sofr | dvst | ctrt | valid;
};

/// The standard requests the SIE acts on by itself, and what it keeps of them.
pub const request = struct {
    pub const set_address: u8 = 0x05;
    pub const set_configuration: u8 = 0x09;
    pub const address_mask: u8 = 0x7F;

    /// A standard host-to-device request addressed to the device itself.
    fn standardOut(packet: [8]u8, code: u8) bool {
        return packet[0] == 0x00 and packet[1] == code;
    }
};

pub const Device = struct {
    base: u32 = window.base,
    /// VBUS on the device jack. A board fact: the self-loop apps cable the
    /// two jacks together, so the board says when it is there.
    vbus: bool = false,
    syscfg: u16 = 0,
    status: u16 = 0,
    shadow: [window.words]u16 = @splat(0),
    /// The control FIFO port, aimed at the DCP.
    control: dcp.Dcp = .{},
    /// PIPE1 through PIPE9.
    pipes: pipe.Pipes = .{},
    /// The CFIFO port aimed at one of those pipes.
    endpoints: bulk.Bulk = .{},
    /// D0FIFO and D1FIFO data ports in Device mode (`DCFM == 0`).
    dfifo: usbhs_dfifo.Ports = .{},
    /// Device-mode NRDYSTS (W0C).
    nrdy: u16 = 0,

    /// Host-role state active when `SYSCFG.DCFM == 1` (Full-Speed Host, e.g. FPB-RA8E1).
    host_attached: bool = false,
    host_seen: bool = false,
    host_dvstctr0: u16 = 0,
    host_speed: usbhs_phy.Speed = .none,
    host_resets: u32 = 0,
    host_pipes: usbhs_pipe.Table = .{},
    host_xfer: usbhs_xfer.Transfer = .{},

    /// Accesses refused, each for its own reason.
    misaligned: u32 = 0,
    read_only: u32 = 0,

    /// Power the jack, the way plugging a cable in would. VBINT latches the
    /// change for the driver to see.
    pub fn connectVbus(self: *Device) void {
        defer self.settle();
        if (!self.vbus) self.status |= intsts0.vbint;
        self.vbus = true;
    }

    /// True when `SYSCFG.DCFM == 1` (Full-Speed Host role).
    pub fn isHostMode(self: *const Device) bool {
        return self.syscfg & regs.syscfg.dcfm != 0;
    }

    /// Attach a far-end USB device to this controller's Host port (`DCFM == 1`).
    pub fn attachHostDevice(self: *Device, peer: usbhs_far.Far) void {
        self.host_xfer.far = peer;
        self.host_attached = true;
        self.updateHostAttach();
    }

    /// Detach the far-end USB device from this controller's Host port; latches `INTSTS1.DTCH` if visible.
    pub fn detachHostDevice(self: *Device) void {
        self.host_attached = false;
        self.updateHostAttach();
    }

    fn hostPowered(self: *const Device) bool {
        return self.isHostMode() and (self.syscfg & regs.syscfg.usbe != 0);
    }

    /// USBFS host port observes a device once USBE, DCFM, and DVSTCTR0.VBUSEN are asserted.
    fn hostSees(self: *const Device) bool {
        return self.hostPowered() and (self.host_dvstctr0 & regs.port.vbusen != 0);
    }

    fn hostLive(self: *const Device) bool {
        return self.hostPowered() and self.host_attached and self.host_speed != .none;
    }

    fn updateHostAttach(self: *Device) void {
        const visible = self.host_attached and self.hostSees();
        if (visible and !self.host_seen) {
            self.host_xfer.intsts1 |= regs.int1.attch;
        } else if (!visible and self.host_seen) {
            self.host_xfer.intsts1 |= regs.int1.dtch;
            self.host_speed = .none;
            self.host_dvstctr0 &= ~(regs.port.uact | regs.port.uact_hw);
        }
        self.host_seen = visible;
    }

    /// Pump pending host IN/OUT transfers on a board boundary.
    pub fn pumpHost(self: *Device) void {
        if (!self.hostPowered()) return;
        _ = self.host_xfer.readyStatus(&self.host_pipes);
        _ = self.host_xfer.emptyStatus(&self.host_pipes);
    }

    /// True when data port `which` (`0` = D0FIFO, `1` = D1FIFO) has `DREQE` set
    /// and its aimed pipe buffer is ready for a DMA/DTC transfer.
    pub fn dmaRequestActive(self: *const Device, which: u32) bool {
        if (self.syscfg & regs.syscfg.usbe == 0) return false;
        if (self.isHostMode()) return self.host_xfer.dmaRequestActive(which, &self.host_pipes);
        if (!self.dfifo.dmaEnabled(which)) return false;
        const idx = self.dfifo.ports[which].pipe() orelse return false;
        const n: u4 = @intCast(idx);
        const p = bulk.opened(&self.pipes, n) orelse return false;
        const i = n - 1;
        if (p.in()) {
            const maxp = p.max_packet & regs.pipe.maxp_mask;
            return !self.endpoints.sent[i].ready and maxp > 0 and self.endpoints.in[i].len < maxp;
        }
        return self.endpoints.out[i].ready;
    }

    pub fn quiet(self: *const Device) bool {
        if (self.dmaRequestActive(0) or self.dmaRequestActive(1)) return false;
        if (self.isHostMode()) {
            return self.host_resets == 0 and self.host_pipes.quiet() and self.host_xfer.quiet();
        }
        return true;
    }

    /// A SETUP packet from the host on the other jack lands on the DCP:
    /// USBREQ, USBVAL, USBINDX and USBLENG take its four fields, VALID and
    /// CTRT latch, and CTSQ moves to the stage the request asks for.
    /// SET_ADDRESS never reaches the driver: the SIE answers it, loads
    /// USBADDR and moves to the Address state. SET_CONFIGURATION reaches the
    /// driver like any request, and the SIE tracks the state it implies.
    pub fn setup(self: *Device, packet: [8]u8) void {
        // A SETUP sets the DCP PID back to NAK, clearing any earlier STALL.
        self.shadow[regs.reg.dcpctr / window.word] &= ~regs.dcpctr.pid_mask;
        if (request.standardOut(packet, request.set_address)) return self.addressed(packet[2]);
        if (request.standardOut(packet, request.set_configuration)) self.configured(packet[2]);
        const field = std.mem.readInt;
        self.shadow[regs.reg.usbreq / window.word] = field(u16, packet[0..2], .little);
        self.shadow[regs.reg.usbval / window.word] = field(u16, packet[2..4], .little);
        self.shadow[regs.reg.usbindx / window.word] = field(u16, packet[4..6], .little);
        const length = field(u16, packet[6..8], .little);
        self.shadow[regs.reg.usbleng / window.word] = length;
        const stage = if (length == 0)
            intsts0.ctsq_no_data_status
        else if (packet[0] & 0x80 != 0)
            intsts0.ctsq_read_data
        else
            intsts0.ctsq_write_data;
        self.status = (self.status & ~intsts0.ctsq_mask) | stage | intsts0.valid | intsts0.ctrt;
    }

    /// The host's status-stage token after a data stage: the OUT handshake
    /// that ends a control read, or the IN that ends a control write. CTSQ
    /// moves to the matching status stage with CTRT latched, which is the
    /// edge a driver waits for before it sets CCPL. A transfer the driver
    /// already ended, or one with no data stage, is left alone.
    pub fn statusStage(self: *Device) void {
        const next = switch (self.status & intsts0.ctsq_mask) {
            intsts0.ctsq_read_data => intsts0.ctsq_read_status,
            intsts0.ctsq_write_data => intsts0.ctsq_write_status,
            else => return,
        };
        self.status = (self.status & ~intsts0.ctsq_mask) | next | intsts0.ctrt;
    }

    fn addressed(self: *Device, value: u8) void {
        const address = value & request.address_mask;
        self.shadow[regs.reg.usbaddr / window.word] = address;
        self.moveTo(if (address != 0) intsts0.dvsq_address else intsts0.dvsq_default);
    }

    /// Only an addressed device can be configured; configuration 0 drops
    /// back to Address.
    fn configured(self: *Device, value: u8) void {
        const state = self.status & intsts0.dvsq_mask;
        if (state != intsts0.dvsq_address and state != intsts0.dvsq_configured) return;
        self.moveTo(if (value != 0) intsts0.dvsq_configured else intsts0.dvsq_address);
    }

    /// DCPCTR: PID reads back, BSTS reads ready, and CCPL ends the control
    /// transfer's status stage, so CTSQ goes back to idle with CTRT latched.
    fn controlPipe(self: *Device, value: u16) void {
        const stored = value & ~(regs.dcpctr.ccpl | regs.dcpctr.bsts);
        self.shadow[regs.reg.dcpctr / window.word] = stored;
        if (value & regs.dcpctr.ccpl == 0) return;
        if (self.status & intsts0.ctsq_mask == intsts0.ctsq_idle) return;
        const rest = self.status & ~intsts0.ctsq_mask;
        self.status = rest | intsts0.ctsq_idle | intsts0.ctrt;
    }

    fn controlPipeStatus(self: *const Device) u16 {
        return self.shadow[regs.reg.dcpctr / window.word] | regs.dcpctr.bsts;
    }

    fn attached(self: *const Device) bool {
        return self.lineState() == regs.port.lnst_j and self.syscfg & regs.syscfg.usbe != 0;
    }

    /// The host on the other jack resets the bus as soon as it sees the
    /// pull-up, so an attach lands straight in the Default state at full
    /// speed with DVST latched. Dropping the pull-up goes back to Powered.
    /// Rewriting SYSCFG while attached keeps the state the host got it to.
    fn settle(self: *Device) void {
        if (!self.attached()) return self.moveTo(intsts0.dvsq_powered);
        if (self.status & intsts0.dvsq_mask == intsts0.dvsq_powered) self.moveTo(intsts0.dvsq_default);
    }

    /// DVSQ takes the new state and DVST latches the change.
    fn moveTo(self: *Device, want: u16) void {
        if (self.status & intsts0.dvsq_mask == want) return;
        self.status = (self.status & ~intsts0.dvsq_mask) | want | intsts0.dvst;
    }

    /// DVSTCTR0.RHST: full speed once reset completed in either Device or Host role.
    pub fn portStatus(self: *const Device) u16 {
        if (self.isHostMode()) {
            const rhst: u16 = if (self.host_speed == .full) regs.port.rhst_full else 0;
            return (self.host_dvstctr0 & ~regs.port.rhst_mask) | rhst;
        }
        const stored = self.shadow[regs.reg.dvstctr0 / window.word] & ~regs.port.rhst_mask;
        if (self.status & intsts0.dvsq_mask == intsts0.dvsq_powered) return stored;
        return stored | regs.port.rhst_full;
    }

    fn aligned(self: *Device, offset: u32) bool {
        if (offset % window.word == 0 and offset < window.span) return true;
        self.misaligned += 1;
        return false;
    }

    fn isCfifoData(offset: u32) bool {
        return offset >= regs.reg.cfifo and offset < regs.reg.cfifo + 2 * window.word;
    }

    fn isAnyFifoData(offset: u32) bool {
        return isCfifoData(offset) or usbhs_dfifo.isData(offset);
    }

    /// SYSSTS0.LNST: J-state when a device-role driver pulls D+ up with VBUS
    /// present, or when a host-role driver supplies VBUSEN with a device attached.
    pub fn lineState(self: *const Device) u16 {
        if (self.isHostMode()) {
            return if (self.host_attached and self.hostSees()) regs.port.lnst_j else 0;
        }
        const pulled_up = self.syscfg & regs.syscfg.dprpu != 0;
        if (self.vbus and pulled_up) return regs.port.lnst_j;
        return 0;
    }

    /// USBFS_INT: enabled status bit pending in INTSTS0 (Device/Host) or INTSTS1 (Host).
    pub fn interruptLine(self: *const Device) bool {
        const enabled0 = self.shadow[regs.reg.intenb0 / window.word];
        if (self.isHostMode()) {
            if (self.syscfg & regs.syscfg.usbe == 0) return false;
            const enabled1 = self.shadow[regs.reg.intenb1 / window.word];
            return (self.host_xfer.intsts0.value() & enabled0 & 0xFF00 != 0) or
                (self.host_xfer.intsts1 & enabled1 != 0);
        }
        return self.interruptStatus() & enabled0 & 0xFF00 != 0;
    }

    pub fn interruptStatus(self: *const Device) u16 {
        const live: u16 = if (self.vbus) intsts0.vbsts else 0;
        const nrdy_bit: u16 = if (self.nrdy != 0) regs.int0.nrdy else 0;
        return (self.status & ~intsts0.vbsts) | live | self.control.summary() | self.endpoints.summary() | nrdy_bit;
    }

    pub fn read(self: *Device, address: u32, width: u3) u32 {
        const offset = address -% self.base;
        if (!isAnyFifoData(offset) and !self.aligned(offset)) return 0;
        if (self.isHostMode()) return self.readHost(offset, width);
        if (isCfifoData(offset)) {
            return if (self.bulkPipe()) |n|
                self.endpoints.readData(&self.pipes, n, width)
            else
                self.control.readData(width);
        }
        if (usbhs_dfifo.portOf(offset)) |which| return self.readDeviceDataPort(which, offset, width);
        if (pipe.Pipes.owns(offset)) return self.pipes.read(offset);
        return switch (offset) {
            regs.reg.syscfg => self.syscfg,
            regs.reg.syssts0 => self.lineState(),
            regs.reg.intsts0 => self.interruptStatus(),
            regs.reg.dvstctr0 => self.portStatus(),
            regs.reg.dcpctr => self.controlPipeStatus(),
            regs.reg.cfifosel => self.control.sel,
            regs.reg.cfifoctr,
            => if (self.bulkPipe()) |n|
                self.endpoints.status(&self.pipes, n)
            else
                self.control.status(),
            regs.reg.brdysts => @intFromBool(self.control.brdy) | self.endpoints.brdy,
            regs.reg.bempsts => @intFromBool(self.control.bemp) | self.endpoints.bemp,
            regs.reg.nrdysts => self.nrdy,
            else => self.shadow[offset / window.word],
        };
    }

    pub fn write(self: *Device, address: u32, width: u3, value: u32) void {
        const offset = address -% self.base;
        if (!isAnyFifoData(offset) and !self.aligned(offset)) return;
        const v: u16 = @truncate(value);
        if (offset == regs.reg.syscfg) {
            self.syscfg = v;
            if (self.syscfg & regs.syscfg.usbe == 0) {
                self.host_speed = .none;
                self.host_dvstctr0 &= ~(regs.port.uact | regs.port.uact_hw);
            }
            self.settle();
            self.updateHostAttach();
            return;
        }
        if (self.isHostMode()) {
            self.writeHost(offset, width, value, v);
            return;
        }
        if (isCfifoData(offset)) {
            if (self.bulkPipe()) |n| {
                self.endpoints.writeData(&self.pipes, n, value, width);
            } else {
                self.control.writeData(value, width);
            }
            return;
        }
        if (usbhs_dfifo.portOf(offset)) |which| {
            self.writeDeviceDataPort(which, offset, width, value, v);
            return;
        }
        if (pipe.Pipes.owns(offset)) return self.pipes.write(offset, v);
        switch (offset) {
            regs.reg.syssts0 => self.read_only += 1,
            regs.reg.usbreq, regs.reg.usbval, regs.reg.usbindx, regs.reg.usbleng => self.read_only += 1,
            regs.reg.intsts0 => self.status &= v | ~intsts0.write_zero_clears,
            regs.reg.dcpctr => self.controlPipe(v),
            regs.reg.cfifosel => self.selectPort(v),
            regs.reg.cfifoctr,
            => if (self.bulkPipe()) |n| {
                self.endpoints.control(&self.pipes, n, v);
            } else {
                self.control.control(v);
            },
            regs.reg.brdysts => {
                self.control.brdy = self.control.brdy and v & 1 != 0;
                self.endpoints.brdy &= v;
            },
            regs.reg.bempsts => {
                self.control.bemp = self.control.bemp and v & 1 != 0;
                self.endpoints.bemp &= v;
            },
            regs.reg.nrdysts => self.nrdy &= v,
            else => self.shadow[offset / window.word] = v,
        }
    }

    // --- Device-mode D0FIFO / D1FIFO ---

    fn readDeviceDataPort(self: *Device, which: u32, offset: u32, width: u3) u32 {
        if (usbhs_dfifo.isData(offset)) {
            const idx = self.dfifo.ports[which].pipe() orelse {
                self.dfifo.ports[which].bad_pipe +|= 1;
                return 0;
            };
            const n: u4 = @intCast(idx);
            const p = bulk.opened(&self.pipes, n) orelse {
                self.endpoints.bad_pipe +|= 1;
                return 0;
            };
            if (!self.dfifo.accepts(which, width)) return 0;
            if (!self.dfifo.runs(which, !p.in(), true)) return 0;
            const staging = &self.endpoints.out[n - 1];
            if (!staging.ready) {
                self.endpoints.not_ready +|= 1;
                return 0;
            }
            const val = usbhs_fifo.drainWord(staging, width, &self.endpoints.overdrain);
            if (!staging.ready and self.dfifo.ports[which].autoClears()) staging.clear();
            return val;
        }
        if (usbhs_dfifo.isControl(offset)) {
            const idx = self.dfifo.ports[which].pipe() orelse return 0;
            const n: u4 = @intCast(idx);
            const p = bulk.opened(&self.pipes, n) orelse return 0;
            const i = n - 1;
            if (p.in()) {
                const len = self.endpoints.in[i].len & regs.fifo.dtln_mask;
                return if (self.endpoints.sent[i].ready) len else regs.fifo.frdy | len;
            }
            if (!self.endpoints.out[i].ready) return 0;
            return regs.fifo.frdy | (self.endpoints.out[i].remaining() & regs.fifo.dtln_mask);
        }
        return self.dfifo.ports[which].sel;
    }

    fn writeDeviceDataPort(self: *Device, which: u32, offset: u32, width: u3, value: u32, v: u16) void {
        if (usbhs_dfifo.isData(offset)) {
            const idx = self.dfifo.ports[which].pipe() orelse {
                self.dfifo.ports[which].bad_pipe +|= 1;
                return;
            };
            const n: u4 = @intCast(idx);
            const p = bulk.opened(&self.pipes, n) orelse {
                self.endpoints.bad_pipe +|= 1;
                return;
            };
            if (!self.dfifo.accepts(which, width)) return;
            if (!self.dfifo.runs(which, !p.in(), false)) return;
            const maxp = p.max_packet & regs.pipe.maxp_mask;
            const i = n - 1;
            usbhs_fifo.fillWord(&self.endpoints.in[i], value, width, maxp, &self.endpoints.oversize);
            if (self.dfifo.ports[which].dmaEnabled() and maxp > 0 and self.endpoints.in[i].len >= maxp) {
                self.endpoints.control(&self.pipes, n, regs.fifo.bval);
            }
            return;
        }
        if (usbhs_dfifo.isControl(offset)) {
            const idx = self.dfifo.ports[which].pipe() orelse {
                self.dfifo.ports[which].bad_pipe +|= 1;
                return;
            };
            self.endpoints.control(&self.pipes, @intCast(idx), v);
            return;
        }
        const held: ?u32 = if (self.bulkPipe()) |n| @as(u32, n) else null;
        self.dfifo.select(which, v, held);
    }

    // --- Full-Speed Host mode (`SYSCFG.DCFM == 1`) ---

    fn hostSelectedMaxPacket(self: *const Device) u16 {
        const index = self.host_xfer.port.pipe() orelse return 0;
        if (index == 0) return regs.staging.reply_cap;
        return self.host_pipes.pipes[index].maxp;
    }

    fn readHost(self: *Device, offset: u32, width: u3) u32 {
        if (isCfifoData(offset)) return self.host_xfer.port.readData(width);
        if (usbhs_dfifo.portOf(offset)) |which| {
            if (usbhs_dfifo.isData(offset)) return self.host_xfer.readData(which, width, &self.host_pipes);
            if (usbhs_dfifo.isControl(offset)) return self.host_xfer.dataStatus(which, &self.host_pipes);
            return self.host_xfer.data.ports[which].sel;
        }
        return switch (offset) {
            regs.reg.syscfg => self.syscfg,
            regs.reg.syssts0 => self.lineState(),
            regs.reg.dvstctr0 => self.portStatus(),
            regs.reg.pipesel => self.host_pipes.selected,
            regs.reg.pipecfg => self.host_pipes.config(),
            regs.reg.pipemaxp => self.host_pipes.maxPacket(),
            regs.reg.cfifosel => self.host_xfer.port.sel,
            regs.reg.cfifoctr => self.host_xfer.port.status(),
            regs.reg.brdysts => self.host_xfer.readyStatus(&self.host_pipes),
            regs.reg.bempsts => self.host_xfer.emptyStatus(&self.host_pipes),
            regs.reg.intsts0 => self.host_xfer.interruptStatus(&self.host_pipes),
            regs.reg.intsts1 => self.host_xfer.intsts1,
            regs.reg.dcpctr => self.host_xfer.dcpctr,
            regs.reg.usbreq => self.host_xfer.usbreq,
            regs.reg.usbval => self.host_xfer.usbval,
            regs.reg.usbindx => self.host_xfer.usbindx,
            regs.reg.usbleng => self.host_xfer.usbleng,
            else => if (regs.isPipeCtr(offset))
                self.host_pipes.control(regs.pipeCtrIndex(offset))
            else
                self.shadow[offset / window.word],
        };
    }

    fn writeHost(self: *Device, offset: u32, width: u3, value: u32, v: u16) void {
        if (isCfifoData(offset)) {
            self.host_xfer.port.writeData(value, width, self.hostSelectedMaxPacket());
            return;
        }
        if (usbhs_dfifo.portOf(offset)) |which| {
            if (usbhs_dfifo.isData(offset)) {
                self.host_xfer.writeData(which, width, value, &self.host_pipes);
                return;
            }
            if (usbhs_dfifo.isControl(offset)) {
                self.host_xfer.dataControl(which, v, &self.host_pipes);
                return;
            }
            self.host_xfer.selectData(which, v);
            return;
        }
        switch (offset) {
            regs.reg.syssts0 => self.read_only += 1,
            regs.reg.dvstctr0 => self.setHostPort(v),
            regs.reg.cfifosel => self.host_xfer.port.select(v),
            regs.reg.cfifoctr => {
                if (v & regs.fifo.bclr != 0) self.host_xfer.port.clear();
                if (v & regs.fifo.bval != 0) self.host_xfer.commit(&self.host_pipes);
            },
            regs.reg.dcpctr => {
                const ccpl_was_set = self.host_xfer.dcpctr & regs.dcpctr.ccpl != 0;
                self.host_xfer.dcpctr = v & ~(regs.dcpctr.sureq | regs.dcpctr.sureqclr);
                if (v & regs.dcpctr.sureq != 0) self.host_xfer.launch(self.hostLive());
                if (v & regs.dcpctr.ccpl != 0 and !ccpl_was_set) self.host_xfer.complete();
            },
            regs.reg.brdysts => self.host_xfer.clearReady(v),
            regs.reg.bempsts => self.host_xfer.clearEmpty(v),
            regs.reg.intsts0 => self.host_xfer.clearInterrupt(v),
            regs.reg.intsts1 => self.host_xfer.intsts1 &= v,
            regs.reg.nrdysts => self.shadow[offset / window.word] &= v,
            regs.reg.usbreq => self.host_xfer.usbreq = v,
            regs.reg.usbval => self.host_xfer.usbval = v,
            regs.reg.usbindx => self.host_xfer.usbindx = v,
            regs.reg.usbleng => self.host_xfer.usbleng = v,
            regs.reg.pipesel => self.host_pipes.select(v),
            regs.reg.pipecfg => _ = self.host_pipes.configure(v),
            regs.reg.pipemaxp => _ = self.host_pipes.setMaxPacket(v),
            else => {
                if (regs.isPipeCtr(offset)) {
                    const index = regs.pipeCtrIndex(offset);
                    if (self.host_pipes.setControl(index, v)) self.host_xfer.pipeArmed(index, &self.host_pipes);
                    return;
                }
                self.shadow[offset / window.word] = v;
            },
        }
    }

    fn setHostPort(self: *Device, value: u16) void {
        if (!self.hostPowered()) return;
        const was_rst = self.host_dvstctr0 & regs.port.usbrst != 0;
        const now_rst = value & regs.port.usbrst != 0;
        self.host_dvstctr0 = value & ~regs.port.rhst_mask;
        self.updateHostAttach();
        if (was_rst and !now_rst) {
            self.host_resets +|= 1;
            self.host_speed = if (self.host_attached and self.hostSees()) .full else .none;
            self.host_xfer.busReset();
        }
    }

    pub fn refusals(self: *const Device) u32 {
        const port = self.control.refusals() + self.endpoints.refusals() + self.dfifo.refusals();
        const host_ref = self.host_pipes.refusals() + self.host_xfer.refusals();
        return self.misaligned + self.read_only + port + self.pipes.unselected + host_ref;
    }

    /// CFIFOSEL.CURPIPE when it names a pipe the driver opened. The port
    /// then belongs to that pipe; otherwise it is the DCP's.
    fn bulkPipe(self: *const Device) ?u4 {
        const n: u4 = @truncate(self.control.sel & regs.fifo.curpipe_mask);
        _ = bulk.opened(&self.pipes, n) orelse return null;
        return n;
    }

    /// CFIFOSEL: aiming at an opened pipe is not a DCP refusal.
    fn selectPort(self: *Device, value: u16) void {
        const n: u4 = @truncate(value & regs.fifo.curpipe_mask);
        if (bulk.opened(&self.pipes, n) != null) {
            self.control.sel = value;
        } else self.control.select(value);
    }

    pub fn block(self: *Device) periph.Block {
        return .{
            .name = "USBFS-device",
            .base = self.base,
            .size = window.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Device = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Device = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const usbfs = @This();

const test_regs = chip_root.periph.usbhs.regs;

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

test "the window is the controller's own" {
    var device = usbfs.Device{};
    const block = device.block();
    try std.testing.expectEqual(@as(u32, 0x4025_0000), block.base);
    try std.testing.expect(block.covers(at(test_regs.reg.dcpctr)));
    try std.testing.expect(!block.covers(usbfs.window.base + usbfs.window.span));
}

test "the line stays SE0 until the device pulls D+ up with VBUS present" {
    var device = usbfs.Device{};
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.syssts0), 2));
    device.connectVbus();
    try std.testing.expectEqual(@as(u32, test_regs.port.lnst_j), device.read(at(test_regs.reg.syssts0), 2));
}

test "host role sees no device-side J-state" {
    var device = usbfs.Device{};
    device.connectVbus();
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu | test_regs.syscfg.dcfm);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.syssts0), 2));
}

test "VBUS latches VBINT and VBSTS follows the jack" {
    var device = usbfs.Device{};
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.intsts0), 2));
    device.connectVbus();
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expect(status & usbfs.intsts0.vbint != 0);
    try std.testing.expect(status & usbfs.intsts0.vbsts != 0);
}

test "writing 0 clears VBINT; VBSTS cannot be cleared" {
    var device = usbfs.Device{};
    device.connectVbus();
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.vbint));
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, 0), status & usbfs.intsts0.vbint);
    try std.testing.expect(status & usbfs.intsts0.vbsts != 0);
}

test "SYSSTS0 refuses a store" {
    var device = usbfs.Device{};
    device.write(at(test_regs.reg.syssts0), 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 1), device.refusals());
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.syssts0), 2));
}

test "everything else reads back what was written" {
    var device = usbfs.Device{};
    device.write(at(test_regs.reg.dcpmaxp), 2, 0x0040);
    device.write(at(test_regs.reg.intenb0), 2, 0x9C00);
    try std.testing.expectEqual(@as(u32, 0x0040), device.read(at(test_regs.reg.dcpmaxp), 2));
    try std.testing.expectEqual(@as(u32, 0x9C00), device.read(at(test_regs.reg.intenb0), 2));
}

test "an odd address is refused" {
    var device = usbfs.Device{};
    device.write(at(0x21), 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(0x21), 1));
    try std.testing.expectEqual(@as(u32, 2), device.refusals());
}

fn pulledUp() usbfs.Device {
    var device = usbfs.Device{};
    device.connectVbus();
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu);
    return device;
}

test "the pull-up brings a bus reset: Default state, DVST, full speed" {
    var device = pulledUp();
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_default), status & usbfs.intsts0.dvsq_mask);
    try std.testing.expect(status & usbfs.intsts0.dvst != 0);
    const port = device.read(at(test_regs.reg.dvstctr0), 2);
    try std.testing.expectEqual(@as(u32, test_regs.port.rhst_full), port & test_regs.port.rhst_mask);
}

test "no reset while the module is off or VBUS is absent" {
    var device = usbfs.Device{};
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.intsts0), 2) & usbfs.intsts0.dvst);
    var off = usbfs.Device{};
    off.connectVbus();
    off.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.dprpu);
    try std.testing.expectEqual(@as(u32, 0), off.read(at(test_regs.reg.intsts0), 2) & usbfs.intsts0.dvsq_mask);
}

test "clearing DVST leaves the device state alone" {
    var device = pulledUp();
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.dvst));
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, 0), status & usbfs.intsts0.dvst);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_default), status & usbfs.intsts0.dvsq_mask);
}

test "dropping the pull-up goes back to Powered and latches DVST again" {
    var device = pulledUp();
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.dvst));
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe);
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_powered), status & usbfs.intsts0.dvsq_mask);
    try std.testing.expect(status & usbfs.intsts0.dvst != 0);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.dvstctr0), 2) & test_regs.port.rhst_mask);
}

test "RHST cannot be written; the rest of DVSTCTR0 reads back" {
    var device = usbfs.Device{};
    device.write(at(test_regs.reg.dvstctr0), 2, test_regs.port.rhst_high | test_regs.port.uact);
    try std.testing.expectEqual(@as(u32, test_regs.port.uact), device.read(at(test_regs.reg.dvstctr0), 2));
}

const get_descriptor = [8]u8{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 };

/// A no-data request the driver answers (SET_ADDRESS never reaches it).
const set_feature = [8]u8{ 0x00, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 };

test "a SETUP fills USBREQ, USBVAL, USBINDX and USBLENG" {
    var device = pulledUp();
    device.setup(get_descriptor);
    try std.testing.expectEqual(@as(u32, 0x0680), device.read(at(test_regs.reg.usbreq), 2));
    try std.testing.expectEqual(@as(u32, 0x0100), device.read(at(test_regs.reg.usbval), 2));
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.usbindx), 2));
    try std.testing.expectEqual(@as(u32, 0x12), device.read(at(test_regs.reg.usbleng), 2));
}

test "a SETUP latches VALID and CTRT and picks the control stage" {
    var device = pulledUp();
    device.setup(get_descriptor);
    var status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expect(status & usbfs.intsts0.valid != 0);
    try std.testing.expect(status & usbfs.intsts0.ctrt != 0);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.ctsq_read_data), status & usbfs.intsts0.ctsq_mask);
    device.setup(set_feature);
    status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.ctsq_no_data_status), status & usbfs.intsts0.ctsq_mask);
    device.setup(.{ 0x21, 0x20, 0, 0, 0, 0, 7, 0 });
    status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.ctsq_write_data), status & usbfs.intsts0.ctsq_mask);
}

test "clearing VALID keeps the stage; firmware cannot write the SETUP fields" {
    var device = pulledUp();
    device.setup(get_descriptor);
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.valid));
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, 0), status & usbfs.intsts0.valid);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.ctsq_read_data), status & usbfs.intsts0.ctsq_mask);
    device.write(at(test_regs.reg.usbreq), 2, 0);
    try std.testing.expectEqual(@as(u32, 0x0680), device.read(at(test_regs.reg.usbreq), 2));
    try std.testing.expectEqual(@as(u32, 1), device.refusals());
}

/// VBUS on, pull-up on, DVST cleared: the device sits in Default.
fn test_attached() usbfs.Device {
    var device = usbfs.Device{};
    device.connectVbus();
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu);
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.dvst | usbfs.intsts0.vbint));
    return device;
}

fn test_state(device: *usbfs.Device) u32 {
    return device.read(at(test_regs.reg.intsts0), 2) & usbfs.intsts0.dvsq_mask;
}

const set_address_5 = [8]u8{ 0x00, 0x05, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00 };

const set_configuration_1 = [8]u8{ 0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 };

const set_configuration_0 = [8]u8{ 0x00, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };

test "SET_ADDRESS is answered by the SIE: USBADDR, Address state, DVST, no VALID" {
    var device = test_attached();
    device.setup(set_address_5);
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_address), status & usbfs.intsts0.dvsq_mask);
    try std.testing.expect(status & usbfs.intsts0.dvst != 0);
    try std.testing.expectEqual(@as(u32, 0), status & (usbfs.intsts0.valid | usbfs.intsts0.ctrt));
    try std.testing.expectEqual(@as(u32, 5), device.read(at(test_regs.reg.usbaddr), 2));
}

test "SET_CONFIGURATION reaches the driver and moves Address to Configured and back" {
    var device = test_attached();
    device.setup(set_address_5);
    device.setup(set_configuration_1);
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_configured), status & usbfs.intsts0.dvsq_mask);
    try std.testing.expect(status & usbfs.intsts0.valid != 0);
    device.setup(set_configuration_0);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_address), test_state(&device));
}

test "SET_CONFIGURATION before an address leaves the device in Default" {
    var device = test_attached();
    device.setup(set_configuration_1);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_default), test_state(&device));
}

test "rewriting SYSCFG while attached keeps the address" {
    var device = test_attached();
    device.setup(set_address_5);
    device.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.dvsq_address), test_state(&device));
}

test "CCPL ends the status stage: CTSQ idle, CTRT, CCPL reads back 0" {
    var device = test_attached();
    device.setup(.{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 });
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.ctrt | usbfs.intsts0.valid));
    device.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl | test_regs.dcpctr.pid_buf);
    const status = device.read(at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, usbfs.intsts0.ctsq_idle), status & usbfs.intsts0.ctsq_mask);
    try std.testing.expect(status & usbfs.intsts0.ctrt != 0);
    const t_pipe = device.read(at(test_regs.reg.dcpctr), 2);
    try std.testing.expectEqual(@as(u32, 0), t_pipe & test_regs.dcpctr.ccpl);
    try std.testing.expectEqual(@as(u32, test_regs.dcpctr.pid_buf), t_pipe & test_regs.dcpctr.pid_mask);
    try std.testing.expect(t_pipe & test_regs.dcpctr.bsts != 0);
}

test "CCPL with no transfer in flight latches nothing" {
    var device = test_attached();
    device.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl);
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.intsts0), 2) & usbfs.intsts0.ctrt);
}

test "the status token after a read's data stage moves CTSQ to read status" {
    var device = usbfs.Device{};
    device.setup(.{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 });
    device.write(at(test_regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.ctrt));
    device.statusStage();
    const status = device.interruptStatus();
    try std.testing.expectEqual(usbfs.intsts0.ctsq_read_status, status & usbfs.intsts0.ctsq_mask);
    try std.testing.expect(status & usbfs.intsts0.ctrt != 0);
    device.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl);
    try std.testing.expectEqual(usbfs.intsts0.ctsq_idle, device.interruptStatus() & usbfs.intsts0.ctsq_mask);
}

test "the status token after a write's data stage moves CTSQ to write status" {
    var device = usbfs.Device{};
    device.setup(.{ 0x21, 0x20, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00 });
    device.statusStage();
    try std.testing.expectEqual(usbfs.intsts0.ctsq_write_status, device.interruptStatus() & usbfs.intsts0.ctsq_mask);
}

test "a status token with no data stage in flight changes nothing" {
    var device = usbfs.Device{};
    device.statusStage();
    try std.testing.expectEqual(usbfs.intsts0.ctsq_idle, device.interruptStatus() & usbfs.intsts0.ctsq_mask);
    try std.testing.expect(device.interruptStatus() & usbfs.intsts0.ctrt == 0);
}

test "a SETUP sets the DCP PID back to NAK, clearing a STALL" {
    var device = usbfs.Device{};
    device.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.pid_stall);
    device.setup(.{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 });
    try std.testing.expectEqual(@as(u32, 0), device.read(at(test_regs.reg.dcpctr), 2) & test_regs.dcpctr.pid_mask);
}

test "a zero-length IN SETUP enters no-data status stage directly" {
    var device = usbfs.Device{};
    device.setup(.{ 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 });
    try std.testing.expectEqual(
        usbfs.intsts0.ctsq_no_data_status,
        device.interruptStatus() & usbfs.intsts0.ctsq_mask,
    );
}

test {
    _ = bulk;
    _ = dcp;
    _ = host;
    _ = pipe;
    _ = regs;
}

test "USBFS with DCFM=1 operates as Full-Speed Host: VBUSEN, ATTCH/DTCH, reset/UACT, SETUP, bulk, DREQE" {
    const MockPeer = struct {
        resets: u32 = 0,
        last_setup: [8]u8 = @splat(0),
        ctrl_reply: []const u8 = &.{ 18, 1, 0x00, 0x02, 0, 0, 0, 64 },
        ctrl_sent: bool = false,
        bulk_buf: [64]u8 = @splat(0),
        bulk_len: usize = 0,

        fn far(self: *@This()) usbhs_far.Far {
            return .{ .context = self, .vtable = &vtable };
        }
        const vtable: usbhs_far.Far.VTable = .{
            .setupFn = onSetup,
            .statusStageFn = onStatus,
            .answerFn = onAnswer,
            .takeInFn = onTakeIn,
            .bulkInFn = onBulkIn,
            .bulkOutFn = onBulkOut,
            .busResetFn = onReset,
        };
        fn cast(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn onSetup(ctx: *anyopaque, pkt: [8]u8) void {
            const self = cast(ctx);
            self.last_setup = pkt;
            self.ctrl_sent = false;
        }
        fn onStatus(_: *anyopaque) void {}
        fn onAnswer(_: *anyopaque) usbhs_far.Answer {
            return .ack;
        }
        fn onTakeIn(ctx: *anyopaque, into: []u8) ?u16 {
            const self = cast(ctx);
            if (self.ctrl_sent) return null;
            self.ctrl_sent = true;
            const n = @min(self.ctrl_reply.len, into.len);
            @memcpy(into[0..n], self.ctrl_reply[0..n]);
            return @intCast(n);
        }
        fn onBulkOut(ctx: *anyopaque, _: u4, bytes: []const u8) bool {
            const self = cast(ctx);
            const n = @min(bytes.len, self.bulk_buf.len);
            @memcpy(self.bulk_buf[0..n], bytes[0..n]);
            self.bulk_len = n;
            return true;
        }
        fn onBulkIn(ctx: *anyopaque, _: u4, into: []u8) ?u16 {
            const self = cast(ctx);
            if (self.bulk_len == 0) return null;
            const n = @min(self.bulk_len, into.len);
            @memcpy(into[0..n], self.bulk_buf[0..n]);
            self.bulk_len = 0;
            return @intCast(n);
        }
        fn onReset(ctx: *anyopaque) void {
            cast(ctx).resets += 1;
        }
    };

    var peer: MockPeer = .{};
    var fs = usbfs.Device{};
    fs.attachHostDevice(peer.far());

    // Bring up USBFS in Host mode (DCFM=1, SCKE=1, DRPD=1, USBE=1)
    fs.write(at(test_regs.reg.syscfg), 2, test_regs.syscfg.scke | test_regs.syscfg.dcfm | test_regs.syscfg.drpd | test_regs.syscfg.usbe);
    try std.testing.expect(fs.isHostMode());
    try std.testing.expectEqual(@as(u32, 0), fs.read(at(test_regs.reg.syssts0), 2));
    try std.testing.expectEqual(@as(u32, 0), fs.read(at(test_regs.reg.intsts1), 2) & test_regs.int1.attch);

    // Enable INTENB1 ATTCH/DTCH/SACK/SIGN and close VBUSEN -> J-state + ATTCH latched + IRQ asserted.
    fs.write(at(test_regs.reg.intenb1), 2, test_regs.int1.attch | test_regs.int1.dtch | test_regs.int1.sack | test_regs.int1.sign);
    fs.write(at(test_regs.reg.dvstctr0), 2, test_regs.port.vbusen);
    try std.testing.expectEqual(@as(u32, test_regs.port.lnst_j), fs.read(at(test_regs.reg.syssts0), 2));
    try std.testing.expect(fs.read(at(test_regs.reg.intsts1), 2) & test_regs.int1.attch != 0);
    try std.testing.expect(fs.interruptLine());
    fs.write(at(test_regs.reg.intsts1), 2, ~@as(u32, test_regs.int1.attch));
    try std.testing.expect(!fs.interruptLine());

    // SUREQ before bus reset -> SIGN error!
    fs.write(at(test_regs.reg.usbreq), 2, 0x0680);
    fs.write(at(test_regs.reg.usbval), 2, 0x0100);
    fs.write(at(test_regs.reg.usbindx), 2, 0);
    fs.write(at(test_regs.reg.usbleng), 2, 8);
    fs.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.sureq);
    try std.testing.expect(fs.read(at(test_regs.reg.intsts1), 2) & test_regs.int1.sign != 0);
    fs.write(at(test_regs.reg.intsts1), 2, ~@as(u32, test_regs.int1.sign));

    // Port reset + UACT -> RHST settles at Full-Speed (never HS) and delivers busReset to peer.
    fs.write(at(test_regs.reg.dvstctr0), 2, test_regs.port.vbusen | test_regs.port.usbrst);
    fs.write(at(test_regs.reg.dvstctr0), 2, test_regs.port.vbusen | test_regs.port.uact_hw);
    try std.testing.expectEqual(@as(u32, 1), peer.resets);
    const dvst = fs.read(at(test_regs.reg.dvstctr0), 2);
    try std.testing.expectEqual(@as(u32, test_regs.port.rhst_full), dvst & test_regs.port.rhst_mask);
    try std.testing.expect(dvst & test_regs.port.uact_hw != 0);

    // Host SETUP GET_DESCRIPTOR -> SACK + BRDY + CFIFO read
    fs.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.sureq);
    try std.testing.expect(fs.read(at(test_regs.reg.intsts1), 2) & test_regs.int1.sack != 0);
    fs.write(at(test_regs.reg.intsts1), 2, ~@as(u32, test_regs.int1.sack));
    try std.testing.expect(fs.read(at(test_regs.reg.brdysts), 2) & test_regs.status.dcp != 0);
    fs.write(at(test_regs.reg.cfifosel), 2, 0);
    try std.testing.expectEqual(@as(u32, 0x0200_0112), fs.read(at(test_regs.reg.cfifo), 4));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), fs.read(at(test_regs.reg.cfifo), 4));
    fs.write(at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl);

    // Bulk OUT on PIPE1 via D0FIFO with DREQE (4-byte maxp auto-commits!) and Bulk IN on PIPE2 via D1FIFO with DREQE
    fs.write(at(test_regs.reg.pipesel), 2, 1);
    fs.write(at(test_regs.reg.pipecfg), 2, test_regs.pipe.dir_transmit | 2);
    fs.write(at(test_regs.reg.pipemaxp), 2, 4);
    fs.write(at(test_regs.reg.pipectr), 2, test_regs.pipe.pid_buf);
    fs.write(at(test_regs.reg.pipesel), 2, 2);
    fs.write(at(test_regs.reg.pipecfg), 2, 1);
    fs.write(at(test_regs.reg.pipemaxp), 2, 64);
    fs.write(at(test_regs.reg.pipectr + 2), 2, test_regs.pipe.pid_buf);
    fs.write(at(test_regs.reg.pipesel), 2, 0);

    fs.write(at(test_regs.reg.d0fifosel), 2, (test_regs.dfifo.mbw_32 << test_regs.dfifo.mbw_shift) | test_regs.dfifo.dreqe | 1);
    try std.testing.expect(fs.dmaRequestActive(0));
    fs.write(at(test_regs.reg.d0fifo), 4, 0x3433_3231);
    try std.testing.expectEqualSlices(u8, "1234", peer.bulk_buf[0..peer.bulk_len]);

    fs.write(at(test_regs.reg.d1fifosel), 2, (test_regs.dfifo.mbw_32 << test_regs.dfifo.mbw_shift) | test_regs.dfifo.dreqe | test_regs.dfifo.dclrm | 2);
    fs.pumpHost();
    try std.testing.expect(fs.dmaRequestActive(1));
    try std.testing.expectEqual(@as(u32, 0x3433_3231), fs.read(at(test_regs.reg.d1fifo), 4));
    try std.testing.expect(!fs.dmaRequestActive(1));

    // Detach device -> DTCH latched, UACT and RHST cleared.
    fs.detachHostDevice();
    try std.testing.expect(fs.read(at(test_regs.reg.intsts1), 2) & test_regs.int1.dtch != 0);
    try std.testing.expectEqual(@as(u32, 0), fs.read(at(test_regs.reg.syssts0), 2));
    try std.testing.expectEqual(@as(u32, 0), fs.read(at(test_regs.reg.dvstctr0), 2) & (test_regs.port.rhst_mask | test_regs.port.uact_hw));
}

test "USBFS Device mode supports D0FIFO and D1FIFO with DREQE DMA handshake" {
    var device = pulledUp();
    // Open PIPE1 as bulk OUT (ep 2, 64B) and PIPE2 as bulk IN (ep 1, 4B)
    device.write(at(test_regs.reg.pipesel), 2, 1);
    device.write(at(test_regs.reg.pipecfg), 2, test_regs.pipe.type_bulk | 2);
    device.write(at(test_regs.reg.pipemaxp), 2, 64);
    device.write(at(test_regs.reg.pipesel), 2, 2);
    device.write(at(test_regs.reg.pipecfg), 2, test_regs.pipe.type_bulk | test_regs.pipe.dir_transmit | 1);
    device.write(at(test_regs.reg.pipemaxp), 2, 4);
    device.write(at(test_regs.reg.pipesel), 2, 0);

    // D0FIFO aimed at OUT PIPE1 with DREQE + DCLRM
    device.write(
        at(test_regs.reg.d0fifosel),
        2,
        (test_regs.dfifo.mbw_16 << test_regs.dfifo.mbw_shift) | test_regs.dfifo.dreqe | test_regs.dfifo.dclrm | 1,
    );
    try std.testing.expect(!device.dmaRequestActive(0));
    try std.testing.expect(device.endpoints.hostOut(&device.pipes, 1, "OK"));
    try std.testing.expect(device.dmaRequestActive(0));
    try std.testing.expectEqual(@as(u32, 0x4B4F), device.read(at(test_regs.reg.d0fifo), 2));
    try std.testing.expect(!device.dmaRequestActive(0));

    // D1FIFO aimed at IN PIPE2 with DREQE: 4-byte write reaches PIPEMAXP and auto-commits
    device.write(
        at(test_regs.reg.d1fifosel),
        2,
        (test_regs.dfifo.mbw_32 << test_regs.dfifo.mbw_shift) | test_regs.dfifo.dreqe | 2,
    );
    try std.testing.expect(device.dmaRequestActive(1));
    device.write(at(test_regs.reg.d1fifo), 4, 0x3938_3736);
    try std.testing.expect(!device.dmaRequestActive(1));
    var rx: [16]u8 = undefined;
    const len = device.endpoints.hostTake(2, &rx) orelse return error.NothingSent;
    try std.testing.expectEqualSlices(u8, "6789", rx[0..len]);
    try std.testing.expect(device.dmaRequestActive(1));
}
