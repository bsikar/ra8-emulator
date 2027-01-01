//! The USBHS controller in host role: the window at 0x40351000, the register
//! file behind it, and the bring-up the firmware's polled host driver walks.
//!
//! What is here is the window: which offsets are real registers, which answer
//! from a machine rather than the shadow, and which a store cannot reach at
//! all. The machines themselves live beside it: the power and port side in
//! phy.zig, the pipe table in pipe.zig, and the control transfer
//! (CFIFO staging, SETUP, the device on the far end) in xfer.zig, with
//! the two data ports a bulk driver actually moves payload through in
//! dfifo.zig, and the embedded PHY's own PLL in pll.zig.
//!
//! PLLSTA and PHYSET sit in reserved gaps of the shared device-mode struct,
//! at 0x006 and 0x03E, and LPSTS past it at 0x102. All three are reachable
//! with SYSCFG.USBE still clear, because the driver brings the PHY up before
//! it sets USBE.
const std = @import("std");

pub const dfifo = @import("dfifo.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");
const usbhs_phy = @import("phy.zig");

pub const phy = usbhs_phy;
pub const pipe = @import("pipe.zig");
const usbhs_pll = @import("pll.zig");

pub const pll = usbhs_pll;
const usbhs_xfer = @import("xfer/xfer.zig");

pub const xfer = usbhs_xfer;
pub const far = @import("far.zig");
pub const fifo = @import("fifo.zig");
pub const function = @import("function.zig");
pub const int = @import("int.zig");
pub const setup = @import("setup.zig");

