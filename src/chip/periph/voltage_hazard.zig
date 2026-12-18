//! The brown-out hazard between the core voltage range and the clock the tree
//! is about to run on: step 2 of ra8_cgc.c's bring-up, watched rather than
//! enforced.
//!
//! vscr.zig models the register and says outright that it records "which range
//! was selected, not what the core would have survived". pll.zig says the same
//! from the other side: the voltage range is "a brown-out hazard rather than a
//! rule the clock registers enforce, so it belongs to whatever models the
//! consequence". This file is that consequence, and it is deliberately the
//! only place in the tree that joins the two.
//!
//! WHY IT CANNOT BE A REFUSAL. ra8_cgc.c's own step 2 doc comment is explicit
//! about what silicon does when the order is wrong: "without it, the PLL
//! writes succeed but the chip browns out as soon as CPUCLK0 lifts past the
//! high-voltage threshold". So every store lands. There is no dropped write to
//! model, no status flag to raise, and a model that refused the select would be
//! inventing a protection the part does not have. What there is instead is a
//! run that comes up looking perfect in the emulator and dies on the bench, so
//! the only useful thing an emulator can do is say the order was wrong.
//!
//! WHERE THE LINE IS DRAWN. The trigger is the CLOCK LIFT, not the PLL
//! configuration: the writes succeed, and the brown-out arrives when CPUCLK0
//! actually rises, which on this part is the SCKSCR switch onto a PLL. So this
//! watches selects, and sysclk.zig calls in on every one of them with whether
//! the source about to drive the tree is a PLL (Source.liftsCore). The
//! ordering the driver keeps is visible in internal_cgc_init_protected:
//! internal_set_vscr_not_high_v runs second, the SCKSCR store onto PLL1 runs
//! last, and everything in between happens with the core already in the
//! not-high-voltage range.
//!
//! DELIBERATELY NOT MODELLED. No threshold and no rate: nothing in the tree
//! records the frequency at which the high-voltage range stops being safe, so
//! this file does not pretend to compare one. It knows only that a PLL source
//! is what lifts CPUCLK0 far enough for step 2 to matter, which is the whole
//! of what the driver's eleven-step preamble claims. A run that never touches
//! VSCR and never selects a PLL is silent here, and so is one that got the
//! order right.
const std = @import("std");

const vscr = @import("vscr.zig");

const chip_root = @import("../root.zig");

/// What the run did about step 2, counted at the moment of each clock select.
pub const Watch = struct {
    /// The board's live voltage register, so the range is read at the instant
    /// of the select rather than tracked twice.
    voltage: *const vscr.Unit,
    /// Selects of a source whose rate lifts CPUCLK0 past the threshold.
    lifts: u32 = 0,
    /// Those of them that happened with the high-voltage range still selected.
    brownouts: u32 = 0,

    pub fn init(voltage: *const vscr.Unit) Watch {
        return .{ .voltage = voltage };
    }

    pub fn quiet(self: *const Watch) bool {
        return self.lifts == 0;
    }

    /// Take one clock select. `lifts_core` is whether the source about to
    /// drive the tree is one that raises CPUCLK0 past the high-voltage
    /// threshold; a select that does not is not a hazard and is not counted.
    /// The select lands either way: see the header.
    pub fn selecting(self: *Watch, lifts_core: bool) void {
        if (!lifts_core) return;
        self.lifts +%= 1;
        if (self.voltage.range() == .high_voltage) self.brownouts +%= 1;
    }
};

const hazard = @This();

const test_vscr = chip_root.periph.vscr;

const prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: prcr.Prcr,
    voltage: test_vscr.Unit,
    watch: hazard.Watch,

    fn init(self: *Fixture) void {
        self.protection = prcr.Prcr.init();
        self.voltage = test_vscr.Unit.init(&self.protection);
        self.watch = hazard.Watch.init(&self.voltage);
    }

    fn unlock(self: *Fixture) void {
        self.protection.write(prcr.win_base, 2, prcr.unlockWord(test_vscr.guard));
    }

    /// Step 2: drop the core out of the high-voltage range.
    fn dropVoltage(self: *Fixture) void {
        self.unlock();
        self.voltage.write(test_vscr.win_base, 4, test_vscr.bit.vscm);
    }
};

test "an untouched watch stays out of the report" {
    var f: Fixture = undefined;
    f.init();
    try std.testing.expect(f.watch.quiet());
    try std.testing.expectEqual(@as(u32, 0), f.watch.lifts);
    try std.testing.expectEqual(@as(u32, 0), f.watch.brownouts);
}

test "a select that does not lift the core is not a hazard" {
    var f: Fixture = undefined;
    f.init();
    f.watch.selecting(false);
    f.watch.selecting(false);
    try std.testing.expect(f.watch.quiet());
    try std.testing.expectEqual(@as(u32, 0), f.watch.lifts);
}

test "a PLL select with the high-voltage range still selected is the brown-out" {
    var f: Fixture = undefined;
    f.init();
    f.watch.selecting(true);
    try std.testing.expect(!f.watch.quiet());
    try std.testing.expectEqual(@as(u32, 1), f.watch.lifts);
    try std.testing.expectEqual(@as(u32, 1), f.watch.brownouts);
}

test "the driver's order leaves the lift counted and the hazard clear" {
    var f: Fixture = undefined;
    f.init();
    f.dropVoltage();
    try std.testing.expectEqual(test_vscr.Range.not_high_voltage, f.voltage.range());
    f.watch.selecting(true);
    try std.testing.expectEqual(@as(u32, 1), f.watch.lifts);
    try std.testing.expectEqual(@as(u32, 0), f.watch.brownouts);
}

test "the range is read at the instant of each select, not once" {
    var f: Fixture = undefined;
    f.init();
    f.watch.selecting(true);
    f.dropVoltage();
    f.watch.selecting(true);
    try std.testing.expectEqual(@as(u32, 2), f.watch.lifts);
    try std.testing.expectEqual(@as(u32, 1), f.watch.brownouts);
}

test "a store VSCR never took leaves the core in the high-voltage range" {
    var f: Fixture = undefined;
    f.init();
    // No unlock, so PRC0 is shut and the store is discarded.
    f.voltage.write(test_vscr.win_base, 4, test_vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), f.voltage.dropped_locked);
    f.watch.selecting(true);
    try std.testing.expectEqual(@as(u32, 1), f.watch.brownouts);
}
