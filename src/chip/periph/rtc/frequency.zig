//! The RTC frequency registers, RFRH and RFRL, and the two ordering rules
//! the driver's own clock bring-up depends on.
//!
//! RFRH sits at +0x2A and RFRL at +0x2C in the RTC window
//! (ra8_hal/regs/rtc.zig). Together they carry RFC, the count the prescaler
//! divides the count source by: RFRH holds bit 16 and RFRL the low
//! sixteen, so for a 32.768 kHz LOCO the driver writes RFRH = 0 and
//! RFRL = 0x00FF, which is (LOCO / 128) - 1.
//!
//! The whole pair was a plain shadow here: a store landed, a load read it
//! back, and nothing else. Neither rule the driver follows was checked, so
//! a run could not tell a correct bring-up from one that skipped both.
//!
//! RULE ONE: the prescaler must be stopped before changing RFRH/RFRL.
//! RCR2.START and wait for the bit to fall before touching the pair, and
//! says why in its own comment: "HUM Ch 26.2.21 RCR2 p 1232 -- stop the
//! prescaler (START = 0) before the frequency register and software
//! reset". The same file already refuses a calendar counter write with the
//! count running, which is the neighbouring rule with a stated outcome.
//! This one has no stated outcome, so a hot store is COUNTED AND STILL
//! LANDS rather than being refused: the manual page in this tree names the
//! precondition and does not say what the part does to a driver that
//! ignores it, and inventing a refusal would put words in its mouth.
//!
//! RULE TWO: on a cold start, RFRH is written before RFRL.
//! RFRH before RFRL and cites "HUM Ch 26.2.25 RFRH p 1237 -- clear RFRH
//! before RFRL on a cold start". Counted the one way this model can see it:
//! an RFRL store with RFRH untouched since the last reset. A driver that
//! sets the low half of the divisor while the high bit still holds whatever
//! the cold start left there is running the prescaler on a count nobody
//! wrote whole.
//!
//! NOT MODELLED, AND NOT GUESSED: what RFC actually does to the rate. This
//! model counts a second of its own rather than dividing a real 32.768 kHz
//! source, so the divisor is recorded and reported, never applied. RADJ and
//! RADJ2 above the pair are clock trimming against a real crystal and stay
//! the shadow they were.

const std = @import("std");

/// Where the pair sits in the RTC window (ra8_hal/regs/rtc.zig).
pub const off = struct {
    pub const rfrh: u32 = 0x2A;
    pub const rfrl: u32 = 0x2C;
};

/// Both registers are 16 bits wide.
const reg_bytes: u32 = 2;

/// Whether an offset lands anywhere in the frequency pair.
pub fn names(offset: u32) bool {
    return offset >= off.rfrh and offset < off.rfrl + reg_bytes;
}

/// Whether an offset lands in RFRH rather than RFRL.
fn namesHigh(offset: u32) bool {
    return offset >= off.rfrh and offset < off.rfrh + reg_bytes;
}

/// The two rules, and what the run saw of them.
pub const Frequency = struct {
    /// Stores taken while RCR2.START still had the prescaler running.
    hot_stores: u32 = 0,

    /// RFRL stores taken with RFRH untouched since the last reset.
    out_of_order: u32 = 0,

    /// Whether RFRH has been written since the last reset.
    high_written: bool = false,
    rfrh: u16 = 0,
    rfrl: u16 = 0,
    low_written: bool = false,

    /// One byte of a store into the pair. The byte still lands in the RTC
    /// shadow; this only judges it.
    pub fn note(self: *Frequency, offset: u32, running: bool) void {
        if (running) self.hot_stores +%= 1;
        if (namesHigh(offset)) {
            self.high_written = true;
            return;
        }
        if (!self.high_written) self.out_of_order +%= 1;
    }

    /// A software reset puts the pair back to its cold-start footing, so the
    /// order rule applies again to whatever the driver writes next.
    pub fn setRaw(self: *Frequency, high: u16, low: u16) void {
        self.rfrh = high & 0x0001;
        self.rfrl = low;
        self.high_written = true;
        self.low_written = true;
    }

    pub fn rfc(self: *const Frequency) u32 {
        return (@as(u32, self.rfrh & 1) << 16) | @as(u32, self.rfrl);
    }

    /// Effective prescaler divisor (RFC + 1), defaulting to 256 (32.768 kHz / 128).
    pub fn divider(self: *const Frequency) u32 {
        return if (!self.low_written) 256 else self.rfc() + 1;
    }

    /// Scale nominal 128 Hz sub-second ticks relative to nominal RFC=255 (div 256).
    pub fn scaleTicks(self: *const Frequency, nominal: u64) u64 {
        return (nominal * 256) / self.divider();
    }

    pub fn clear(self: *Frequency) void {
        self.high_written = false;
        self.low_written = false;
    }

    /// Nothing worth a line in the report.
    pub fn quiet(self: *const Frequency) bool {
        return self.hot_stores == 0 and self.out_of_order == 0;
    }
};