pub const Host = struct {
    base: u32 = regs.window.base,
    phy: usbhs_phy.Phy = .{},
    pll: usbhs_pll.Pll = .{},
    pipes: pipe.Table = .{},
    xfer: usbhs_xfer.Transfer = .{},
    /// The 16-bit register shadow, for everything the model does not own.
    shadow: [regs.window.words]u16 = @splat(0),

    /// Accesses refused, each for its own reason.
    misaligned: u32 = 0,
    off: u32 = 0,
    read_only: u32 = 0,

    /// Say something is on the far end of the cable, the way plugging one in
    /// would.
    pub fn attachDevice(self: *Host) void {
        self.phy.attached = true;
    }

    fn word(offset: u32) u32 {
        return offset / regs.window.word;
    }

    /// Every register in this window is 16 bits on a 16-bit boundary. dev
    /// masked the low bit off and answered anyway, so a byte access at an odd
    /// address read a whole neighbouring register and a store at one landed
    /// on it.
    fn aligned(self: *Host, offset: u32) bool {
        if (offset % regs.window.word == 0 and offset < regs.window.span) return true;
        self.misaligned += 1;
        return false;
    }

    /// Reachable with the module off: SYSCFG itself (or it could never be
    /// turned on) and the PHY page, which is per-window state the device role
    /// shares.
    fn alwaysOn(offset: u32) bool {
        return offset == regs.reg.syscfg or offset >= regs.reg.phy_page or
            offset == regs.reg.pllsta or offset == regs.reg.physet;
    }

    pub fn read(self: *Host, address: u32, width: u3) u32 {
        const offset = address -% self.base;
        if (!isAnyFifoData(offset) and !self.aligned(offset)) return 0;
        if (offset == regs.reg.pllsta) return self.pll.status(self.phy.clocked());
        if (!alwaysOn(offset) and !self.phy.powered()) {
            self.off += 1;
            return 0;
        }
        if (isFifoPort(offset)) return self.xfer.port.readData(width);
        if (dfifo.portOf(offset)) |which| return self.readDataPort(which, offset, width);
        return switch (offset) {
            regs.reg.syscfg => self.phy.syscfg,
            regs.reg.physet => self.pll.physet,
            regs.reg.lpsts => self.pll.lpsts,
            regs.reg.syssts0 => self.phy.lineState(),
            regs.reg.dvstctr0 => self.phy.portStatus(),
            regs.reg.pipesel => self.pipes.selected,
            regs.reg.pipecfg => self.pipes.config(),
            regs.reg.pipemaxp => self.pipes.maxPacket(),
            regs.reg.cfifosel => self.xfer.port.sel,
            regs.reg.cfifoctr => self.xfer.port.status(),
            regs.reg.brdysts => self.xfer.readyStatus(&self.pipes),
            regs.reg.bempsts => self.xfer.emptyStatus(&self.pipes),
            regs.reg.intsts0 => self.xfer.interruptStatus(&self.pipes),
            regs.reg.intsts1 => self.xfer.intsts1,
            regs.reg.dcpctr => self.xfer.dcpctr,
            regs.reg.usbreq => self.xfer.usbreq,
            regs.reg.usbval => self.xfer.usbval,
            regs.reg.usbindx => self.xfer.usbindx,
            regs.reg.usbleng => self.xfer.usbleng,
            else => if (regs.isPipeCtr(offset))
                self.pipes.control(regs.pipeCtrIndex(offset))
            else
                self.shadow[word(offset)],
        };
    }

    pub fn write(self: *Host, address: u32, width: u3, value: u32) void {
        const offset = address -% self.base;
        if (!isAnyFifoData(offset) and !self.aligned(offset)) return;
        const v: u16 = @truncate(value);
        if (isFifoPort(offset)) {
            if (!self.phy.powered()) {
                self.off += 1;
                return;
            }
            self.xfer.port.writeData(value, width, self.selectedMaxPacket());
            return;
        }
        if (offset == regs.reg.syscfg) {
            self.phy.setSyscfg(v);
            self.pll.clockChanged(self.phy.clocked());
            return;
        }
        if (!alwaysOn(offset) and !self.phy.powered()) {
            self.off += 1;
            return;
        }
        if (dfifo.portOf(offset)) |which| {
            self.writeDataPort(which, offset, width, value, v);
            return;
        }
        switch (offset) {
            // What the port found is the port's to report, not the driver's
            // to set. dev let both land in the shadow and read back.
            regs.reg.syssts0, regs.reg.pllsta => {
                self.read_only += 1;
                self.phy.refuseStatus();
            },
            regs.reg.physet => self.pll.setPhyset(v, self.phy.clocked()),
            regs.reg.lpsts => self.pll.setLpsts(v, self.phy.clocked()),
            regs.reg.dvstctr0 => self.setPort(v),
            regs.reg.cfifosel => self.xfer.port.select(v),
            regs.reg.cfifoctr => self.fifoControl(v),
            regs.reg.dcpctr => self.controlPipe(v),
            regs.reg.brdysts => self.xfer.clearReady(v),
            regs.reg.bempsts => self.xfer.clearEmpty(v),
            regs.reg.intsts1 => self.xfer.intsts1 &= v,
            regs.reg.usbreq => self.xfer.usbreq = v,
            regs.reg.usbval => self.xfer.usbval = v,
            regs.reg.usbindx => self.xfer.usbindx = v,
            regs.reg.usbleng => self.xfer.usbleng = v,
            regs.reg.pipesel => self.pipes.select(v),
            regs.reg.pipecfg => _ = self.pipes.configure(v),
            regs.reg.pipemaxp => _ = self.pipes.setMaxPacket(v),
            // W0C: a status bit clears by writing zero to it.
            regs.reg.intsts0 => self.xfer.clearInterrupt(v),
            regs.reg.nrdysts => self.shadow[word(offset)] &= v,
            else => {
                if (regs.isPipeCtr(offset)) {
                    const index = regs.pipeCtrIndex(offset);
                    if (self.pipes.setControl(index, v)) self.xfer.pipeArmed(index, &self.pipes);
                    return;
                }
                self.shadow[word(offset)] = v;
            },
        }
    }

    /// The CFIFO data port: the four bytes from CFIFO up. On the
    /// little-endian HS part a narrowed tail goes to the aliases, the
    /// halfword to CFIFOH (+2) and the last byte to CFIFOHH (+3), which is
    /// where the HAL and FSP put them. +3 is odd, so it is let through ahead
    /// of the alignment check that guards every other register.
    fn isFifoPort(offset: u32) bool {
        return offset >= regs.reg.cfifo and offset < regs.reg.cfifo + 2 * regs.window.word;
    }

    fn isAnyFifoData(offset: u32) bool {
        return isFifoPort(offset) or dfifo.isData(offset);
    }

    /// A read of one of the two data ports: its data register answers from
    /// the pipe's staging, its selector reads back, and its control register
    /// reports what the staging really holds.
    fn readDataPort(self: *Host, which: u32, offset: u32, width: u3) u32 {
        if (dfifo.isData(offset)) return self.xfer.readData(which, width, &self.pipes);
        if (dfifo.isControl(offset)) return self.xfer.dataStatus(which, &self.pipes);
        return self.xfer.data.ports[which].sel;
    }

    fn writeDataPort(self: *Host, which: u32, offset: u32, width: u3, value: u32, v: u16) void {
        if (dfifo.isData(offset)) {
            self.xfer.writeData(which, width, value, &self.pipes);
            return;
        }
        if (dfifo.isControl(offset)) {
            self.xfer.dataControl(which, v, &self.pipes);
            return;
        }
        self.xfer.selectData(which, v);
    }

    /// What the pipe the FIFO port is aimed at may carry. The control pipe
    /// takes a descriptor-sized packet; a bulk pipe takes what the host
    /// programmed into PIPEMAXP.
    fn selectedMaxPacket(self: *Host) u16 {
        const index = self.xfer.port.pipe() orelse return 0;
        if (index == 0) return regs.staging.reply_cap;
        return self.pipes.pipes[index].maxp;
    }

    /// DVSTCTR0. A reset released on the port puts the device back in
    /// Default, the way unplugging and replugging it would.
    fn setPort(self: *Host, value: u16) void {
        const before = self.phy.resets;
        _ = self.phy.setPort(value);
        if (self.phy.resets != before) self.xfer.busReset();
    }

    /// CFIFOCTR: BCLR throws the aimed-at buffer away, BVAL hands a staged
    /// OUT packet to the device.
    fn fifoControl(self: *Host, value: u16) void {
        if (value & regs.fifo.bclr != 0) self.xfer.port.clear();
        if (value & regs.fifo.bval != 0) self.xfer.commit(&self.pipes);
    }

    /// DCPCTR: SUREQ sends the staged SETUP, CCPL closes the transfer. SUREQ
    /// self-clears once the token is away and is never latched.
    ///
    /// The host's own bits land BEFORE the transaction runs, because the
    /// transaction reports its outcome in this same register: a refused
    /// request parks PID at STALL, and the store that launched it carried
    /// PID=BUF. Storing afterwards would hand the driver back its own write
    /// and lose the answer it is about to spin on.
    fn controlPipe(self: *Host, value: u16) void {
        const ccpl_was_set = self.xfer.dcpctr & regs.dcpctr.ccpl != 0;
        self.xfer.dcpctr = value & ~(regs.dcpctr.sureq | regs.dcpctr.sureqclr);
        if (value & regs.dcpctr.sureq != 0) self.xfer.launch(self.live());
        if (value & regs.dcpctr.ccpl != 0 and !ccpl_was_set) self.xfer.complete();
    }

    /// There is something on the bus that has been through a port reset.
    fn live(self: *const Host) bool {
        return self.phy.attached and self.phy.speed != .none and self.phy.host();
    }

    pub fn refusals(self: *const Host) u32 {
        return self.misaligned + self.off + self.read_only +
            self.phy.refusals() + self.pipes.refusals() + self.xfer.refusals();
    }

    pub fn quiet(self: *const Host) bool {
        return self.phy.quiet() and self.pll.quiet() and self.pipes.quiet() and
            self.xfer.quiet() and self.refusals() == 0;
    }

    pub fn block(self: *Host) periph.Block {
        return .{
            .name = "USBHS-host",
            .base = self.base,
            .size = regs.window.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Host = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Host = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const usbhs = @This();

fn at(offset: u32) u32 {
    return regs.window.base + offset;
}

/// The host bring-up internal_host_hs_bringup writes: powered, host role,
/// and the single-ended receiver on, then the jack's VBUS switch closed.
fn broughtUp() usbhs.Host {
    var host = usbhs.Host{};
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.scke |
        regs.syscfg.dcfm | regs.syscfg.cnen);
    bringUpPhy(&host);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen);
    return host;
}

/// The PHY sequence ra8_usb_core walks: release the analog block, release
/// the PLL, then start the PHY clock.
fn bringUpPhy(host: *usbhs.Host) void {
    host.write(at(regs.reg.physet), 2, regs.physet.clksel_24);
    host.write(at(regs.reg.lpsts), 2, regs.lpsts.suspendm);
}

test "the window is the controller's own" {
    var host = usbhs.Host{};
    const block = host.block();
    try std.testing.expectEqual(regs.window.base, block.base);
    try std.testing.expectEqual(regs.window.span, block.size);
    try std.testing.expect(block.covers(at(regs.reg.pllsta)));
    try std.testing.expect(!block.covers(regs.window.base + regs.window.span));
}

test "SYSCFG answers with the module off, or it could never be turned on" {
    var host = usbhs.Host{};
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe);
    try std.testing.expectEqual(@as(u32, regs.syscfg.usbe), host.read(at(regs.reg.syscfg), 2));
    try std.testing.expectEqual(@as(u32, 0), host.off);
}

