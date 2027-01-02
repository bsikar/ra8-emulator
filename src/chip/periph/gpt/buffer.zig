//! GTBER: single and double compare-buffer transfers (GTCCRC/D -> GTCCRA and
//! GTCCRE/F -> GTCCRB) at cycle end or via forcible GTBER.CCRSWT.
//!
//! GTBER sits at +0x40 (HUM Ch 22.2.17; FSP R_GPT0_Type):
//!   BD0     [0]     1 disables GTCCR buffer operation
//!   BD1     [1]     1 disables GTPR buffer operation
//!   CCRA    [17:16] 00=none, 01=single (GTCCRC->GTCCRA), 10/11=double (GTCCRD->GTCCRC->GTCCRA)
//!   CCRB    [19:18] 00=none, 01=single (GTCCRE->GTCCRB), 10/11=double (GTCCRF->GTCCRE->GTCCRB)
//!   PR      [21:20] 00=none, 01=single (GTPBR->GTPR), 10/11=double (GTPDBR->GTPBR->GTPR)
//!   CCRSWT  [22]    write-1 forcible GTCCR buffer transfer (auto-clears, reads 0)
//!
//! Register offsets (R_GPT0.GTCCR[0..5]):
//!   GTCCRC (buffer_a) = +0x54 (GTCCR[2])
//!   GTCCRE (buffer_b) = +0x58 (GTCCR[3])
//!   GTCCRD (double_a) = +0x5C (GTCCR[4])
//!   GTCCRF (double_b) = +0x60 (GTCCR[5])

const std = @import("std");

const compare = @import("compare.zig");

const chip_root = @import("../../root.zig");

/// Where GTBER and the four compare buffer registers sit in a channel.
pub const off = struct {
    pub const gtber: u32 = 0x40;
    /// GTCCR[2] (GTCCRC), the single/first-stage buffer GTCCRA reloads from.
    pub const buffer_a: u32 = 0x54;
    pub const gtccrc: u32 = buffer_a;
    /// GTCCR[3] (GTCCRE), the single/first-stage buffer GTCCRB reloads from.
    pub const buffer_b: u32 = 0x58;
    pub const gtccre: u32 = buffer_b;
    /// GTCCR[4] (GTCCRD), the double buffer that shifts into GTCCRC.
    pub const double_a: u32 = 0x5C;
    pub const gtccrd: u32 = double_a;
    /// GTCCR[5] (GTCCRF), the double buffer that shifts into GTCCRE.
    pub const double_b: u32 = 0x60;
    pub const gtccrf: u32 = double_b;
};

/// GTBER's buffer-enable and forcible-transfer fields (HUM Ch 22.2.17).
pub const field = struct {
    pub const bd0: u32 = 1 << 0;
    pub const bd1: u32 = 1 << 1;
    pub const ccra: u32 = 0x0003_0000;
    pub const ccrb: u32 = 0x000C_0000;
    pub const ccra_single: u32 = 0x0001_0000;
    pub const ccra_double: u32 = 0x0002_0000;
    pub const ccrb_single: u32 = 0x0004_0000;
    pub const ccrb_double: u32 = 0x0008_0000;
    pub const pr: u32 = 0x0030_0000;
    pub const pr_single: u32 = 0x0010_0000;
    pub const pr_double: u32 = 0x0020_0000;
    pub const ccrswt: u32 = 1 << 22;
};

/// Which compare a buffer belongs to.
pub const Side = compare.Which;

