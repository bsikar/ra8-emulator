//! Whether a store into the SysTick window re-sizes the period the stretch
//! of execution in flight was cut from.
//!
//! Its own file because it is a decision, not a counter. `clocks.zig` holds
//! the time bases and charges them; this holds the one rule that says when a
//! stretch has to end early, and it needs no state at all to say so. The
//! engine cuts each stretch from the period armed when the stretch begins,
//! so a store that arms or re-sizes the period mid-stretch leaves the rest
//! of that stretch cut from a period the firmware has already replaced.
//!
//! A pure function over four words, so it is tested without an engine or a
//! clock: `src/chip/core/cpu/systick_cut.zig` is the only caller and it supplies
//! them straight from the bus.
const std = @import("std");

const clocks = @import("clocks.zig");
const memmap = @import("../core/memmap.zig");

const chip_root = @import("../root.zig");

/// What a store into the SysTick window means for the stretch in flight.
pub const Observed = enum { none, rearm };

/// Does this store re-size the period the stretch in flight was cut from?
///
/// `offset` and `word` are the store, `csr` and `rvr` the two registers as
/// they stand before it lands.
///
/// A RELOAD is only interesting while the counter runs. With the counter
/// stopped the period is zero either way, so the reload can be staged as
/// freely as the driver likes and nothing is owed; it is the store that
/// STARTS the counter which ends a stretch, and by then the reload beside it
/// is the one that will govern. `ra8_systick_configure` writes the reload,
/// then the counter, then the control word, which is exactly that order.
///
/// A RE-ARM while running is the retune path (`ra8_threadx_systick_retune`
/// reprogrammes SYST_RVR off the live CPUCLK0), and it ends a stretch only
/// when the reload actually moves: writing the same reload back leaves the
/// period where it was.
///
/// STOPPING the counter is deliberately not one of these. A stretch cut from
/// a period is never wider than the period, so finishing it swallows
/// nothing; the next one widens on its own once nothing is armed.
pub fn observe(offset: u32, word: u32, csr: u32, rvr: u32) Observed {
    const running = csr & clocks.csr_enable != 0;
    if (offset == memmap.syst.rvr) {
        if (!running) return .none;
        if (word & clocks.counter_mask == rvr & clocks.counter_mask) return .none;
        return .rearm;
    }
    if (offset == memmap.syst.csr) {
        if (running) return .none;
        if (word & clocks.csr_enable == 0) return .none;
        if (rvr & clocks.counter_mask == 0) return .none;
        return .rearm;
    }
    return .none;
}

const test_memmap = chip_root.core.memmap;

const mod = @This();

const test_clocks = chip_root.periph.clocks;

const test_Observed = mod.Observed;

const test_observe = mod.observe;

const test_csr_enable = test_clocks.csr_enable;

const csr_tickint = test_clocks.csr_tickint;

test "starting the counter ends the stretch, because the period it arms is narrower than it" {
    // The arming store the whole hook exists for: `ra8_systick_configure`
    // stages the reload with the counter stopped, then sets ENABLE, and the
    // stretch in flight was cut when nothing was armed.
    try std.testing.expectEqual(
        test_Observed.rearm,
        test_observe(test_memmap.syst.csr, test_csr_enable | csr_tickint, 0, 8_399),
    );
}

test "staging a reload with the counter stopped ends nothing" {
    // Period is zero either way, so nothing is swallowed and the driver can
    // stage the reload as freely as it likes.
    try std.testing.expectEqual(test_Observed.none, test_observe(test_memmap.syst.rvr, 8_399, 0, 0));
}

test "starting a counter with a zero reload ends nothing" {
    // A zero reload never wraps, so the boundary cannot be narrowed by it.
    try std.testing.expectEqual(test_Observed.none, test_observe(test_memmap.syst.csr, test_csr_enable, 0, 0));
}

test "re-arming a running counter with a new reload ends the stretch" {
    // The retune path: ra8_threadx_systick_retune reprogrammes SYST_RVR off
    // the live CPUCLK0 while the kernel tick is already running.
    try std.testing.expectEqual(
        test_Observed.rearm,
        test_observe(test_memmap.syst.rvr, 999_999, test_csr_enable | csr_tickint, 8_399),
    );
}

test "writing the same reload back leaves the period where it was" {
    try std.testing.expectEqual(
        test_Observed.none,
        test_observe(test_memmap.syst.rvr, 8_399, test_csr_enable, 8_399),
    );
}

test "the reload comparison is the 24-bit field, not the word" {
    // SYST_RVR is 24 bits; the bits above it are not the reload, so a store
    // that only changes them changes no period.
    try std.testing.expectEqual(
        test_Observed.none,
        test_observe(test_memmap.syst.rvr, 0xFF00_0000 | 8_399, test_csr_enable, 8_399),
    );
}

test "a control store that keeps the counter running ends nothing" {
    // Folding TICKINT in mid-run does not re-size anything, and the stretch
    // in flight was already cut from this period.
    try std.testing.expectEqual(
        test_Observed.none,
        test_observe(test_memmap.syst.csr, test_csr_enable | csr_tickint, test_csr_enable, 8_399),
    );
}

test "stopping the counter ends nothing, because a stretch cut from a period swallows none" {
    try std.testing.expectEqual(test_Observed.none, test_observe(test_memmap.syst.csr, 0, test_csr_enable, 8_399));
}

test "a store anywhere else in the window ends nothing" {
    // SYST_CVR is written by the model at every boundary and by a driver
    // restarting a period, and neither changes how wide the period is.
    try std.testing.expectEqual(test_Observed.none, test_observe(test_memmap.syst.cvr, 0, test_csr_enable, 8_399));
    try std.testing.expectEqual(test_Observed.none, test_observe(test_memmap.syst.calib, 0, test_csr_enable, 8_399));
}
