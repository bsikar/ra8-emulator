//! The AGT compare-match function: whether a compare is armed at all.
//!
//! AGTCMSR sits at +0x0E in every channel's window (ra8_hal/regs/agt.zig,
//! HUM Ch 24.2.9 p 1172) and carries three bits per side:
//!
//!   TCMEA  b0   compare match A enable      TCMEB  b4
//!   TOEA   b1   AGTOAn output enable        TOEB   b5
//!   TOPOLA b2   AGTOAn output polarity      TOPOLB b6
//!
//! The enable is what decides whether a count passing the compare value does
//! anything; the other two are about the pin the match drives.
//!
//! This register was a shadow byte here, so the model had no way to tell an
//! armed compare from a parked one and used a rule of its own instead: a
//! compare value of zero counts as unarmed. That rule is wrong at both ends.
//! A driver that parks a side writes 0xFFFF into it, not zero
//! (`ra8_agt_compare_parked_value`, ra8_hal/agt.zig line 537), so a parked side
//! still matched; and a channel that never enabled the function at all still
//! raised TCMAF, which is the case every image in this tree was in.
//! ra8_agt_pulse_init (ra8_hal/agt.zig line 615) writes the enable bit and its
//! output bit together, and both teardown paths write AGTCMSR = 0
//! (lines 764, and the deinit that follows it), so the bit really is the
//! driver's own switch.
//!
//! NOT MODELLED, AND NOT GUESSED: TOEA/TOEB and TOPOLA/TOPOLB. They select
//! and invert an output pin, and there is no pin in a headless run to show
//! it on, so they ride in the register and are never read. A compare that is
//! enabled matches whether or not its output is enabled, which is what the
//! flag does on silicon.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// AGTCMSR's offset in a channel's window (ra8_hal/regs/agt.zig).
pub const off_cmsr: u32 = 0x0E;

/// AGTCMSR bit masks (HUM Ch 24.2.9 p 1172).
pub const mask = struct {
    pub const tcmea: u8 = 0x01;
    const toea: u8 = 0x02;
    const topola: u8 = 0x04;
    pub const tcmeb: u8 = 0x10;
    const toeb: u8 = 0x20;
    const topolb: u8 = 0x40;
};

/// The two compare sides, each with its own three bits.
pub const Side = enum {
    a,
    b,

    pub fn enable(self: Side) u8 {
        return switch (self) {
            .a => mask.tcmea,
            .b => mask.tcmeb,
        };
    }

    pub fn output(self: Side) u8 {
        return switch (self) {
            .a => mask.toea,
            .b => mask.toeb,
        };
    }

    pub fn name(self: Side) []const u8 {
        return switch (self) {
            .a => "A",
            .b => "B",
        };
    }
};

/// Whether a count passing this side's compare value raises its flag.
pub fn enabled(cmsr: u8, side: Side) bool {
    return cmsr & side.enable() != 0;
}

/// Whether the match also drives this side's output pin. Nothing reads this
/// yet; it is here so the pin, when something models one, does not have to
/// re-derive the bit.
pub fn driving(cmsr: u8, side: Side) bool {
    return enabled(cmsr, side) and cmsr & side.output() != 0;
}

const cmp = chip_root.periph.agt.compare;

const agt = chip_root.periph.agt;

const ch0 = agt.win_base;

fn arm(unit: *agt.Agt, cmsr: u8, period: u16, compare_a: u16) void {
    unit.write(ch0 + agt.off.cmsr, 1, cmsr);
    unit.write(ch0 + agt.off.cnt, 2, period);
    unit.write(ch0 + agt.off.cma, 2, compare_a);
    unit.write(ch0 + agt.off.cr, 1, agt.control.tstart);
}

test "the enable bit of each side is the one the header names" {
    try std.testing.expectEqual(@as(u8, 0x01), cmp.Side.a.enable());
    try std.testing.expectEqual(@as(u8, 0x10), cmp.Side.b.enable());
    try std.testing.expectEqual(@as(u8, 0x02), cmp.Side.a.output());
    try std.testing.expectEqual(@as(u8, 0x20), cmp.Side.b.output());
}

test "a cleared AGTCMSR arms neither side" {
    try std.testing.expect(!cmp.enabled(0x00, .a));
    try std.testing.expect(!cmp.enabled(0x00, .b));
}

test "each enable arms only its own side" {
    try std.testing.expect(cmp.enabled(cmp.mask.tcmea, .a));
    try std.testing.expect(!cmp.enabled(cmp.mask.tcmea, .b));
    try std.testing.expect(cmp.enabled(cmp.mask.tcmeb, .b));
    try std.testing.expect(!cmp.enabled(cmp.mask.tcmeb, .a));
}

test "the output bits do not arm a side on their own" {
    try std.testing.expect(!cmp.enabled(cmp.mask.toea | cmp.mask.topola, .a));
    try std.testing.expect(!cmp.enabled(cmp.mask.toeb | cmp.mask.topolb, .b));
}

test "driving needs the enable as well as the output bit" {
    try std.testing.expect(!cmp.driving(cmp.mask.toea, .a));
    try std.testing.expect(!cmp.driving(cmp.mask.tcmea, .a));
    try std.testing.expect(cmp.driving(cmp.mask.tcmea | cmp.mask.toea, .a));
}

test "the side names are the ones the flags are called by" {
    try std.testing.expectEqualStrings("A", cmp.Side.a.name());
    try std.testing.expectEqualStrings("B", cmp.Side.b.name());
}

test "AGTCMSR reads back what was written" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cmsr, 1, cmp.mask.tcmea | cmp.mask.toea);
    try std.testing.expectEqual(
        @as(u32, cmp.mask.tcmea | cmp.mask.toea),
        unit.read(ch0 + agt.off.cmsr, 1),
    );
}

test "a crossing with the function disabled raises no flag and is counted" {
    var unit = agt.Agt.init();
    arm(&unit, 0x00, 0x4000, 0x3800);
    unit.tick();
    const channel = unit.channels[0];
    try std.testing.expectEqual(@as(u32, 0), channel.matches_a);
    try std.testing.expect(channel.masked != 0);
    try std.testing.expectEqual(@as(u8, 0), channel.cr & agt.control.tcmaf);
}

test "the same crossing with TCMEA set raises TCMAF" {
    var unit = agt.Agt.init();
    arm(&unit, cmp.mask.tcmea, 0x4000, 0x3800);
    unit.tick();
    const channel = unit.channels[0];
    try std.testing.expectEqual(@as(u32, 1), channel.matches_a);
    try std.testing.expectEqual(@as(u32, 0), channel.masked);
    try std.testing.expect(channel.cr & agt.control.tcmaf != 0);
}

test "a compare of zero is armed when AGTCMSR says so" {
    var unit = agt.Agt.init();
    arm(&unit, cmp.mask.tcmea, 0x0400, 0x0000);
    unit.tick();
    try std.testing.expect(unit.channels[0].matches_a != 0);
}

test "comparing() reports whether either side is armed" {
    var unit = agt.Agt.init();
    try std.testing.expect(!unit.channels[0].comparing());
    unit.write(ch0 + agt.off.cmsr, 1, cmp.mask.tcmeb);
    try std.testing.expect(unit.channels[0].comparing());
}
