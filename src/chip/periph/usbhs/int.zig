//! INTSTS0's summary bits: the mask a dispatching driver reads before it looks
//! at any per-pipe status register.
//!
//! ra8_usb_irq.c's ra8_usb_dispatch reads INTSTS0 once, W0C-acks only the bits
//! it saw, and hands that same value to the registered callback, which is what
//! then goes on to read BRDYSTS or BEMPSTS. So a driver on that path never
//! reaches a per-pipe register until the summary bit above it is up.
//!
//! These are LATCHES, not a live OR of the status registers, and that is the
//! whole point: the dispatcher acks what it read and expects the ack to stick.
//! A computed bit would re-raise itself the instant the ack landed and the
//! driver would dispatch the same packet forever. dev keeps the same shape,
//! event bits in the shadow set explicitly (board_usb_dev.c).
//!
//! NOT MODELLED, AND NOT GUESSED: the rest of INTSTS0. NRDY has no source here
//! because nothing in this model raises NRDYSTS. CTSQ, DVSQ, VBSTS and VALID
//! are the device role's fields, and dev composes them in a separate USBFS
//! device model (board_usb_dev.c's priv_usb_intsts0) that has a host on the
//! other side of the bus to drive them. This is the host controller, where a
//! SETUP is something the firmware sends rather than receives, so VALID in
//! particular is correctly clear rather than missing.

const std = @import("std");

const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

/// The latched half of INTSTS0.
pub const Summary = struct {
    bits: u16 = 0,

    /// A pipe has an answer standing.
    pub fn ready(self: *Summary) void {
        self.bits |= regs.int0.brdy;
    }

    /// A staged buffer has gone out.
    pub fn empty(self: *Summary) void {
        self.bits |= regs.int0.bemp;
    }

    pub fn value(self: *const Summary) u16 {
        return self.bits;
    }

    /// W0C: a written zero clears its bit, a written one preserves it.
    pub fn ack(self: *Summary, written: u16) void {
        self.bits &= written;
    }

    /// A bus reset drops the packets, so it drops the bits that named them.
    pub fn busReset(self: *Summary) void {
        self.bits &= ~(regs.int0.brdy | regs.int0.bemp);
    }
};

const test_regs = chip_root.periph.usbhs.regs;

const usbhs_int = @This();

test "a fresh summary names nothing" {
    var summary = usbhs_int.Summary{};
    try std.testing.expectEqual(@as(u16, 0), summary.value());
}

test "ready and empty are separate bits" {
    var summary = usbhs_int.Summary{};
    summary.ready();
    try std.testing.expect(summary.value() & test_regs.int0.brdy != 0);
    try std.testing.expect(summary.value() & test_regs.int0.bemp == 0);
    summary.empty();
    try std.testing.expect(summary.value() & test_regs.int0.bemp != 0);
}

test "raising twice latches once" {
    var summary = usbhs_int.Summary{};
    summary.ready();
    const once = summary.value();
    summary.ready();
    try std.testing.expectEqual(once, summary.value());
}

test "a written zero clears its bit and a written one preserves it" {
    var summary = usbhs_int.Summary{};
    summary.ready();
    summary.empty();
    // ra8_usb_dispatch acks only the bits it read.
    summary.ack(~test_regs.int0.brdy);
    try std.testing.expectEqual(@as(u16, 0), summary.value() & test_regs.int0.brdy);
    try std.testing.expect(summary.value() & test_regs.int0.bemp != 0);
}

test "an ack of all ones clears nothing" {
    var summary = usbhs_int.Summary{};
    summary.ready();
    summary.ack(0xFFFF);
    try std.testing.expect(summary.value() & test_regs.int0.brdy != 0);
}

test "a bus reset drops both bits" {
    var summary = usbhs_int.Summary{};
    summary.ready();
    summary.empty();
    summary.busReset();
    try std.testing.expectEqual(@as(u16, 0), summary.value());
}

test "a bus reset leaves bits this model does not raise alone" {
    var summary = usbhs_int.Summary{};
    summary.bits = test_regs.int0.nrdy | test_regs.int0.brdy;
    summary.busReset();
    try std.testing.expectEqual(test_regs.int0.nrdy, summary.value());
}
