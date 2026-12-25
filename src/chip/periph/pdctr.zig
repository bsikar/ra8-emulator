//! Switchable power-domain registers behind PRCR.PRC1 (HUM Ch 11.2.14, Ch 13.1).
//!
//!   PDCTRGD   (+0x110, 8b)  graphics domain (MIPI DSI/CSI, VIN, DRW, GLCDC)
//!   PDCTRESWM (+0x118, 8b)  Ethernet switch domain (ETHA, RMAC)
//!
//! Fields: PDDE (b0, active-low power enable), PDCSF (b6), PDPGSF (b7).
//! Both reset to 0x81 (powered off, gated). Locked PRC1 writes are silently
//! dropped. Gating transitions settle immediately (PDCSF reads 0).
const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// Every domain register is one byte wide.
pub const win_span: u32 = 0x1;

/// Which power domain a model instance gates. A real enumeration: the part
/// has these domains and no others in reach of this tree, and each one knows
/// where it answers and what to call it.
pub const Domain = enum {
    graphics,
    eswm,

    /// Where the register sits in the SYSC window.
    pub fn base(self: Domain) u32 {
        return switch (self) {
            .graphics => 0x4001_E110,
            .eswm => 0x4001_E118,
        };
    }

    /// What the bus and the end-of-run report call this domain.
    pub fn label(self: Domain) []const u8 {
        return switch (self) {
            .graphics => "PWR-GRAPHICS",
            .eswm => "PWR-ESWM",
        };
    }

    /// The register a driver has to clear PDDE in, named so the report can
    /// tell a firmware author which one they missed.
    pub fn register(self: Domain) []const u8 {
        return switch (self) {
            .graphics => "PDCTRGD",
            .eswm => "PDCTRESWM",
        };
    }
};

/// The field masks, shared by both registers (HUM Ch 11.2.14 p 452 for
/// PDCTRGD, Ch 9.2 for PDCTRESWM).
pub const field = struct {
    /// PDDE, bit 0: 1 = power the target domain OFF. Inverted polarity.
    pub const pdde: u8 = 0x01;
    /// PDCSF, bit 6: a power-control transition is in progress.
    const pdcsf: u8 = 0x40;
    /// PDPGSF, bit 7: 1 = the domain is gated off right now.
    const pdpgsf: u8 = 0x80;
    /// "Value after reset": gated off, and asked to stay off.
    const reset_value: u8 = pdde | pdpgsf;
};

/// The group both registers sit behind: PRC1, low-power modes.
pub const guard: u16 = prcr.group.lpm;

