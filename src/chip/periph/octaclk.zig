//! OCTACLK stability check for OSPI module-stop release (HUM Ch 11.2.7 Note 3).
//!
//! MSTPB16/MSTPB17 must be released after OCTACKCR completes an SREQ -> SRDY ->
//! SREQ-clear handshake (`ckcr.zig`). OCTACKCR resets to 0x01 (un-handshaken).
//! Early release is allowed on MSTPCRB but stalls the OSPI manual-command
//! engine (CDCTL0.TRREQ never retires).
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
