//! USBHS power, role, and port line-state gating (`pll.zig` owns PHYSET/LPSTS).
//!
//! Line-state reporting (SYSSTS0.LNST) and attach/reset require both role gates:
//! - Host mode: SYSCFG.CNEN (HUM Ch 37.2.1) and DVSTCTR0.VBUSEN.
//! - Device mode: SYSCFG.CNEN and SYSCFG.DPRPU (HUM Ch 37.3.3).
//!
//! Without the required bits, LNST reads SE0 (00b). USB-FS (no CNEN gate, HUM
//! Ch 36.2.1) is not branched separately here.
const std = @import("std");

const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

/// What the port settled on after a reset, which is what DVSTCTR0.RHST
/// reports and what a driver picks its packet sizes from.
pub const Speed = enum {
    none,
    full,
    high,

    fn rhst(self: Speed) u16 {
        return switch (self) {
            .none => 0,
            .full => regs.port.rhst_full,
            .high => regs.port.rhst_high,
        };
    }
};

/// The power machine: SYSCFG, the PLL, the line state and the reset edge.
pub const Phy = struct {
    syscfg: u16 = 0,
    dvstctr0: u16 = 0,
    /// Whether anything is on the far end of the modelled cable.
    attached: bool = false,
    /// The speed the last completed reset settled on; none until one runs.
    speed: Speed = .none,
    /// Port resets the host drove to completion.
    resets: u32 = 0,

    /// Accesses refused, each for its own reason.
    off: u32 = 0,
    not_host: u32 = 0,
    read_only: u32 = 0,
    /// Line-state reads answered SE0 with a device on the far end, because
    /// the receiver was off or the port was unpowered. Not a refusal: the
    /// read is honest, the firmware simply cannot see what is there.
    blind: u32 = 0,

    /// The module is on and clocked. Everything but SYSCFG itself is gated on
    /// this, or the firmware could never turn it on.
    pub fn powered(self: *const Phy) bool {
        return self.syscfg & regs.syscfg.usbe != 0 and self.clocked();
    }

    /// Just the module clock. The PHY PLL runs off this alone: the driver
    /// will not set USBE until it has seen the lock, so asking for USBE
    /// here would be asking for something that cannot happen yet. The HS
    /// instance has no SCKE (HUM Ch 37.2.1 p 2060, quoted in ra8_usb_core):
    /// its clock is MSTPB12 and USB60CLK, which the module-stop and clock
    /// models own. So nothing in SYSCFG gates it, and a driver that never
    /// writes bit 10 still gets a PLL once its PHYSET/LPSTS sequence lands.
    pub fn clocked(self: *const Phy) bool {
        _ = self;
        return true;
    }

    /// DCFM: this controller is driving the bus, not answering on it. A host
    /// register means nothing while the part is in device role.
    pub fn host(self: *const Phy) bool {
        return self.syscfg & regs.syscfg.dcfm != 0;
    }

    /// HSE: high-speed operation enable for chirp negotiation.
    pub fn hsEnabled(self: *const Phy) bool {
        return self.syscfg & regs.syscfg.hse != 0;
    }

    /// CNEN: the single-ended receiver that turns the differential pair into
    /// something the controller can read a line state off. Both roles.
    pub fn receiving(self: *const Phy) bool {
        return self.syscfg & regs.syscfg.cnen != 0;
    }

    /// DPRPU: the device's own pull-up on D+, which is what holds the line
    /// in J-state for the host to see. Device role only.
    fn pullingUp(self: *const Phy) bool {
        return self.syscfg & regs.syscfg.dprpu != 0;
    }

    /// VBUSEN: the jack's external VBUS switch. An unpowered device holds
    /// neither line up, so the pair reads SE0 whatever is plugged in.
    fn supplying(self: *const Phy) bool {
        return self.dvstctr0 & regs.port.vbusen != 0;
    }

    /// Whether the controller can observe the far end at all: the receiver
    /// in either role, plus the jack's switch as a host or its own pull-up
    /// as a device.
    fn sees(self: *const Phy) bool {
        if (!self.powered() or !self.receiving()) return false;
        return if (self.host()) self.supplying() else self.pullingUp();
    }

    /// The line state is the cable's to report, not the driver's to set, and
    /// only a port that is powered and listening reports one.
    pub fn lineState(self: *Phy) u16 {
        if (!self.sees()) {
            if (self.attached and self.powered()) self.blind +|= 1;
            return 0;
        }
        if (!self.attached) return 0;
        return regs.port.lnst_j;
    }

    pub fn portStatus(self: *const Phy) u16 {
        return (self.dvstctr0 & ~regs.port.rhst_mask) | self.speed.rhst();
    }

    pub fn setSyscfg(self: *Phy, value: u16) void {
        // Bit 10 is SCKE on USBFS and nothing here: a store to it is a no-op.
        self.syscfg = value & ~regs.syscfg.scke;
        if (!self.powered()) {
            self.speed = .none;
            self.dvstctr0 &= ~(regs.port.uact | regs.port.uact_hw);
        }
    }

    /// A reset ends when the host releases USBRST, and only then does the
    /// port know its speed. dev never watched the edge at all on this side.
    pub fn setPort(self: *Phy, value: u16) bool {
        if (!self.powered()) {
            self.off +|= 1;
            return false;
        }
        if (!self.host()) {
            self.not_host +|= 1;
            return false;
        }
        const was = self.dvstctr0 & regs.port.usbrst != 0;
        const now = value & regs.port.usbrst != 0;
        self.dvstctr0 = value;
        if (was and !now) self.finishReset();
        return true;
    }

    /// A reset settles on a speed only for a device the port could actually
    /// observe through it; chirping is line state like any other.
    fn finishReset(self: *Phy) void {
        self.resets +|= 1;
        self.speed = if (self.attached and self.sees()) .high else .none;
    }

    /// A status register a store cannot reach. SYSSTS0 is the line, RHST is
    /// what the reset found; dev let both be written and read back.
    pub fn refuseStatus(self: *Phy) void {
        self.read_only +|= 1;
    }

    pub fn quiet(self: *const Phy) bool {
        return self.resets == 0 and self.refusals() == 0 and self.blind == 0;
    }

    pub fn refusals(self: *const Phy) u32 {
        return self.off +| self.not_host +| self.read_only;
    }
};