/// One channel's compare buffer registers (GTCCRC/D, GTCCRE/F) and GTBER word.
pub const Buffers = struct {
    ber: u32 = 0,
    a: u32 = 0,
    b: u32 = 0,
    double_a: u32 = 0,
    double_b: u32 = 0,
    /// Transfers made, so an image that parks a duty and never completes a
    /// cycle is distinguishable from one that did.
    reloads: u32 = 0,

    /// True when GTBER selects single-buffer operation (`01b`) for `side` and BD0 is clear.
    pub fn single(self: *const Buffers, side: Side) bool {
        if (self.ber & field.bd0 != 0) return false;
        return switch (side) {
            .a => (self.ber & field.ccra) == field.ccra_single,
            .b => (self.ber & field.ccrb) == field.ccrb_single,
        };
    }

    /// True when GTBER selects double-buffer operation (`10b` or `11b`) for `side` and BD0 is clear.
    pub fn double(self: *const Buffers, side: Side) bool {
        if (self.ber & field.bd0 != 0) return false;
        const bit = switch (side) {
            .a => field.ccra_double,
            .b => field.ccrb_double,
        };
        return self.ber & bit != 0;
    }

    /// True when either single- or double-buffer transfer is active for `side`.
    pub fn enabled(self: *const Buffers, side: Side) bool {
        return self.single(side) or self.double(side);
    }

    pub fn value(self: *const Buffers, side: Side) u32 {
        return switch (side) {
            .a => self.a,
            .b => self.b,
        };
    }

    pub fn set(self: *Buffers, side: Side, new_value: u32) void {
        switch (side) {
            .a => self.a = new_value,
            .b => self.b = new_value,
        }
    }

    pub fn doubleValue(self: *const Buffers, side: Side) u32 {
        return switch (side) {
            .a => self.double_a,
            .b => self.double_b,
        };
    }

    pub fn setDouble(self: *Buffers, side: Side, new_value: u32) void {
        switch (side) {
            .a => self.double_a = new_value,
            .b => self.double_b = new_value,
        }
    }

    /// The value this side takes up at the end of a cycle (or forcible CCRSWT),
    /// or null when its buffer is disabled. In double-buffer mode, GTCCRD/F
    /// shifts into GTCCRC/E after GTCCRC/E is handed over to GTCCRA/B.
    pub fn take(self: *Buffers, side: Side) ?u32 {
        if (!self.enabled(side)) return null;
        const out = self.value(side);
        if (self.double(side)) {
            self.set(side, self.doubleValue(side));
        }
        self.reloads +%= 1;
        return out;
    }

    pub fn quiet(self: *const Buffers) bool {
        return self.ber == 0 and self.reloads == 0;
    }
};

/// The single-stage buffer (GTCCRC/GTCCRE) a channel-local offset belongs to.
pub fn which(local: u32) ?Side {
    if (local >= off.buffer_a and local < off.buffer_a + 4) return .a;
    if (local >= off.buffer_b and local < off.buffer_b + 4) return .b;
    return null;
}

/// The double-stage buffer (GTCCRD/GTCCRF) a channel-local offset belongs to.
pub fn whichDouble(local: u32) ?Side {
    if (local >= off.double_a and local < off.double_a + 4) return .a;
    if (local >= off.double_b and local < off.double_b + 4) return .b;
    return null;
}

const testing = std.testing;

const buf = chip_root.periph.gpt.buffer;

const test_compare = chip_root.periph.gpt.compare;

const gpt = chip_root.periph.gpt;

const md = chip_root.periph.gpt.mode;

const ch0 = gpt.win_base;

/// A GTCR word carrying a mode encoding and the start bit.
fn control(encoding: u32) u32 {
    return gpt.control.cst | (encoding << md.field.shift);
}

/// Run boundaries until `want` is set in GTST, or give up.
fn until(unit: *gpt.Gpt, want: u32, budget: usize) bool {
    for (0..budget) |_| {
        unit.tick();
        if (unit.read(ch0 + gpt.off.gtst, 4) & want != 0) return true;
    }
    return false;
}

test "a reset buffer set is empty and silent" {
    var set = buf.Buffers{};
    try testing.expect(set.quiet());
    try testing.expect(!set.single(.a));
    try testing.expect(!set.single(.b));
    try testing.expect(!set.double(.a));
    try testing.expect(!set.double(.b));
    try testing.expectEqual(@as(?u32, null), set.take(.a));
}

