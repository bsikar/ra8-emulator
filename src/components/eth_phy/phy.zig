//! The Ethernet PHY on the MDIO bus, and the management frame RMAC.MPSM
//! carries to it. A board part (RA8EMU-1042): the port reaches it through
//! the MDIO line in src/chip/periph/eth/line.zig.
//!
//! Answers at its configurable PHY address, protects PHY-owned status/ID
//! registers, models non-zero OUI/ID registers (2/3), 1000BASE-T registers
//! (0x09/0x0A/0x0F), and BMCR.PDOWN / BMCR.LOOPBACK semantics.
const std = @import("std");

const line = @import("ra8_chip").periph.eth.line;
const regs = @import("ra8_chip").periph.eth.regs;

/// Default MDIO address for the board's PHY.
pub const address: u32 = 0;

pub const reg = struct {
    pub const bmcr: u32 = 0;
    pub const bmsr: u32 = 1;
    pub const id_high: u32 = 2;
    pub const id_low: u32 = 3;
    pub const anar: u32 = 4;
    pub const anlpar: u32 = 5;
    pub const gbcr: u32 = 0x09;
    pub const gbsr: u32 = 0x0A;
    pub const ext_status: u32 = 0x0F;
    pub const count: u32 = 32;
};

/// Power-on register values: 100/1000BASE-T negotiated link with a non-zero
/// Microchip KSZ9131-class OUI/ID so standard r_ether_phy and lwIP probes pass.
pub const seed = struct {
    pub const bmcr: u16 = 0x3100;
    pub const bmsr: u16 = 0x792D;
    pub const id_high: u16 = 0x0022;
    pub const id_low: u16 = 0x1642;
    pub const anar: u16 = 0x01E1;
    pub const anlpar: u16 = 0x01E1;
    pub const gbcr: u16 = 0x0300;
    pub const gbsr: u16 = 0x3C00;
    pub const ext_status: u16 = 0x3000;
};

/// BMCR control bits.
pub const bmcr = struct {
    pub const reset: u16 = 0x8000;
    pub const loopback: u16 = 0x4000;
    pub const pdown: u16 = 0x0800;
    pub const restart_an: u16 = 0x0200;
};

/// BMSR status bits cleared while powered down.
pub const bmsr_bits = struct {
    pub const link_up: u16 = 0x0004;
    pub const an_complete: u16 = 0x0020;
};

/// What an idle MDIO bus reads as: nobody drives it low, so it floats high.
pub const idle_data = line.idle_data;

/// The registers the PHY measures or identifies itself with.
pub fn readOnly(index: u32) bool {
    return index == reg.bmsr or index == reg.id_high or index == reg.id_low or
        index == reg.anlpar or index == reg.gbsr or index == reg.ext_status;
}

pub const Phy = struct {
    phy_address: u5 = @intCast(address),
    file: [reg.count]u16 = @splat(0),
    reads: u32 = 0,
    writes: u32 = 0,
    resets: u32 = 0,
    read_only: u32 = 0,
    no_phy: u32 = 0,
    unsupported: u32 = 0,
    bad_op: u32 = 0,

    pub fn init() Phy {
        return initAt(@intCast(address));
    }

    pub fn initAt(phy_addr: u5) Phy {
        var self = Phy{ .phy_address = phy_addr };
        self.seedFile();
        return self;
    }

    fn seedFile(self: *Phy) void {
        self.file = @splat(0);
        self.file[reg.bmcr] = seed.bmcr;
        self.file[reg.bmsr] = seed.bmsr;
        self.file[reg.id_high] = seed.id_high;
        self.file[reg.id_low] = seed.id_low;
        self.file[reg.anar] = seed.anar;
        self.file[reg.anlpar] = seed.anlpar;
        self.file[reg.gbcr] = seed.gbcr;
        self.file[reg.gbsr] = seed.gbsr;
        self.file[reg.ext_status] = seed.ext_status;
    }

    pub fn poweredDown(self: *const Phy) bool {
        return self.file[reg.bmcr] & bmcr.pdown != 0;
    }

    pub fn loopbackEnabled(self: *const Phy) bool {
        return self.file[reg.bmcr] & bmcr.loopback != 0;
    }

    pub fn value(self: *const Phy, index: u32) u16 {
        if (index >= reg.count) return 0;
        if (self.poweredDown()) {
            if (index == reg.bmsr) return self.file[reg.bmsr] & ~(bmsr_bits.link_up | bmsr_bits.an_complete);
            if (index == reg.gbsr) return 0;
        }
        return self.file[index];
    }

    pub fn store(self: *Phy, index: u32, data: u16) void {
        if (index >= reg.count) return;
        if (readOnly(index)) {
            self.read_only +|= 1;
            return;
        }
        if (index != reg.bmcr) {
            self.file[index] = data;
            return;
        }
        if (data & bmcr.reset != 0) {
            self.resets +|= 1;
            self.seedFile();
            return;
        }
        self.file[reg.bmcr] = data & ~bmcr.restart_an;
    }

    pub fn transact(self: *Phy, mpsm: u32) u32 {
        const done = mpsm & ~regs.rmac.psme;
        if (mpsm & regs.rmac.mff != 0) {
            self.unsupported +|= 1;
            return regs.withData(done, 0);
        }
        const target = (mpsm >> regs.rmac.pda_shift) & regs.rmac.pda_mask;
        if (target != self.phy_address) {
            self.no_phy +|= 1;
            return regs.withData(done, idle_data);
        }
        const index = (mpsm >> regs.rmac.pra_shift) & regs.rmac.pra_mask;
        const op: regs.Op = @fromBackingInt(@intCast(@as(u2, @truncate(mpsm >> regs.rmac.pop_shift))));
        switch (op) {
            .read => {
                self.reads +|= 1;
                return regs.withData(done, self.value(index));
            },
            .write => {
                self.writes +|= 1;
                self.store(index, regs.dataOf(mpsm));
                return done;
            },
            else => {
                self.bad_op +|= 1;
                return regs.withData(done, 0);
            },
        }
    }

    pub fn mdio(self: *Phy) line.Mdio {
        return .{ .context = self, .transactFn = transactOn };
    }

    fn transactOn(context: *anyopaque, mpsm: u32) u32 {
        const self: *Phy = @ptrCast(@alignCast(context));
        return self.transact(mpsm);
    }

    pub fn refused(self: *const Phy) u32 {
        return self.read_only +| self.no_phy +| self.unsupported +| self.bad_op;
    }

    pub fn quiet(self: *const Phy) bool {
        return self.reads == 0 and self.writes == 0 and self.refused() == 0;
    }
};

