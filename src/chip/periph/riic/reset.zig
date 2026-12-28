//! ICE and IICRST: which accesses the interface answers, and when (HUM Ch
//! 39.2.1 "ICCR1 : I2C Bus Control Register 1", p 2369, and the open sequence
//! in HUM Ch 39.3.2, p 2395).
//!
//! Two bits in ICCR1, two different jobs, and the model used to run them
//! together. ICE powers the register file: with it clear the block answers
//! nothing, which is the real "the firmware never enabled this" case worth
//! counting. IICRST holds the transfer machine in an internal reset: the bus
//! goes idle and no condition can be issued, but THE REGISTERS ARE STILL
//! THERE AND STILL WRITABLE.
//!
//! That distinction is not a nicety, it is the whole point of the reset. HUM
//! Ch 39.3.2 has the driver hold IICRST, set ICE, program the bit rate and
//! the function bits, and only then release the reset, because those are the
//! registers that may not be moved while the machine is running.
//! ra8_hal/i2c_config.zig walks exactly that sequence and says so by page:
//!
//!     reg->ICCR1 = 0;                     // ICE 0, IICRST 0
//!     reg->ICCR1 = iicrst;                // hold the reset
//!     reg->ICCR1 = iicrst | ice;          // power it, still held
//!     reg->ICMR1 = cks << pos;            //   <- CKS divider
//!     reg->ICBRL = brl;                   //   <- bit rate, low half
//!     reg->ICBRH = brh;                   //   <- bit rate, high half
//!     reg->ICFER = icfer;                 //   <- function enables
//!     reg->ICCR1 = ice;                   // release
//!
//! Gating register access on "ICE set AND IICRST clear" refused all four of
//! those stores, which is every setting the sequence exists to program. The
//! channel then ran on whatever the shadow happened to hold and the run
//! reported the four as accesses to a disabled interface, blaming the
//! firmware for following the manual.
//!
//! So: ICE alone decides whether an access is answered, and IICRST decides
//! whether the BUS can move. Only the registers that move it are refused
//! while the reset is held; configuration takes its ordinary path, keeping
//! the rules that do not depend on the bus (ICMR3's ACKWP write protection,
//! the target addresses in SARLn), which is what the driver came to do.
const std = @import("std");

const flag = @import("flags.zig");

const chip_root = @import("../../root.zig");

/// ICE set: the register file answers. This is the gate an access passes
/// before anything else, and failing it is the genuine uninitialised case.
pub fn powered(setup: u8) bool {
    return setup & flag.iccr1.ice != 0;
}

/// ICE set and IICRST clear: the transfer machine is out of reset, so a
/// START can be issued and a byte can be clocked.
pub fn running(setup: u8) bool {
    return powered(setup) and setup & flag.iccr1.iicrst == 0;
}

/// The registers that move the bus rather than describe it. Everything else
/// in the window is configuration a driver is meant to program while the
/// reset is held, so only these two are refused during it.
fn movesBus(offset: u32) bool {
    return offset == flag.reg.iccr2 or offset == flag.reg.icdrt or
        offset == flag.reg.icdrr;
}

/// What an access to a register other than ICCR1 may do.
pub const Verdict = enum {
    /// The access goes through the ordinary path. Either the block is
    /// running, or it is held in reset and this register is configuration,
    /// which is exactly what the driver is in that window to program.
    answer,
    /// ICE clear: nothing is there to answer.
    unpowered,
    /// Powered, but IICRST holds the machine and this register moves the bus.
    held,
};

/// The one decision both the read and the write path make before anything
/// else, so the two cannot drift apart.
pub fn verdict(setup: u8, offset: u32) Verdict {
    if (!powered(setup)) return .unpowered;
    if (running(setup)) return .answer;
    return if (movesBus(offset)) .held else .answer;
}

const testing = std.testing;

const rst = chip_root.periph.riic.reset;

const test_flag = chip_root.periph.riic.flags;

const test_ice = test_flag.iccr1.ice;

const test_iicrst = test_flag.iccr1.iicrst;

test "ICE clear leaves the register file unpowered" {
    try testing.expect(!rst.powered(0));
    try testing.expect(!rst.powered(test_iicrst));
}

test "ICE set powers the register file whatever the reset says" {
    try testing.expect(rst.powered(test_ice));
    try testing.expect(rst.powered(test_ice | test_iicrst));
}

test "the machine runs only with ICE set and the reset released" {
    try testing.expect(rst.running(test_ice));
    try testing.expect(!rst.running(test_ice | test_iicrst));
    try testing.expect(!rst.running(test_iicrst));
    try testing.expect(!rst.running(0));
}

test "only the registers that move the bus are held" {
    try testing.expect(rst.movesBus(test_flag.reg.iccr2));
    try testing.expect(rst.movesBus(test_flag.reg.icdrt));
    try testing.expect(rst.movesBus(test_flag.reg.icdrr));
}

test "the bit rate and mode registers do not move the bus" {
    try testing.expect(!rst.movesBus(test_flag.reg.icmr1));
    try testing.expect(!rst.movesBus(test_flag.reg.icbrl));
    try testing.expect(!rst.movesBus(test_flag.reg.icbrh));
    try testing.expect(!rst.movesBus(test_flag.reg.icfer));
}

test "an unpowered access is answered by nobody" {
    try testing.expectEqual(rst.Verdict.unpowered, rst.verdict(0, test_flag.reg.icmr1));
    try testing.expectEqual(rst.Verdict.unpowered, rst.verdict(test_iicrst, test_flag.reg.iccr2));
}

test "a running block answers every register through the transfer path" {
    try testing.expectEqual(rst.Verdict.answer, rst.verdict(test_ice, test_flag.reg.iccr2));
    try testing.expectEqual(rst.Verdict.answer, rst.verdict(test_ice, test_flag.reg.icbrl));
}

test "the open sequence programs the bit rate while the reset is held" {
    // HUM Ch 39.3.2: ICE and IICRST both set is exactly when CKS, ICBRL,
    // ICBRH and ICFER are written, so all four have to land. They take the
    // ordinary path, which is what keeps ICMR3's ACKWP rule in force here.
    const held = test_ice | test_iicrst;
    try testing.expectEqual(rst.Verdict.answer, rst.verdict(held, test_flag.reg.icmr1));
    try testing.expectEqual(rst.Verdict.answer, rst.verdict(held, test_flag.reg.icbrl));
    try testing.expectEqual(rst.Verdict.answer, rst.verdict(held, test_flag.reg.icbrh));
    try testing.expectEqual(rst.Verdict.answer, rst.verdict(held, test_flag.reg.icfer));
}

test "the bus stays held even though the settings land" {
    const held = test_ice | test_iicrst;
    try testing.expectEqual(rst.Verdict.held, rst.verdict(held, test_flag.reg.iccr2));
    try testing.expectEqual(rst.Verdict.held, rst.verdict(held, test_flag.reg.icdrt));
    try testing.expectEqual(rst.Verdict.held, rst.verdict(held, test_flag.reg.icdrr));
}