test "each side answers to its own GTBER bit" {
    var set = buf.Buffers{ .ber = buf.field.ccra_single };
    try testing.expect(set.single(.a));
    try testing.expect(!set.single(.b));
    set.ber = buf.field.ccrb_single;
    try testing.expect(!set.single(.a));
    try testing.expect(set.single(.b));
}

test "an enabled side hands its value over and counts the transfer" {
    var set = buf.Buffers{ .ber = buf.field.ccra_single };
    set.set(.a, 0x1234);
    try testing.expectEqual(@as(?u32, 0x1234), set.take(.a));
    try testing.expectEqual(@as(u32, 1), set.reloads);
    try testing.expect(!set.quiet());
}

test "a disabled side hands nothing over and counts nothing" {
    var set = buf.Buffers{};
    set.set(.b, 0x99);
    try testing.expectEqual(@as(?u32, null), set.take(.b));
    try testing.expectEqual(@as(u32, 0), set.reloads);
}

test "the two buffers keep their own values" {
    var set = buf.Buffers{ .ber = buf.field.ccra_single | buf.field.ccrb_single };
    set.set(.a, 7);
    set.set(.b, 9);
    try testing.expectEqual(@as(?u32, 7), set.take(.a));
    try testing.expectEqual(@as(?u32, 9), set.take(.b));
}

test "double buffering selects two-stage GTCCRD->GTCCRC->GTCCRA transfer and BD0 disables it" {
    const upper = buf.field.ccra & ~buf.field.ccra_single;
    var set = buf.Buffers{ .ber = upper };
    try testing.expect(!set.single(.a));
    try testing.expect(set.double(.a));
    try testing.expect(set.enabled(.a));

    set.set(.a, 0x2000);
    set.setDouble(.a, 0x3000);
    try testing.expectEqual(@as(?u32, 0x2000), set.take(.a));
    try testing.expectEqual(@as(u32, 0x3000), set.value(.a));
    try testing.expectEqual(@as(?u32, 0x3000), set.take(.a));

    // BD0 = 1 suppresses GTCCR buffer operation even with CCRA/CCRB set.
    set.ber |= buf.field.bd0;
    try testing.expect(!set.enabled(.a));
    try testing.expectEqual(@as(?u32, null), set.take(.a));
}

test "single and double buffer offsets map to their respective sides" {
    try testing.expectEqual(buf.Side.a, buf.which(buf.off.buffer_a).?);
    try testing.expectEqual(buf.Side.a, buf.which(buf.off.buffer_a + 3).?);
    try testing.expectEqual(buf.Side.b, buf.which(buf.off.buffer_b).?);
    try testing.expectEqual(@as(?buf.Side, null), buf.which(test_compare.off.gtccra));
    try testing.expectEqual(@as(?buf.Side, null), buf.which(0x5C));
    try testing.expectEqual(buf.Side.a, buf.whichDouble(buf.off.double_a).?);
    try testing.expectEqual(buf.Side.b, buf.whichDouble(buf.off.double_b).?);
    try testing.expectEqual(@as(?buf.Side, null), buf.whichDouble(buf.off.buffer_a));
}

test "GTBER and all four compare buffers read back what was written" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + buf.off.buffer_a, 4, 0xDEAD);
    unit.write(ch0 + buf.off.buffer_b, 4, 0xBEEF);
    unit.write(ch0 + buf.off.double_a, 4, 0xCAFE);
    unit.write(ch0 + buf.off.double_b, 4, 0xBABE);
    try testing.expectEqual(buf.field.ccra_single, unit.read(ch0 + buf.off.gtber, 4));
    try testing.expectEqual(@as(u32, 0xDEAD), unit.read(ch0 + buf.off.buffer_a, 4));
    try testing.expectEqual(@as(u32, 0xBEEF), unit.read(ch0 + buf.off.buffer_b, 4));
    try testing.expectEqual(@as(u32, 0xCAFE), unit.read(ch0 + buf.off.double_a, 4));
    try testing.expectEqual(@as(u32, 0xBABE), unit.read(ch0 + buf.off.double_b, 4));
}