fn frame(target: u32, index: u32, op: regs.Op, data: u16) u32 {
    return regs.rmac.psme |
        (target << regs.rmac.pda_shift) |
        (index << regs.rmac.pra_shift) |
        (@as(u32, @backingInt(op)) << regs.rmac.pop_shift) |
        (@as(u32, data) << regs.rmac.prd_shift);
}

fn readBack(phy: *Phy, index: u32) u16 {
    return regs.dataOf(phy.transact(frame(phy.phy_address, index, .read, 0)));
}

test "the seeded PHY reports a negotiated link" {
    var phy = Phy.init();
    try std.testing.expectEqual(seed.bmsr, readBack(&phy, reg.bmsr));
    try std.testing.expectEqual(seed.anlpar, readBack(&phy, reg.anlpar));
}

test "a management read clears PSME" {
    var phy = Phy.init();
    const out = phy.transact(frame(address, reg.bmsr, .read, 0));
    try std.testing.expectEqual(@as(u32, 0), out & regs.rmac.psme);
}

test "a write to a register the PHY owns is refused" {
    var phy = Phy.init();
    _ = phy.transact(frame(address, reg.bmsr, .write, 0x0000));
    try std.testing.expectEqual(@as(u32, 1), phy.read_only);
    try std.testing.expectEqual(seed.bmsr, readBack(&phy, reg.bmsr));
}

test "a write to a control register is kept" {
    var phy = Phy.init();
    _ = phy.transact(frame(address, reg.anar, .write, 0x0061));
    try std.testing.expectEqual(@as(u16, 0x0061), readBack(&phy, reg.anar));
    try std.testing.expectEqual(@as(u32, 1), phy.writes);
}

test "a frame addressed to a PHY this board does not have reads an idle bus" {
    var phy = Phy.init();
    const out = phy.transact(frame(address + 3, reg.bmsr, .read, 0));
    try std.testing.expectEqual(idle_data, regs.dataOf(out));
    try std.testing.expectEqual(@as(u32, 1), phy.no_phy);
    try std.testing.expectEqual(@as(u32, 0), phy.reads);
}

test "a write meant for another PHY does not land here" {
    var phy = Phy.init();
    _ = phy.transact(frame(address + 1, reg.anar, .write, 0x1234));
    try std.testing.expectEqual(seed.anar, readBack(&phy, reg.anar));
}

test "a Clause-45 frame is refused rather than answered with stale data" {
    var phy = Phy.init();
    const out = phy.transact(frame(address, reg.bmsr, .read, 0) | regs.rmac.mff);
    try std.testing.expectEqual(@as(u16, 0), regs.dataOf(out));
    try std.testing.expectEqual(@as(u32, 1), phy.unsupported);
}

test "an operation that is not a Clause-22 read or write is refused" {
    var phy = Phy.init();
    _ = phy.transact(frame(address, reg.bmsr, .c45_address, 0));
    _ = phy.transact(frame(address, reg.bmsr, .c45_read, 0));
    try std.testing.expectEqual(@as(u32, 2), phy.bad_op);
}