test "a register read with the module off answers nothing and is counted" {
    var host = usbhs.Host{};
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.usbaddr), 2));
    host.write(at(regs.reg.usbaddr), 2, 3);
    try std.testing.expectEqual(@as(u32, 2), host.off);
}

test "an odd offset is refused rather than rounded down onto a register" {
    var host = broughtUp();
    host.write(at(regs.reg.usbaddr), 1, 0x7F);
    host.write(at(regs.reg.usbaddr) + 1, 1, 0x55);
    try std.testing.expectEqual(@as(u32, 0x7F), host.read(at(regs.reg.usbaddr), 2));
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.usbaddr) + 1, 1));
    try std.testing.expectEqual(@as(u32, 2), host.misaligned);
}

test "the PLL answers with USBE still clear, which is when the driver asks" {
    var host = usbhs.Host{};
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.pllsta), 2));
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.scke);
    bringUpPhy(&host);
    try std.testing.expectEqual(@as(u32, regs.pllsta.plllock), host.read(at(regs.reg.pllsta), 2));
    try std.testing.expectEqual(@as(u32, 0), host.off);
    try std.testing.expect(!host.phy.powered());
}

test "PHYSET and PLLSTA are reachable with the module off" {
    var host = usbhs.Host{};
    host.write(at(regs.reg.physet), 2, regs.physet.clksel_24);
    try std.testing.expectEqual(@as(u32, regs.physet.clksel_24), host.read(at(regs.reg.physet), 2));
    try std.testing.expectEqual(@as(u32, 0), host.off);
}

