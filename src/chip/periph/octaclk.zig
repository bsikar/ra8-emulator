//! OCTACLK: the clock the OSPI module-stop bits have to wait for.
//!
//! HUM Ch 11.2.7 "MSTPCRB" Note 3 (p 444) says MSTPB16 and MSTPB17, the two
//! per-instance OSPI module-stop bits, must be written AFTER the OCTACLK is
//! stable. ra8_system_regs.h quotes that note against OCTACKCR and names the
//! SREQ -> SRDY -> SREQ-clear handshake as "the documented way to confirm
//! stability"; ra8_xspi.c's block-level clock init carries the same citation
//! and is headed "run BEFORE the first MSTP release".
//!
//! It is not a prohibition with an unstated consequence. ra8_xspi.c records
//! what happens when the order is wrong, from the bench rather than from the
//! manual: without the handshake "the OSPI manual-command engine's internal
//! state machine cannot retire CDCTL0.TRREQ after the first CDBUF[0].CDT
//! write", and the symptom seen on HIL is every ra8_xspi_flash_* operation
//! surfacing as k_ra8_err_hw_timeout on CMDCMP, with flash_journal's
//! g_fj_match and g_fj_mismatch both reading 0 across the 5 s memprobe
//! window. So the release is not refused here: MSTPCRB takes the store the
//! way it always did, and the engine it uncovered is the thing that does not
//! work.
//!
//! OCTACKCR resets to 0x01, MOCO selected and never handshaken, so out of
//! reset the clock is NOT stable however much MOCO is running: what this
//! asks is whether the handshake has been driven, not what source is picked.
//! src/chip/periph/ckcr.zig already models that handshake for all seven selects,
//! and one completed SREQ round on OCTACKCR is what makes the clock stable.
//! The state is read live off that model rather than copied, so a handshake
//! driven after an early release still counts for the next one.
//!
//! NOT MODELLED, AND NOT GUESSED: how far the wedge reaches. The one bench
//! symptom recorded is the manual-command engine, so that is all that stalls
//! here. Memory-mapped reads through the XSPI window, the second command
//! slot, and the calibration path are left alone, because nothing in this
//! tree says what they do. Nor does the wedge clear: nothing written down
//! says a late handshake un-sticks an engine that already came up wrong, so
//! once a run has released early it stays reported that way.
const std = @import("std");

const ckcr = @import("ckcr.zig");

const chip_root = @import("../root.zig");

/// OCTACKCR, the select whose handshake declares OCTACLK stable.
const select_address: u32 = 0x4001_E075;

/// MSTPCRB is register index 1 of MSTPCRA..E.
pub const ospi_register: usize = 1;

/// MSTPB16 and MSTPB17, the two per-instance OSPI module-stop bits.
pub const ospi_bits: u32 = (1 << 16) | (1 << 17);

/// Whether the OSPI came out of module stop on a clock that was ready.
pub const Octa = struct {
    /// The board's live clock-select model, not a copy of it.
    clocks: *const ckcr.Ckcr,
    /// Releases of MSTPB16/B17 made before the handshake had completed.
    early_releases: u32 = 0,
    /// Set by the first such release and never cleared.
    wedged: bool = false,

    pub fn init(clocks: *const ckcr.Ckcr) Octa {
        return .{ .clocks = clocks };
    }

    pub fn quiet(self: *const Octa) bool {
        return self.early_releases == 0;
    }

    /// True once OCTACKCR has completed one SREQ -> SRDY -> SREQ-clear round.
    pub fn stable(self: *const Octa) bool {
        return self.clocks.completed(select_address) != 0;
    }

    /// One of the OSPI module-stop bits has just gone from stopped to
    /// running. On a clock nobody declared stable, the block is uncovered
    /// with its command engine unable to retire TRREQ.
    pub fn release(self: *Octa) void {
        if (self.stable()) return;
        self.early_releases +%= 1;
        self.wedged = true;
    }
};

const test_ckcr = chip_root.periph.ckcr;

const octaclk = @This();

const prcr = chip_root.periph.prcr;

/// OCTACKCR's own window, unlocked, with the select sitting at its reset
/// value: MOCO picked and no handshake behind it.
fn openClocks(protection: *prcr.Prcr) test_ckcr.Ckcr {
    protection.* = prcr.Prcr.init();
    protection.write(prcr.win_base, 2, prcr.key.value | prcr.group.cgc);
    return test_ckcr.Ckcr.init(protection);
}

/// SREQ up, SRDY read back, SREQ down: the round HUM Ch 11.2.7 Note 3 calls
/// the documented way to confirm OCTACLK is stable.
fn handshake(clocks: *test_ckcr.Ckcr) void {
    const at = octaclk.select_address;
    clocks.write(at, 1, test_ckcr.field.sreq);
    _ = clocks.read(at, 1);
    clocks.write(at, 1, 0);
}

test "out of reset the OCTACLK is not stable, whatever source is selected" {
    var protection = prcr.Prcr.init();
    var clocks = openClocks(&protection);
    const unit = octaclk.Octa.init(&clocks);
    try std.testing.expect(!unit.stable());
}

test "one completed handshake makes the clock stable" {
    var protection = prcr.Prcr.init();
    var clocks = openClocks(&protection);
    var unit = octaclk.Octa.init(&clocks);
    handshake(&clocks);
    try std.testing.expect(unit.stable());
    unit.release();
    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.wedged);
}

test "a release before the handshake is counted and wedges the engine" {
    var protection = prcr.Prcr.init();
    var clocks = openClocks(&protection);
    var unit = octaclk.Octa.init(&clocks);
    unit.release();
    try std.testing.expectEqual(@as(u32, 1), unit.early_releases);
    try std.testing.expect(unit.wedged);
    try std.testing.expect(!unit.quiet());
}

test "a handshake after an early release does not un-wedge the run" {
    var protection = prcr.Prcr.init();
    var clocks = openClocks(&protection);
    var unit = octaclk.Octa.init(&clocks);
    unit.release();
    handshake(&clocks);
    try std.testing.expect(unit.stable());
    try std.testing.expect(unit.wedged);
    unit.release();
    try std.testing.expectEqual(@as(u32, 1), unit.early_releases);
}

test "the watch reads the selects live rather than copying them" {
    var protection = prcr.Prcr.init();
    var clocks = openClocks(&protection);
    const unit = octaclk.Octa.init(&clocks);
    try std.testing.expect(!unit.stable());
    handshake(&clocks);
    try std.testing.expect(unit.stable());
}
