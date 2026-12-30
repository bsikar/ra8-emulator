//! ACMPHS output monitor and analog comparison rule (HUM Ch 56).
//!
//! CMPMON is read-only (ra8_hal/regs/acmphs.zig, "+0x0C CMPMON"). When HCMPON
//! is clear the comparator is off and CMPMON reads 0 regardless of CINV. When
//! HCMPON is set, plus > minus yields raw verdict 1 (high) and plus <= minus
//! yields 0 (low), optionally inverted by CINV.
const std = @import("std");

/// CMPCTL field masks (ra8_hal/regs/acmphs.zig, ra8_acmphs_mask_t).
pub const mask = struct {
    pub const cinv: u8 = 0x01;
    pub const coe: u8 = 0x02;
    pub const csten: u8 = 0x04;
    const ceg: u8 = 0x18;
    const cdfs: u8 = 0x60;
    pub const hcmpon: u8 = 0x80;
};

/// CMPMON's one meaningful bit (ra8_acmphs_mask_hcmon).
pub const cmpmon: u8 = 0x01;

/// CMPCTL.CEG[1:0], the output edge that raises an interrupt / ELC event.
pub const Edge = enum(u2) {
    none = 0,
    rising = 1,
    falling = 2,
    both = 3,

    pub fn of(cmpctl: u8) Edge {
        return @fromBackingInt(@intCast(@as(u2, @truncate((cmpctl & mask.ceg) >> 3))));
    }

    pub fn name(self: Edge) []const u8 {
        return switch (self) {
            .none => "no edge",
            .rising => "rising edge",
            .falling => "falling edge",
            .both => "either edge",
        };
    }
};

/// Is the comparator operating? Nothing is monitored while HCMPON is clear.
pub fn operating(cmpctl: u8) bool {
    return cmpctl & mask.hcmpon != 0;
}

/// Is the result inverted on the way to CMPMON and the pin?
pub fn inverted(cmpctl: u8) bool {
    return cmpctl & mask.cinv != 0;
}

/// Is the result driven onto the output pin as well?
pub fn driving(cmpctl: u8) bool {
    return cmpctl & mask.coe != 0;
}

/// Reset raw verdict when both inputs sit at 0 mV: plus not above reference.
pub const verdict: u8 = 0;

/// Raw comparator verdict before polarity inversion: high when `plus_mv > minus_mv`.
pub fn compare(plus_mv: u16, minus_mv: u16) u8 {
    return if (plus_mv > minus_mv) cmpmon else 0;
}

/// Apply HCMPON and CINV to a raw verdict.
pub fn level(cmpctl: u8, raw_verdict: u8) u8 {
    if (!operating(cmpctl)) return 0;
    return if (inverted(cmpctl)) raw_verdict ^ cmpmon else raw_verdict;
}

/// What CMPMON reads for a channel holding `cmpctl` at the default reset verdict.
pub fn monitor(cmpctl: u8) u8 {
    return level(cmpctl, verdict);
}

/// What CMPMON reads for a channel holding `cmpctl` comparing `plus_mv` vs `minus_mv`.
pub fn monitorFor(cmpctl: u8, plus_mv: u16, minus_mv: u16) u8 {
    return level(cmpctl, compare(plus_mv, minus_mv));
}

/// Whether a transition from `before` to `after` matches `edge`.
pub fn edgeMatches(edge: Edge, before: u8, after: u8) bool {
    const was_high = before & cmpmon != 0;
    const now_high = after & cmpmon != 0;
    return switch (edge) {
        .none => false,
        .rising => !was_high and now_high,
        .falling => was_high and !now_high,
        .both => was_high != now_high,
    };
}

const output = @This();

test "a comparator that is not operating monitors nothing" {
    try std.testing.expect(!output.operating(0));
    try std.testing.expectEqual(@as(u8, 0), output.monitor(0));
    try std.testing.expectEqual(@as(u8, 0), output.monitorFor(0, 3300, 0));
}

test "HCMPON alone reports the reset verdict, plus below reference" {
    const ctl = output.mask.hcmpon;
    try std.testing.expect(output.operating(ctl));
    try std.testing.expectEqual(@as(u8, 0), output.monitor(ctl));
}

test "CINV inverts the verdict on the way to CMPMON" {
    const ctl = output.mask.hcmpon | output.mask.cinv;
    try std.testing.expect(output.inverted(ctl));
    try std.testing.expectEqual(output.cmpmon, output.monitor(ctl));
}

test "CINV without HCMPON still monitors nothing" {
    try std.testing.expectEqual(@as(u8, 0), output.monitor(output.mask.cinv));
}

test "monitorFor compares plus against minus and respects CINV" {
    const plain = output.mask.hcmpon;
    const inv = output.mask.hcmpon | output.mask.cinv;
    try std.testing.expectEqual(output.cmpmon, output.monitorFor(plain, 2000, 1500));
    try std.testing.expectEqual(@as(u8, 0), output.monitorFor(plain, 1500, 1500));
    try std.testing.expectEqual(@as(u8, 0), output.monitorFor(plain, 1000, 1500));
    try std.testing.expectEqual(@as(u8, 0), output.monitorFor(inv, 2000, 1500));
    try std.testing.expectEqual(output.cmpmon, output.monitorFor(inv, 1000, 1500));
}

test "edgeMatches evaluates rising, falling, both, and none" {
    try std.testing.expect(!output.edgeMatches(.none, 0, 1));
    try std.testing.expect(output.edgeMatches(.rising, 0, 1));
    try std.testing.expect(!output.edgeMatches(.rising, 1, 0));
    try std.testing.expect(output.edgeMatches(.falling, 1, 0));
    try std.testing.expect(!output.edgeMatches(.falling, 0, 1));
    try std.testing.expect(output.edgeMatches(.both, 0, 1));
    try std.testing.expect(output.edgeMatches(.both, 1, 0));
    try std.testing.expect(!output.edgeMatches(.both, 1, 1));
}

test "COE says the result also reaches a pin" {
    try std.testing.expect(!output.driving(output.mask.hcmpon));
    try std.testing.expect(output.driving(output.mask.hcmpon | output.mask.coe));
}

test "CEG names the edge a channel asked to be told about" {
    try std.testing.expectEqual(output.Edge.none, output.Edge.of(0));
    try std.testing.expectEqual(output.Edge.rising, output.Edge.of(1 << 3));
    try std.testing.expectEqual(output.Edge.falling, output.Edge.of(2 << 3));
    try std.testing.expectEqual(output.Edge.both, output.Edge.of(output.mask.ceg));
}

test "the edge selector reads only bits 4 and 3" {
    try std.testing.expectEqual(output.Edge.rising, output.Edge.of(0xFF & ~output.mask.ceg | (1 << 3)));
}

test "the filter select does not disturb the monitor" {
    const ctl = output.mask.hcmpon | output.mask.cdfs;
    try std.testing.expectEqual(@as(u8, 0), output.monitor(ctl));
}