test "the PLL status is not the driver's to set" {
    var host = broughtUp();
    host.write(at(regs.reg.pllsta), 2, 0);
    try std.testing.expectEqual(@as(u32, regs.pllsta.plllock), host.read(at(regs.reg.pllsta), 2));
    try std.testing.expectEqual(@as(u32, 1), host.read_only);
}

test "a store into SYSSTS0 does not invent an attached device" {
    var host = broughtUp();
    host.write(at(regs.reg.syssts0), 2, regs.port.lnst_j);
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.syssts0), 2));
    try std.testing.expectEqual(@as(u32, 1), host.read_only);
    host.attachDevice();
    try std.testing.expectEqual(@as(u32, regs.port.lnst_j), host.read(at(regs.reg.syssts0), 2));
}

test "RHST reports what the reset settled on" {
    var host = broughtUp();
    host.attachDevice();
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.usbrst);
    try std.testing.expectEqual(
        @as(u32, 0),
        host.read(at(regs.reg.dvstctr0), 2) & regs.port.rhst_mask,
    );
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.uact);
    try std.testing.expectEqual(
        @as(u32, regs.port.rhst_high),
        host.read(at(regs.reg.dvstctr0), 2) & regs.port.rhst_mask,
    );
    try std.testing.expectEqual(@as(u32, 1), host.phy.resets);
}

test "a port write in device role moves nothing" {
    var host = usbhs.Host{};
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.scke);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.usbrst);
    try std.testing.expectEqual(@as(u32, 1), host.phy.not_host);
}