/// The gating state, plus the counters behind the end-of-run line.
pub const Pdctr = struct {
    /// The protection model this block asks before accepting a store. It is a
    /// pointer, not a copy, so the answer is the board's live PRCR.
    protection: *const prcr.Prcr,
    /// Which domain this instance gates, and so where it answers.
    which: Domain,
    held: u8 = field.reset_value,
    /// Times the domain went from gated to powered.
    power_ons: u32 = 0,
    /// Writes dropped because PRCR.PRC1 was locked.
    dropped_locked: u32 = 0,
    /// Writes that asked for the domain to be powered off again.
    power_offs: u32 = 0,

    pub fn init(protection: *const prcr.Prcr, which: Domain) Pdctr {
        return .{ .protection = protection, .which = which };
    }

    /// A run that never wrote the register leaves the domain gated exactly as
    /// reset left it, and there is nothing to narrate.
    pub fn quiet(self: *const Pdctr) bool {
        return self.power_ons == 0 and self.dropped_locked == 0 and self.power_offs == 0;
    }

    /// Whether the domain is powered right now. This is the question a block
    /// inside it asks before answering with a live value.
    pub fn powered(self: *const Pdctr) bool {
        return self.held & field.pdpgsf == 0;
    }

    pub fn read(self: *const Pdctr, address: u32, width: u3) u32 {
        if (width == 0 or address != self.which.base()) return 0;
        return self.held;
    }

    /// PDDE selects the target state, PDCSF reports a transition in progress
    /// and PDPGSF reports the resulting gate state. Gating is instantaneous
    /// here, so PDCSF always settles to 0 and PDPGSF simply follows PDDE: a
    /// driver polling "PDCSF == 0" makes progress, and one polling "domain
    /// still gated" gets a real answer.
    pub fn write(self: *Pdctr, address: u32, width: u3, value: u32) void {
        if (width == 0 or address != self.which.base()) return;
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +|= 1;
            return;
        }
        const wants_off = @as(u8, @truncate(value)) & field.pdde != 0;
        if (wants_off) {
            if (self.powered()) self.power_offs +|= 1;
            self.held = field.pdde | field.pdpgsf;
            return;
        }
        if (!self.powered()) self.power_ons +|= 1;
        self.held = 0;
    }

    pub fn block(self: *Pdctr) periph.Block {
        return .{
            .name = self.which.label(),
            .base = self.which.base(),
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

/// The two domains a board carries, so a board holds one field rather than
/// one per domain. Both are built together because both ask the same PRCR.
pub const Domains = struct {
    graphics: Pdctr,
    eswm: Pdctr,

    pub fn init(protection: *const prcr.Prcr) Domains {
        return .{
            .graphics = Pdctr.init(protection, .graphics),
            .eswm = Pdctr.init(protection, .eswm),
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Pdctr = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Pdctr = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const pdctr = @This();

const test_prcr = chip_root.periph.prcr;

const reg = pdctr.Domain.graphics.base();

/// A protection model with PRC1 already unlocked, which is what a driver does
/// before it touches this register.
fn unlockedGuard() test_prcr.Prcr {
    var t_guard = test_prcr.Prcr.init();
    t_guard.write(test_prcr.win_base, 2, test_prcr.unlockWord(pdctr.guard));
    return t_guard;
}

test "the domain is gated off at reset and reads its documented value" {
    const t_guard = test_prcr.Prcr.init();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    try std.testing.expectEqual(@as(u32, 0x81), unit.read(reg, 1));
    try std.testing.expect(!unit.powered());
    try std.testing.expect(unit.quiet());
}

test "PDDE is inverted: writing zero powers the domain on" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    try std.testing.expect(unit.powered());
    try std.testing.expectEqual(@as(u32, 1), unit.power_ons);
}

test "writing PDDE set leaves the domain gated off" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, pdctr.field.pdde);
    try std.testing.expect(!unit.powered());
    try std.testing.expectEqual(@as(u32, 0), unit.power_ons);
    // It was already off, so nothing was switched off by this write.
    try std.testing.expectEqual(@as(u32, 0), unit.power_offs);
}

test "powering the domain back off after it came up is counted" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    unit.write(reg, 1, pdctr.field.pdde);
    try std.testing.expect(!unit.powered());
    try std.testing.expectEqual(@as(u32, 1), unit.power_ons);
    try std.testing.expectEqual(@as(u32, 1), unit.power_offs);
}

test "a write with PRC1 locked is dropped and the domain stays dark" {
    const t_guard = test_prcr.Prcr.init();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    try std.testing.expect(!unit.powered());
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0x81), unit.read(reg, 1));
}

test "unlocking a different group does not open this register" {
    var t_guard = test_prcr.Prcr.init();
    t_guard.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.cgc));
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    try std.testing.expect(!unit.powered());
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
}

test "a dropped write is silent: no fault, no status flag, old value stands" {
    const t_guard = test_prcr.Prcr.init();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    const before = unit.read(reg, 1);
    unit.write(reg, 1, 0);
    try std.testing.expectEqual(before, unit.read(reg, 1));
}

test "PDCSF settles immediately so a driver polling it makes progress" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg, 1) & pdctr.field.pdcsf);
    unit.write(reg, 1, pdctr.field.pdde);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg, 1) & pdctr.field.pdcsf);
}