const test_regs = chip_root.periph.usbhs.regs;

const usbhs_phy = chip_root.periph.usbhs.phy;

fn poweredHost() usbhs_phy.Phy {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm);
    return phy;
}

/// The bring-up the driver actually performs: powered, host role, receiver
/// on, and the jack's VBUS switch closed.
fn seeingHost() usbhs_phy.Phy {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm |
        test_regs.syscfg.cnen);
    _ = phy.setPort(test_regs.port.vbusen);
    return phy;
}

test "HS has no SCKE: the module clock is there from reset and USBE powers it" {
    var phy = usbhs_phy.Phy{};
    try std.testing.expect(phy.clocked());
    try std.testing.expect(!phy.powered());
    phy.setSyscfg(test_regs.syscfg.usbe);
    try std.testing.expect(phy.powered());
}

test "a store to bit 10 of the HS SYSCFG is dropped" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.scke);
    try std.testing.expectEqual(@as(u16, 0), phy.syscfg);
    try std.testing.expect(!phy.powered());
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm);
    try std.testing.expectEqual(test_regs.syscfg.usbe | test_regs.syscfg.dcfm, phy.syscfg);
}

test "the line reads idle until something is attached" {
    var phy = seeingHost();
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    phy.attached = true;
    try std.testing.expectEqual(test_regs.port.lnst_j, phy.lineState());
}

test "an unpowered controller reports no line state at all" {
    var phy = usbhs_phy.Phy{};
    phy.attached = true;
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
}

test "a port write needs a powered controller" {
    var phy = usbhs_phy.Phy{};
    try std.testing.expect(!phy.setPort(test_regs.port.usbrst));
    try std.testing.expectEqual(@as(u32, 1), phy.off);
}