test "the PIPESEL window reaches the pipe it names" {
    var host = broughtUp();
    host.write(at(regs.reg.pipesel), 2, 2);
    host.write(at(regs.reg.pipecfg), 2, regs.pipe.dir_transmit | 1);
    host.write(at(regs.reg.pipemaxp), 2, 512);
    try std.testing.expectEqual(@as(u32, 2), host.read(at(regs.reg.pipesel), 2));
    try std.testing.expectEqual(@as(u32, regs.pipe.dir_transmit | 1), host.read(at(regs.reg.pipecfg), 2));
    try std.testing.expectEqual(@as(u32, 512), host.read(at(regs.reg.pipemaxp), 2));
}

test "a config for a pipe that does not exist does not reach the control pipe" {
    var host = broughtUp();
    host.write(at(regs.reg.pipesel), 2, regs.pipe.count + 1);
    host.write(at(regs.reg.pipecfg), 2, 9);
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.pipecfg), 2));
    try std.testing.expectEqual(@as(u8, 0), host.pipes.pipes[0].endpoint);
    try std.testing.expectEqual(@as(u32, 1), host.pipes.bad_pipe);
}

test "PIPECTR slots address PIPE1 upwards" {
    var host = broughtUp();
    const slot = at(regs.reg.pipectr + regs.window.word * 2);
    host.write(slot, 2, regs.pipe.pid_buf);
    try std.testing.expectEqual(@as(u32, regs.pipe.pid_buf), host.read(slot, 2));
    try std.testing.expect(host.pipes.pipes[3].armed());
    try std.testing.expect(!host.pipes.pipes[0].armed());
}

test "an interrupt status bit clears by writing zero to it" {
    var host = broughtUp();
    host.write(at(regs.reg.nrdysts), 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.nrdysts), 2));
    host.shadow[regs.reg.nrdysts / regs.window.word] = 0x0003;
    host.write(at(regs.reg.nrdysts), 2, 0x0002);
    try std.testing.expectEqual(@as(u32, 0x0002), host.read(at(regs.reg.nrdysts), 2));
}

test "a ready flag the transfer raised clears by writing zero to it" {
    var host = broughtUp();
    host.xfer.brdy = 0x0003;
    host.write(at(regs.reg.brdysts), 2, 0x0002);
    try std.testing.expectEqual(@as(u16, 0x0002), host.xfer.brdy);
    host.xfer.bemp = 0x0005;
    host.write(at(regs.reg.bempsts), 2, 0x0004);
    try std.testing.expectEqual(@as(u32, 0x0004), host.read(at(regs.reg.bempsts), 2));
}

test "a register the model does not own remembers what was written" {
    var host = broughtUp();
    host.write(at(regs.reg.buswait), 2, 0x000F);
    try std.testing.expectEqual(@as(u32, 0x000F), host.read(at(regs.reg.buswait), 2));
}

test "the SETUP staging registers read back what the host programmed" {
    var host = broughtUp();
    host.write(at(regs.reg.usbreq), 2, 0x0680);
    host.write(at(regs.reg.usbleng), 2, 18);
    try std.testing.expectEqual(@as(u32, 0x0680), host.read(at(regs.reg.usbreq), 2));
    try std.testing.expectEqual(@as(u32, 18), host.read(at(regs.reg.usbleng), 2));
}

test "the PHY page answers with the module off" {
    var host = usbhs.Host{};
    host.write(at(regs.reg.phy_page + 2), 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0x0001), host.read(at(regs.reg.phy_page + 2), 2));
    try std.testing.expectEqual(@as(u32, 0), host.off);
}

test "an untouched controller is quiet, a refusal ends that" {
    var host = usbhs.Host{};
    try std.testing.expect(host.quiet());
    _ = host.read(at(regs.reg.usbaddr) + 1, 1);
    try std.testing.expect(!host.quiet());
    try std.testing.expectEqual(@as(u32, 1), host.refusals());
}

test "the block routes through the same paths as the model" {
    var host = usbhs.Host{};
    const block = host.block();
    block.writeFn(block.context, at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.scke);
    block.writeFn(block.context, at(regs.reg.physet), 2, regs.physet.clksel_24);
    block.writeFn(block.context, at(regs.reg.lpsts), 2, regs.lpsts.suspendm);
    try std.testing.expectEqual(
        @as(u32, regs.pllsta.plllock),
        block.readFn(block.context, at(regs.reg.pllsta), 2),
    );
}