test "PDPGSF follows PDDE, which is the gate state a driver checks" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg, 1) & pdctr.field.pdpgsf);
    unit.write(reg, 1, pdctr.field.pdde);
    try std.testing.expectEqual(@as(u32, pdctr.field.pdpgsf), unit.read(reg, 1) & pdctr.field.pdpgsf);
}

test "the reserved bits of a write are not retained" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0x3E);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg, 1));
}

test "a read is a read whatever width asks for it" {
    const t_guard = test_prcr.Prcr.init();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    try std.testing.expectEqual(@as(u32, 0x81), unit.read(reg, 1));
    try std.testing.expectEqual(@as(u32, 0x81), unit.read(reg, 2));
    try std.testing.expectEqual(@as(u32, 0x81), unit.read(reg, 4));
}

test "the block claims exactly the one byte PDCTRGD occupies" {
    const t_guard = test_prcr.Prcr.init();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    const claimed = unit.block();
    try std.testing.expectEqual(@as(u32, 0x4001_E110), claimed.base);
    try std.testing.expectEqual(@as(u32, 1), claimed.size);
    try std.testing.expect(claimed.covers(0x4001_E110));
    try std.testing.expect(!claimed.covers(0x4001_E111));
}

test "the block answers the bus with the same value the model holds" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    const claimed = unit.block();
    claimed.writeFn(claimed.context, reg, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), claimed.readFn(claimed.context, reg, 1));
    try std.testing.expect(unit.powered());
}

test "a firmware that never writes the register leaves the domain gated" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    try std.testing.expect(!unit.powered());
    try std.testing.expect(unit.quiet());
}

test "relocking PRC1 after powering on does not gate the domain again" {
    var t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 1, 0);
    t_guard.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    try std.testing.expect(unit.powered());
    // The next write is the one that is refused, not the state already set.
    unit.write(reg, 1, pdctr.field.pdde);
    try std.testing.expect(unit.powered());
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
}

test "pdctr guards width zero and mismatched addresses without powering domain or flipping quiet" {
    const t_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&t_guard, .graphics);
    unit.write(reg, 0, 0);
    unit.write(reg + 1, 1, 0);
    unit.write(pdctr.Domain.eswm.base(), 1, 0);
    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.powered());
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg, 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg + 1, 1));
}

test "pdctr block exposes peekFn and Domains initializes graphics and eswm independently" {
    const t_guard = unlockedGuard();
    var domains = pdctr.Domains.init(&t_guard);
    const blk = domains.eswm.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    try std.testing.expectEqual(@as(u32, 0x81), peek(blk.context, pdctr.Domain.eswm.base(), 1));
    blk.writeFn(blk.context, pdctr.Domain.eswm.base(), 1, 0);
    try std.testing.expectEqual(@as(u32, 0), peek(blk.context, pdctr.Domain.eswm.base(), 1));
    try std.testing.expect(domains.eswm.powered());
    try std.testing.expect(!domains.graphics.powered());
    try std.testing.expectEqualStrings("PDCTRESWM", pdctr.Domain.eswm.register());
}

test "pdctr saturates power_ons, power_offs, and dropped_locked counters near maxInt" {
    const open_guard = unlockedGuard();
    var unit = pdctr.Pdctr.init(&open_guard, .graphics);
    unit.power_ons = std.math.maxInt(u32);
    unit.power_offs = std.math.maxInt(u32);
    unit.write(reg, 1, 0);
    unit.write(reg, 1, pdctr.field.pdde);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.power_ons);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.power_offs);

    const locked_guard = test_prcr.Prcr.init();
    var locked = pdctr.Pdctr.init(&locked_guard, .graphics);
    locked.dropped_locked = std.math.maxInt(u32);
    locked.write(reg, 1, 0);
    try std.testing.expectEqual(std.math.maxInt(u32), locked.dropped_locked);
    try std.testing.expect(!locked.quiet());
}