test "a port write needs the host role" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke);
    try std.testing.expect(!phy.setPort(test_regs.port.usbrst));
    try std.testing.expectEqual(@as(u32, 1), phy.not_host);
}

test "the speed is what the reset settled on, not what was asked for" {
    var phy = seeingHost();
    phy.attached = true;
    try std.testing.expectEqual(@as(u16, 0), phy.portStatus() & test_regs.port.rhst_mask);
    try std.testing.expect(phy.setPort(test_regs.port.vbusen | test_regs.port.usbrst));
    try std.testing.expectEqual(@as(u16, 0), phy.portStatus() & test_regs.port.rhst_mask);
    try std.testing.expect(phy.setPort(test_regs.port.vbusen));
    try std.testing.expectEqual(test_regs.port.rhst_high, phy.portStatus() & test_regs.port.rhst_mask);
    try std.testing.expectEqual(@as(u32, 1), phy.resets);
}

test "a reset with nothing attached settles on no speed" {
    var phy = poweredHost();
    _ = phy.setPort(test_regs.port.usbrst);
    _ = phy.setPort(0);
    try std.testing.expectEqual(@as(u32, 1), phy.resets);
    try std.testing.expectEqual(usbhs_phy.Speed.none, phy.speed);
}

test "holding USBRST does not count a reset" {
    var phy = poweredHost();
    phy.attached = true;
    _ = phy.setPort(test_regs.port.usbrst);
    _ = phy.setPort(test_regs.port.usbrst | test_regs.port.uact);
    try std.testing.expectEqual(@as(u32, 0), phy.resets);
}

test "turning the module off forgets the speed the port found" {
    var phy = seeingHost();
    phy.attached = true;
    _ = phy.setPort(test_regs.port.vbusen | test_regs.port.usbrst);
    _ = phy.setPort(test_regs.port.vbusen | test_regs.port.uact);
    try std.testing.expectEqual(usbhs_phy.Speed.high, phy.speed);
    phy.setSyscfg(0);
    try std.testing.expectEqual(usbhs_phy.Speed.none, phy.speed);
    try std.testing.expectEqual(@as(u16, 0), phy.portStatus() & test_regs.port.uact);
}

test "a brought-up controller that did nothing is not quiet once it refused" {
    var phy = poweredHost();
    try std.testing.expect(phy.quiet());
    phy.refuseStatus();
    try std.testing.expect(!phy.quiet());
    try std.testing.expectEqual(@as(u32, 1), phy.refusals());
}

test "the speed field reports the encoding the driver reads" {
    try std.testing.expectEqual(@as(u16, 0), usbhs_phy.Speed.none.rhst());
    try std.testing.expectEqual(test_regs.port.rhst_full, usbhs_phy.Speed.full.rhst());
    try std.testing.expectEqual(test_regs.port.rhst_high, usbhs_phy.Speed.high.rhst());
}

test "the receiver has to be on before the line says anything" {
    var phy = seeingHost();
    phy.attached = true;
    try std.testing.expectEqual(test_regs.port.lnst_j, phy.lineState());
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm);
    try std.testing.expect(!phy.receiving());
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 1), phy.blind);
}

test "an unpowered jack reads SE0 whatever is plugged into it" {
    var phy = seeingHost();
    phy.attached = true;
    _ = phy.setPort(0);
    try std.testing.expect(!phy.supplying());
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 1), phy.blind);
}

test "a blind read is only counted when there was something there to miss" {
    var phy = poweredHost();
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 0), phy.blind);
    var off = usbhs_phy.Phy{};
    off.attached = true;
    try std.testing.expectEqual(@as(u16, 0), off.lineState());
    try std.testing.expectEqual(@as(u32, 0), off.blind);
}

