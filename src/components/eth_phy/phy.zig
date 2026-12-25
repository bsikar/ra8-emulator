//! The Ethernet PHY on the MDIO bus, and the management frame RMAC.MPSM
//! carries to it. A board part (RA8EMU-1042): the port reaches it through
//! the MDIO line in src/chip/periph/eth/line.zig.
//!
//! The PHY is a part on a two-wire bus like any other: it answers at its own
//! address and nowhere else, and the registers it measures are its to write.
//! dev did neither. It never read MPSM.PDA at all, so a read addressed to a
//! PHY that is not on the board came back with this one's registers; and its
//! register write took a value anywhere in the file, so a driver could store
//! into BMSR and read back a link that never negotiated. Both are refused
//! here and counted.
const std = @import("std");

const line = @import("ra8_chip").periph.eth.line;
const regs = @import("ra8_chip").periph.eth.regs;

/// Where the board's PHY answers. One PHY, at the bottom of the address
/// space, which is what the bring-up code reads.
pub const address: u32 = 0;

pub const reg = struct {
    pub const bmcr: u32 = 0;
    pub const bmsr: u32 = 1;
    pub const id_high: u32 = 2;
    pub const id_low: u32 = 3;
    pub const anar: u32 = 4;
    pub const anlpar: u32 = 5;
    pub const count: u32 = 32;
};

/// A PHY that has auto-negotiated 100BASE-TX full duplex, which is what the
/// peer on the other end of this board's wire is. The identity registers are
/// left at zero: this tree does not model a particular vendor's part, and a
/// made-up OUI would read like silicon it is not.
pub const seed = struct {
    pub const bmcr: u16 = 0x3100;
    pub const bmsr: u16 = 0x782D;
    pub const anar: u16 = 0x01E1;
    pub const anlpar: u16 = 0x01E1;
};

/// BMCR bits that ask for something and clear themselves once it is done.
pub const bmcr = struct {
    pub const reset: u16 = 0x8000;
    pub const restart_an: u16 = 0x0200;
};

/// What an idle MDIO bus reads as: nobody drives it low, so it floats high.
pub const idle_data = line.idle_data;

/// The registers the PHY measures or identifies itself with. A management
/// write to one of these moves nothing on real silicon.
pub fn readOnly(index: u32) bool {
    return index == reg.bmsr or index == reg.id_high or
        index == reg.id_low or index == reg.anlpar;
}

pub const Phy = struct {
    file: [reg.count]u16 = @splat(0),
    /// Management frames carried out, each way.
    reads: u32 = 0,
    writes: u32 = 0,
    /// BMCR.RESET commands performed.
    resets: u32 = 0,
    /// Writes refused because the PHY owns the register.
    read_only: u32 = 0,
    /// Frames addressed to a PHY this board does not have.
    no_phy: u32 = 0,
    /// Clause-45 frames, which this PHY does not speak.
    unsupported: u32 = 0,
    /// Frames whose operation is not a Clause-22 read or write.
    bad_op: u32 = 0,

    pub fn init() Phy {
        var self = Phy{};
        self.seedFile();
        return self;
    }

    fn seedFile(self: *Phy) void {
        self.file = @splat(0);
        self.file[reg.bmcr] = seed.bmcr;
        self.file[reg.bmsr] = seed.bmsr;
        self.file[reg.anar] = seed.anar;
        self.file[reg.anlpar] = seed.anlpar;
    }

    pub fn value(self: *const Phy, index: u32) u16 {
        if (index >= reg.count) return 0;
        return self.file[index];
    }

    /// A management write. The PHY's own registers are refused; BMCR's
    /// request bits are carried out rather than stored.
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

    /// One MPSM management frame. Returns what MPSM reads back afterwards:
    /// PSME has cleared, and a read has put the PHY's answer in the data
    /// field.
    pub fn transact(self: *Phy, mpsm: u32) u32 {
        const done = mpsm & ~regs.rmac.psme;
        if (mpsm & regs.rmac.mff != 0) {
            self.unsupported +|= 1;
            return regs.withData(done, 0);
        }
        const target = (mpsm >> regs.rmac.pda_shift) & regs.rmac.pda_mask;
        if (target != address) {
            self.no_phy +|= 1;
            return regs.withData(done, idle_data);
        }
        const index = (mpsm >> regs.rmac.pra_shift) & regs.rmac.pra_mask;
        const op: regs.Op = @fromBackingInt(@intCast(@as(u2, @truncate((mpsm >> regs.rmac.pop_shift)))));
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

    /// This PHY as a port's MDIO bus. The port keeps the pointer, so the
    /// PHY must not move afterwards.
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
    return regs.dataOf(phy.transact(frame(address, index, .read, 0)));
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

test "the identity registers are read-only and unmodelled, so they read zero" {
    var phy = Phy.init();
    _ = phy.transact(frame(address, reg.id_high, .write, 0x0022));
    try std.testing.expectEqual(@as(u16, 0), readBack(&phy, reg.id_high));
    try std.testing.expectEqual(@as(u32, 1), phy.read_only);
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