test "BMCR.RESET is carried out and the file returns to power-on" {
    var phy = Phy.init();
    _ = phy.transact(frame(address, reg.anar, .write, 0x0061));
    _ = phy.transact(frame(address, reg.bmcr, .write, bmcr.reset));
    try std.testing.expectEqual(@as(u32, 1), phy.resets);
    try std.testing.expectEqual(seed.anar, readBack(&phy, reg.anar));
    try std.testing.expectEqual(seed.bmcr, readBack(&phy, reg.bmcr));
}

test "the auto-negotiation restart bit clears itself" {
    var phy = Phy.init();
    const asked = seed.bmcr | bmcr.restart_an;
    _ = phy.transact(frame(address, reg.bmcr, .write, asked));
    try std.testing.expectEqual(seed.bmcr, readBack(&phy, reg.bmcr));
}

test "a register past the Clause-22 space reads zero and stores nothing" {
    var phy = Phy.init();
    _ = phy.transact(frame(address, reg.count + 4, .write, 0xBEEF));
    try std.testing.expectEqual(@as(u16, 0), phy.value(reg.count + 4));
}

test "a PHY nothing touched is quiet, and a refusal alone is not" {
    var phy = Phy.init();
    try std.testing.expect(phy.quiet());
    _ = phy.transact(frame(address + 2, reg.bmsr, .read, 0));
    try std.testing.expect(!phy.quiet());
    try std.testing.expectEqual(@as(u32, 1), phy.refused());
}

test "the identity registers report non-zero OUI/ID and remain read-only" {
    var phy = Phy.init();
    try std.testing.expect(readBack(&phy, reg.id_high) != 0);
    try std.testing.expect(readBack(&phy, reg.id_low) != 0);
    _ = phy.transact(frame(address, reg.id_high, .write, 0xFFFF));
    try std.testing.expectEqual(seed.id_high, readBack(&phy, reg.id_high));
    try std.testing.expectEqual(seed.id_low, readBack(&phy, reg.id_low));
    try std.testing.expectEqual(@as(u32, 1), phy.read_only);
}

test "configurable PHY address, 1000BASE-T registers, and BMCR.PDOWN/LOOPBACK work" {
    var phy = Phy.initAt(7);
    const miss = phy.transact(frame(0, reg.id_high, .read, 0));
    try std.testing.expectEqual(idle_data, regs.dataOf(miss));
    try std.testing.expectEqual(seed.id_high, readBack(&phy, reg.id_high));
    try std.testing.expectEqual(seed.gbcr, readBack(&phy, reg.gbcr));
    try std.testing.expectEqual(seed.gbsr, readBack(&phy, reg.gbsr));
    try std.testing.expectEqual(seed.ext_status, readBack(&phy, reg.ext_status));

    // GBSR and EXT_STATUS are read-only, GBCR is writable.
    _ = phy.transact(frame(7, reg.gbsr, .write, 0));
    _ = phy.transact(frame(7, reg.ext_status, .write, 0));
    try std.testing.expectEqual(@as(u32, 2), phy.read_only);
    _ = phy.transact(frame(7, reg.gbcr, .write, 0x0200));
    try std.testing.expectEqual(@as(u16, 0x0200), readBack(&phy, reg.gbcr));

    // BMCR.PDOWN drops link status in BMSR and clears GBSR.
    _ = phy.transact(frame(7, reg.bmcr, .write, seed.bmcr | bmcr.pdown));
    try std.testing.expect(phy.poweredDown());
    try std.testing.expectEqual(@as(u16, 0), readBack(&phy, reg.bmsr) & bmsr_bits.link_up);
    try std.testing.expectEqual(@as(u16, 0), readBack(&phy, reg.gbsr));

    // Clearing PDOWN and setting LOOPBACK restores link and reports loopback.
    _ = phy.transact(frame(7, reg.bmcr, .write, seed.bmcr | bmcr.loopback));
    try std.testing.expect(!phy.poweredDown());
    try std.testing.expect(phy.loopbackEnabled());
    try std.testing.expect(readBack(&phy, reg.bmsr) & bmsr_bits.link_up != 0);
}

test "as a port's MDIO bus it carries the frame to its own file" {
    var phy = Phy.init();
    const bus = phy.mdio();
    const out = bus.transact(frame(address, reg.bmsr, .read, 0));
    try std.testing.expectEqual(seed.bmsr, regs.dataOf(out));
    try std.testing.expectEqual(@as(u32, 1), phy.reads);
}

test "phy refused and transaction counters saturate without overflow" {
    var phy = Phy.init();
    phy.reads = std.math.maxInt(u32);
    phy.read_only = std.math.maxInt(u32);
    phy.no_phy = 5;
    _ = phy.transact(frame(address, reg.bmsr, .read, 0));
    _ = phy.transact(frame(address, reg.bmsr, .write, 0));
    try std.testing.expectEqual(std.math.maxInt(u32), phy.reads);
    try std.testing.expectEqual(std.math.maxInt(u32), phy.read_only);
    try std.testing.expectEqual(std.math.maxInt(u32), phy.refused());
}