test "a host that never closed VBUSEN reads SE0 through the window" {
    var host = usbhs.Host{};
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.scke |
        regs.syscfg.dcfm | regs.syscfg.cnen);
    host.attachDevice();
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.syssts0), 2));
    try std.testing.expectEqual(@as(u32, 1), host.phy.blind);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen);
    try std.testing.expectEqual(@as(u32, regs.port.lnst_j), host.read(at(regs.reg.syssts0), 2));
    try std.testing.expectEqual(@as(u32, 1), host.phy.blind);
}

test "a host that never enabled the receiver reads SE0 through the window" {
    var host = usbhs.Host{};
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.scke | regs.syscfg.dcfm);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen);
    host.attachDevice();
    try std.testing.expectEqual(@as(u32, 0), host.read(at(regs.reg.syssts0), 2));
    try std.testing.expectEqual(@as(u32, 1), host.phy.blind);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.usbrst);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.uact);
    try std.testing.expectEqual(
        @as(u32, 0),
        host.read(at(regs.reg.dvstctr0), 2) & regs.port.rhst_mask,
    );
}

test "the PLL locks for a driver that never writes SCKE, as the HS driver does" {
    var host = usbhs.Host{};
    bringUpPhy(&host);
    try std.testing.expectEqual(@as(u32, regs.pllsta.plllock), host.read(at(regs.reg.pllsta), 2));
    try std.testing.expectEqual(@as(u32, 1), host.pll.locks);
}

test {
    _ = dfifo;
    _ = fifo;
    _ = int;
    _ = pipe;
    _ = setup;
    _ = usbhs_phy;
    _ = usbhs_pll;
    _ = usbhs_xfer;
}

test "a seven-byte packet lands whole through CFIFO, CFIFOH and CFIFOHH" {
    var host: Host = .{};
    liveHostForTailTest(&host);
    aimAtBulkForTailTest(&host);
    host.write(at(regs.reg.cfifo), 4, 0x4342_5355);
    host.write(at(regs.reg.cfifo + 2), 2, 0x0201);
    host.write(at(regs.reg.cfifo + 3), 1, 0x03);
    const staged = host.xfer.port.out[1].staged();
    try std.testing.expectEqualSlices(u8, &.{ 0x55, 0x53, 0x42, 0x43, 0x01, 0x02, 0x03 }, staged);
    try std.testing.expectEqual(@as(u32, 0), host.misaligned);
}

test "an odd address outside the FIFO port is still refused" {
    var host: Host = .{};
    liveHostForTailTest(&host);
    host.write(at(regs.reg.cfifosel + 1), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 1), host.misaligned);
}

fn liveHostForTailTest(host: *Host) void {
    host.attachDevice();
    host.write(at(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.scke |
        regs.syscfg.dcfm | regs.syscfg.cnen);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.usbrst);
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.uact);
}

fn aimAtBulkForTailTest(host: *Host) void {
    host.write(at(regs.reg.pipesel), 2, 1);
    host.write(at(regs.reg.pipecfg), 2, regs.pipe.dir_transmit | 2);
    host.write(at(regs.reg.pipemaxp), 2, 64);
    host.write(at(regs.reg.pipesel), 2, 0);
    host.write(at(regs.reg.cfifosel), 2, regs.fifo.isel | 1);
}

test "non-reset DVSTCTR0 writes do not trigger spurious transfer busReset" {
    var host = broughtUp();
    host.attachDevice();
    host.xfer.in_flight = true;
    host.xfer.brdy = regs.status.dcp;
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.uact);
    try std.testing.expect(host.xfer.in_flight);
    try std.testing.expectEqual(regs.status.dcp, host.xfer.brdy);
    // Asserting USBRST still waits for release before resetting transfer state.
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.usbrst);
    try std.testing.expect(host.xfer.in_flight);
    // Releasing USBRST triggers the bus reset.
    host.write(at(regs.reg.dvstctr0), 2, regs.port.vbusen);
    try std.testing.expect(!host.xfer.in_flight);
    try std.testing.expectEqual(@as(u16, 0), host.xfer.brdy);
}
