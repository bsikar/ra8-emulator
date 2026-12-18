//! RCR4.RCKSEL, the RTC count source, and the one ordering rule the driver's
//! own bring-up depends on.
//!
//! RCR4 sits at +0x28 in the RTC window (ra8_rtc_regs.h, which also records
//! that there is no RCR3 on this part and that +0x26 is reserved). Bit 0 is
//! RCKSEL: 0 selects the 32.768 kHz sub-clock crystal, 1 the internal LOCO
//! (ra8_rtc.h, k_ra8_rtc_clk_subclock and k_ra8_rtc_clk_loco, which the
//! driver stores into the register unchanged).
//!
//! The whole register was a plain shadow here: a store landed, a load read
//! it back, and nothing else. So a run could not say which source the
//! firmware had picked, and could not tell a bring-up that picked one from
//! a bring-up that never did.
//!
//! THE RULE. ra8_rtc_clock_init writes RCR4 first, before anything else in
//! the block, and says why: "HUM Ch 26.2.23 RCR4 p 1236 -- RCKSEL selects
//! the count source. It must be set once before the initial RTC register
//! settings." The initial settings end at the software reset, which the
//! same function reaches last and which "initializes the prescaler and
//! count registers against the live count source" (HUM Ch 26.2.21 p 1233).
//! So the reset is the boundary this model can see: a source selected
//! before it is the driver's order, and a source selected after it is a
//! source swapped under a prescaler already initialised against the other
//! one.
//!
//! COUNTED, NOT REFUSED, the same discipline frequency.zig states for
//! its own two rules: the manual page in this tree names the precondition
//! and does not say what the part does to a driver that ignores it, and
//! inventing a refusal would put words in its mouth. The byte still lands.
//!
//! NOT MODELLED, AND NOT GUESSED: the six-clock settle. ra8_rtc.c waits
//! k_ra8_rtc_clk_six_clocks_ms after the RCKSEL store because HUM Ch 26.3.2
//! p 1243 asks for at least six clocks of the count source, but this model
//! counts a second of its own rather than running a 32.768 kHz source, so
//! it has no clock to count six of. The bits above RCKSEL stay shadow too:
//! the header calls the register "count source / mode" and gives no
//! encoding for a mode field.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Bit 0 of RCR4, the count source select.
const rcksel: u8 = 0x01;

/// What RCKSEL picks (ra8_rtc.h).
pub const Source = enum(u1) {
    subclock = 0,
    loco = 1,

    pub fn name(self: Source) []const u8 {
        return switch (self) {
            .subclock => "sub-clock",
            .loco => "LOCO",
        };
    }
};

/// The count source the run was given, and what it made of the order.
pub const Select = struct {
    /// Whether RCKSEL has been written at all.
    chosen: bool = false,

    /// What the last store selected. Reset leaves the sub-clock selected,
    /// which is RCKSEL's own reset value.
    source: Source = .subclock,

    /// Whether the initial register settings are in, which this model reads
    /// as the software reset having been performed.
    settled: bool = false,

    /// RCKSEL stores that landed after the initial settings were in.
    late: u32 = 0,

    /// Software resets asked for with no count source ever selected.
    unsourced: u32 = 0,

    /// Take an RCR4 store. The byte lands either way; this only judges it.
    pub fn select(self: *Select, byte: u8) void {
        if (self.settled) self.late +%= 1;
        self.source = if (byte & rcksel != 0) .loco else .subclock;
        self.chosen = true;
    }

    /// The software reset that ends the initial settings.
    pub fn initialise(self: *Select) void {
        if (!self.chosen) self.unsourced +%= 1;
        self.settled = true;
    }

    /// Nothing worth a line in the report.
    pub fn quiet(self: *const Select) bool {
        return !self.chosen and self.late == 0 and self.unsourced == 0;
    }
};

const rtc = chip_root.periph.rtc;

const test_source = @This();

fn store(unit: *rtc.Rtc, offset: u32, byte: u8) void {
    unit.write(rtc.win_base + offset, 1, byte);
}

test "RCKSEL picks the count source out of the byte the store carries" {
    var select = test_source.Select{};
    try std.testing.expect(select.quiet());
    try std.testing.expectEqual(test_source.Source.subclock, select.source);

    select.select(test_source.rcksel);
    try std.testing.expectEqual(test_source.Source.loco, select.source);
    try std.testing.expect(select.chosen);
    try std.testing.expect(!select.quiet());

    select.select(0);
    try std.testing.expectEqual(test_source.Source.subclock, select.source);
}

test "a source selected before the initial settings is the driver's order" {
    var select = test_source.Select{};
    select.select(test_source.rcksel);
    select.initialise();
    try std.testing.expectEqual(@as(u32, 0), select.late);
    try std.testing.expectEqual(@as(u32, 0), select.unsourced);
}

test "a source selected after the initial settings is counted" {
    var select = test_source.Select{};
    select.select(0);
    select.initialise();
    select.select(test_source.rcksel);
    try std.testing.expectEqual(@as(u32, 1), select.late);
    // The byte still lands: the source really is the LOCO now.
    try std.testing.expectEqual(test_source.Source.loco, select.source);
}

test "a reset with no source ever selected is counted" {
    var select = test_source.Select{};
    select.initialise();
    try std.testing.expectEqual(@as(u32, 1), select.unsourced);
    try std.testing.expect(!select.chosen);
    try std.testing.expect(!select.quiet());
}

test "the source names itself for the report" {
    try std.testing.expectEqualStrings("sub-clock", test_source.Source.subclock.name());
    try std.testing.expectEqualStrings("LOCO", test_source.Source.loco.name());
}

test "the RTC takes RCR4 through the select and still reads it back" {
    var unit = rtc.Rtc.init();
    store(&unit, rtc.off.rcr4, test_source.rcksel);
    try std.testing.expectEqual(test_source.Source.loco, unit.count_source.source);
    try std.testing.expectEqual(@as(u32, test_source.rcksel), unit.read(rtc.win_base + rtc.off.rcr4, 1));
    try std.testing.expect(!unit.quiet());
}

test "the driver's own clock bring-up order is quiet on both rules" {
    var unit = rtc.Rtc.init();
    // RCR4 first, then the prescaler stop, then the software reset.
    store(&unit, rtc.off.rcr4, 0);
    store(&unit, rtc.off.rcr2, 0);
    store(&unit, rtc.off.rcr2, chip_root.periph.rtc.reset.mask.reset);
    try std.testing.expectEqual(@as(u32, 0), unit.count_source.late);
    try std.testing.expectEqual(@as(u32, 0), unit.count_source.unsourced);
    try std.testing.expect(unit.count_source.settled);
}

test "a bring-up that skips RCR4 is counted at the reset" {
    var unit = rtc.Rtc.init();
    store(&unit, rtc.off.rcr2, chip_root.periph.rtc.reset.mask.reset);
    try std.testing.expectEqual(@as(u32, 1), unit.count_source.unsourced);
    // And swapping the source afterwards is the late store.
    store(&unit, rtc.off.rcr4, test_source.rcksel);
    try std.testing.expectEqual(@as(u32, 1), unit.count_source.late);
}
