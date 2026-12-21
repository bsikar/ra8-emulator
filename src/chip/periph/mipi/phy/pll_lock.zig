//! D-PHY PLL stop bit (DPHYPLOCR.PLLSTP, b0, reset = 1, HUM Ch 64.2.3 p 3824).
//!
//! DPHYPLFCR (HUM Ch 64.2.2) and DPHYESCCR (HUM Ch 64.2.4) only accept writes
//! while PLLSTP = 1. Writes while running (PLLSTP = 0) are dropped and counted.
const std = @import("std");

const status = @import("status.zig");

const chip_root = @import("../../../root.zig");

/// DPHYPLOCR out of reset: the PLL is stopped.
pub const plocr_reset: u32 = status.pll_control.pllstp;

/// The gate on the two PLL coefficient registers.
pub const Locked = struct {
    /// Stores dropped because the PLL was still running.
    ignored: u32 = 0,

    /// Does a store to DPHYPLFCR or DPHYESCCR carry? Only with the PLL
    /// stopped. A refused store is counted and changes nothing, so the
    /// driver can come back after stopping the PLL.
    pub fn takes(self: *Locked, plocr: u32) bool {
        if (status.running(plocr)) {
            self.ignored +%= 1;
            return false;
        }
        return true;
    }

    pub fn quiet(self: *const Locked) bool {
        return self.ignored == 0;
    }
};

const lock = @This();

const test_status = chip_root.periph.mipi.phy.status;

test "the PLL is stopped out of reset" {
    try std.testing.expectEqual(test_status.pll_control.pllstp, lock.plocr_reset);
    try std.testing.expect(!test_status.running(lock.plocr_reset));
}

test "a store carries while the PLL is stopped" {
    var gate = lock.Locked{};
    try std.testing.expect(gate.takes(test_status.pll_control.pllstp));
    try std.testing.expectEqual(@as(u32, 0), gate.ignored);
    try std.testing.expect(gate.quiet());
}

test "a store made with the PLL running is dropped and counted" {
    var gate = lock.Locked{};
    try std.testing.expect(!gate.takes(0));
    try std.testing.expect(!gate.takes(0));
    try std.testing.expectEqual(@as(u32, 2), gate.ignored);
    try std.testing.expect(!gate.quiet());
}

test "only PLLSTP decides, not the rest of DPHYPLOCR" {
    var gate = lock.Locked{};
    try std.testing.expect(gate.takes(0xFFFF_FFFF));
    try std.testing.expect(!gate.takes(0xFFFF_FFFE));
    try std.testing.expectEqual(@as(u32, 1), gate.ignored);
}