test "a parked compare does not disturb the live one before the cycle ends" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0xFFFF_FFFF);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    unit.tick();
    try testing.expectEqual(@as(u32, 0x1000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a saw takes the parked compare up at its wrap" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    try testing.expect(until(&unit, gpt.status.tcfpo, 8));
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "double-buffer mode shifts GTCCRD->GTCCRC->GTCCRA and GTCCRF->GTCCRE->GTCCRB across two cycles" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.gtccrc, 4, 0x2000);
    unit.write(ch0 + buf.off.gtccrd, 4, 0x3000);
    unit.write(ch0 + test_compare.off.gtccrb, 4, 0x1100);
    unit.write(ch0 + buf.off.gtccre, 4, 0x2200);
    unit.write(ch0 + buf.off.gtccrf, 4, 0x3300);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_double | buf.field.ccrb_double);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);

    // Cycle 1 wrap: C->A (0x2000), D->C (0x3000), E->B (0x2200), F->E (0x3300).
    unit.tick();
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
    try testing.expectEqual(@as(u32, 0x3000), unit.read(ch0 + buf.off.gtccrc, 4));
    try testing.expectEqual(@as(u32, 0x2200), unit.read(ch0 + test_compare.off.gtccrb, 4));
    try testing.expectEqual(@as(u32, 0x3300), unit.read(ch0 + buf.off.gtccre, 4));

    // Cycle 2 wrap: promoted C->A (0x3000), E->B (0x3300).
    unit.tick();
    try testing.expectEqual(@as(u32, 0x3000), unit.read(ch0 + test_compare.off.gtccra, 4));
    try testing.expectEqual(@as(u32, 0x3300), unit.read(ch0 + test_compare.off.gtccrb, 4));
}

test "GTBER.CCRSWT forces immediate compare buffer transfer and auto-clears" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x0500);
    unit.write(ch0 + buf.off.gtccrc, 4, 0x1500);
    unit.write(ch0 + buf.off.gtccrd, 4, 0x2500);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_double | buf.field.ccrswt);
    try testing.expectEqual(@as(u32, 0x1500), unit.read(ch0 + test_compare.off.gtccra, 4));
    try testing.expectEqual(@as(u32, 0x2500), unit.read(ch0 + buf.off.gtccrc, 4));
    // CCRSWT reads back 0 while CCRA mode persists.
    try testing.expectEqual(buf.field.ccra_double, unit.read(ch0 + buf.off.gtber, 4));
}

test "a compare nobody buffered stays where firmware put it" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccrb, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_b, 4, 0x2000);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    try testing.expect(until(&unit, gpt.status.tcfpo, 8));
    try testing.expectEqual(@as(u32, 0x1000), unit.read(ch0 + test_compare.off.gtccrb, 4));
}

test "a triangle reloads at the trough, not at the peak" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x8000);
    unit.write(ch0 + gpt.off.gtcr, 4, control(4));
    try testing.expect(until(&unit, gpt.status.tcfpo, 16));
    try testing.expectEqual(@as(u32, 0x1000), unit.read(ch0 + test_compare.off.gtccra, 4));
    try testing.expect(until(&unit, gpt.status.tcfpu, 16));
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a reloaded compare is the one the next cycle matches against" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    unit.tick();
    // GTCCRA was zero, which is unarmed, so nothing can have matched yet.
    try testing.expectEqual(@as(u32, 0), unit.read(ch0 + gpt.off.gtst, 4) & gpt.status.tcfa);
    try testing.expect(until(&unit, gpt.status.tcfa, 16));
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a channel that only parked a duty is not quiet" {
    var unit = gpt.Gpt.init();
    try testing.expect(unit.quiet());
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    try testing.expect(!unit.quiet());
}

test "a narrow store lands on GTBER's own lane" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + buf.off.gtber + 2, 1, 0x05);
    try testing.expectEqual(@as(u32, 0x0005_0000), unit.read(ch0 + buf.off.gtber, 4));
    try testing.expect(unit.read(ch0 + buf.off.gtber, 4) & buf.field.ccra_single != 0);
}