test "a reset the port could not observe settles on no speed" {
    var phy = poweredHost();
    phy.attached = true;
    _ = phy.setPort(test_regs.port.usbrst);
    _ = phy.setPort(0);
    try std.testing.expectEqual(@as(u32, 1), phy.resets);
    try std.testing.expectEqual(usbhs_phy.Speed.none, phy.speed);
    try std.testing.expectEqual(@as(u16, 0), phy.portStatus() & test_regs.port.rhst_mask);
}

test "a blind read alone keeps the controller off the quiet list" {
    var phy = seeingHost();
    phy.attached = true;
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm);
    _ = phy.lineState();
    try std.testing.expectEqual(@as(u32, 0), phy.refusals());
    try std.testing.expect(!phy.quiet());
}

test "both gates together are what the host bring-up writes" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm |
        test_regs.syscfg.cnen);
    try std.testing.expect(phy.receiving());
    try std.testing.expect(!phy.sees());
    _ = phy.setPort(test_regs.port.vbusen);
    try std.testing.expect(phy.supplying());
    try std.testing.expect(phy.sees());
}

test "a device role wants its own pull-up, not the jack's switch" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.cnen);
    phy.attached = true;
    try std.testing.expect(!phy.host());
    try std.testing.expect(!phy.pullingUp());
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 1), phy.blind);

    // VBUSEN is the host's bit and buys a device nothing.
    _ = phy.setPort(test_regs.port.vbusen);
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 2), phy.blind);

    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.cnen |
        test_regs.syscfg.dprpu);
    try std.testing.expectEqual(test_regs.port.lnst_j, phy.lineState());
    try std.testing.expectEqual(@as(u32, 2), phy.blind);
}

test "the receiver is the one gate both roles share" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dprpu);
    phy.attached = true;
    try std.testing.expect(phy.pullingUp());
    try std.testing.expect(!phy.receiving());
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 1), phy.blind);
}

test "the attach order is CNEN before DPRPU, and the line waits for both" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke);
    phy.attached = true;
    try std.testing.expect(!phy.sees());
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.cnen);
    try std.testing.expect(!phy.sees());
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.cnen |
        test_regs.syscfg.dprpu);
    try std.testing.expect(phy.sees());
    try std.testing.expectEqual(test_regs.port.lnst_j, phy.lineState());
}

test "a detach drops the pull-up and the line goes dark again" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.cnen |
        test_regs.syscfg.dprpu);
    phy.attached = true;
    try std.testing.expectEqual(test_regs.port.lnst_j, phy.lineState());
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke);
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    try std.testing.expectEqual(@as(u32, 1), phy.blind);
}

test "DPRPU buys a host nothing, the way VBUSEN buys a device nothing" {
    var phy = usbhs_phy.Phy{};
    phy.setSyscfg(test_regs.syscfg.usbe | test_regs.syscfg.scke | test_regs.syscfg.dcfm |
        test_regs.syscfg.cnen | test_regs.syscfg.dprpu);
    phy.attached = true;
    try std.testing.expect(phy.host());
    try std.testing.expectEqual(@as(u16, 0), phy.lineState());
    _ = phy.setPort(test_regs.port.vbusen);
    try std.testing.expectEqual(test_regs.port.lnst_j, phy.lineState());
}

test "K-state is named with the encoding the manual gives" {
    try std.testing.expectEqual(@as(u16, 0b01), test_regs.port.lnst_j);
    try std.testing.expectEqual(@as(u16, 0b10), test_regs.port.lnst_k);
    try std.testing.expectEqual(@as(u16, 0b11), test_regs.port.lnst_mask);
}

test "refusal and blind counters saturate without overflowing" {
    const max_u32 = std.math.maxInt(u32);
    var phy = usbhs_phy.Phy{
        .off = max_u32,
        .not_host = 1,
        .read_only = max_u32,
        .blind = max_u32,
    };
    _ = phy.setPort(0);
    phy.refuseStatus();
    try std.testing.expectEqual(max_u32, phy.off);
    try std.testing.expectEqual(max_u32, phy.read_only);
    try std.testing.expectEqual(max_u32, phy.refusals());
    try std.testing.expect(!phy.quiet());
}
