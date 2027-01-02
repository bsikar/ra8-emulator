//! Tracks core-voltage-range vs PLL-selection brown-out hazards and surfaces
//! Cortex-M85 cache-active voltage-scaling hazards (`TN-RA*-A0151B/E`) recorded
//! by `vscr.Unit`.
//! Selection is not refused; violations are counted and reported.
const std = @import("std");

const vscr = @import("vscr.zig");

const chip_root = @import("../root.zig");

/// What the run did about voltage scaling: PLL brown-out lifts and cache-active
/// VSCR transitions.
pub const Watch = struct {
    /// The board's live voltage register, so the range and cache hazard count
    /// are read at the instant of each select rather than tracked twice.
    voltage: *const vscr.Unit,
    /// Selects of a source whose rate lifts CPUCLK0 past the threshold.
    lifts: u32 = 0,
    /// Those of them that happened with the high-voltage range still selected.
    brownouts: u32 = 0,

    pub fn init(voltage: *const vscr.Unit) Watch {
        return .{ .voltage = voltage };
    }

    pub fn quiet(self: *const Watch) bool {
        return self.lifts == 0 and self.voltage.cache_hazards == 0;
    }

    /// Count of VSCR transitions executed while CCR.{IC,DC} or
    /// MEMSYSCTL.MSCR.{ICACTIVE,DCACTIVE} was still active.
    pub fn cacheHazards(self: *const Watch) u32 {
        return self.voltage.cache_hazards;
    }

    /// True if any brown-out or cache-active voltage-scaling hazard occurred.
    pub fn hasHazard(self: *const Watch) bool {
        return self.brownouts != 0 or self.voltage.cache_hazards != 0;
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

const test_cache = chip_root.periph.cache;
const test_vscr = chip_root.periph.vscr;

const prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: prcr.Prcr,
    caches: test_cache.Cache,
    voltage: test_vscr.Unit,
    watch: hazard.Watch,

    fn init(self: *Fixture) void {
        self.protection = prcr.Prcr.init();
        self.caches = test_cache.Cache.init();
        self.voltage = test_vscr.Unit.init(&self.protection);
        self.watch = hazard.Watch.init(&self.voltage);
    }

    fn initWithCaches(self: *Fixture) void {
        self.protection = prcr.Prcr.init();
        self.caches = test_cache.Cache.init();
        self.voltage = test_vscr.Unit.initWithCaches(&self.protection, &self.caches);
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
    try std.testing.expectEqual(@as(u32, 0), f.watch.cacheHazards());
    try std.testing.expect(!f.watch.hasHazard());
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
    try std.testing.expect(f.watch.hasHazard());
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
    try std.testing.expect(!f.watch.hasHazard());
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

test "quiesceForVoltageScaling -> VSCR -> restoreAfterVoltageScaling keeps watch clean" {
    var f: Fixture = undefined;
    f.initWithCaches();

    // Firmware enables both caches on top of reset MSCR.{ICACTIVE,DCACTIVE}.
    f.caches.observeCcr(test_cache.geometry.ccr.both);

    // Quiesce: disable CCR.{IC,DC} and clear MSCR.{ICACTIVE,DCACTIVE}.
    const saved_mscr = f.caches.mscrActiveBits();
    f.caches.observeCcr(0);
    f.caches.observeMscr(f.caches.mscr & ~test_cache.geometry.mscr.cache_active_mask);

    // Transition VSCR and wait for VSCMTSF to clear.
    f.dropVoltage();
    var polls: u32 = 0;
    while (f.voltage.read(test_vscr.win_base, 4) & test_vscr.bit.vscmtsf != 0) : (polls += 1) {
        if (polls > 8) break;
    }
    try std.testing.expectEqual(@as(u32, 1), polls);

    // Restore MSCR active gates and L1 caches.
    f.caches.observeMscr(f.caches.mscr | saved_mscr);
    f.caches.observeCcr(test_cache.geometry.ccr.both);

    // Select PLL after voltage transition: zero brownouts and zero cache hazards.
    f.watch.selecting(true);
    try std.testing.expectEqual(@as(u32, 0), f.watch.cacheHazards());
    try std.testing.expectEqual(@as(u32, 0), f.watch.brownouts);
    try std.testing.expect(!f.watch.hasHazard());
}

test "cache-active VSCR transition surfaces through voltage_hazard.Watch" {
    var f: Fixture = undefined;
    f.initWithCaches();

    // Dropping voltage without clearing reset MSCR.{ICACTIVE,DCACTIVE} triggers hazard.
    f.dropVoltage();
    try std.testing.expect(!f.watch.quiet());
    try std.testing.expect(f.watch.hasHazard());
    try std.testing.expectEqual(@as(u32, 1), f.watch.cacheHazards());
}