const freq = @This();

test "the pair is named from RFRH through the top of RFRL" {
    try std.testing.expect(!freq.names(0x29));
    try std.testing.expect(freq.names(freq.off.rfrh));
    try std.testing.expect(freq.names(freq.off.rfrh + 1));
    try std.testing.expect(freq.names(freq.off.rfrl));
    try std.testing.expect(freq.names(freq.off.rfrl + 1));
    try std.testing.expect(!freq.names(0x2E));
}

test "only RFRH is the high half" {
    try std.testing.expect(freq.namesHigh(freq.off.rfrh));
    try std.testing.expect(freq.namesHigh(freq.off.rfrh + 1));
    try std.testing.expect(!freq.namesHigh(freq.off.rfrl));
}

test "a fresh pair has nothing to report" {
    const unit = freq.Frequency{};
    try std.testing.expect(unit.quiet());
}

test "a store with the prescaler stopped is not counted hot" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrh, false);
    unit.note(freq.off.rfrl, false);
    try std.testing.expectEqual(@as(u32, 0), unit.hot_stores);
}

test "a store with the prescaler running is counted" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrh, true);
    unit.note(freq.off.rfrl, true);
    try std.testing.expectEqual(@as(u32, 2), unit.hot_stores);
    try std.testing.expect(!unit.quiet());
}

test "RFRH before RFRL is the order the driver follows" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrh, false);
    unit.note(freq.off.rfrl, false);
    try std.testing.expectEqual(@as(u32, 0), unit.out_of_order);
    try std.testing.expect(unit.quiet());
}

test "RFRL with RFRH untouched is counted out of order" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrl, false);
    try std.testing.expectEqual(@as(u32, 1), unit.out_of_order);
    try std.testing.expect(!unit.quiet());
}

test "every byte of an out-of-order RFRL store is counted" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrl, false);
    unit.note(freq.off.rfrl + 1, false);
    try std.testing.expectEqual(@as(u32, 2), unit.out_of_order);
}

test "a reset puts the order rule back on its cold-start footing" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrh, false);
    unit.clear();
    unit.note(freq.off.rfrl, false);
    try std.testing.expectEqual(@as(u32, 1), unit.out_of_order);
}

test "the two rules count independently" {
    var unit = freq.Frequency{};
    unit.note(freq.off.rfrl, true);
    try std.testing.expectEqual(@as(u32, 1), unit.hot_stores);
    try std.testing.expectEqual(@as(u32, 1), unit.out_of_order);
}

test "RTC.RFC scales tick rate relative to nominal 32.768kHz/128 divisor" {
    var f: Frequency = .{};
    try std.testing.expectEqual(@as(u32, 256), f.divider());
    try std.testing.expectEqual(@as(u64, 128), f.scaleTicks(128));
    f.setRaw(0, 0x01FF);
    try std.testing.expectEqual(@as(u32, 512), f.divider());
    try std.testing.expectEqual(@as(u64, 64), f.scaleTicks(128));
}
