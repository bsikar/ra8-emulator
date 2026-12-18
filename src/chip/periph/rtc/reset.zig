//! The RTC software reset: RCR2.RESET, a command bit rather than a setting.
//!
//! RCR2 sits at +0x24 in the RTC window and carries eight bits
//! (ra8_rtc_regs.h `ra8_rcr2_bit_t`, HUM Ch 26.2.4 p 1230):
//!
//!   START 0   RESET 1   ADJ30 2   RTCOE 3
//!   AADJE 4   AADJP 5   HR24  6   CNTMD 7
//!
//! Seven of them hold a setting firmware writes and reads back. RESET does
//! not. The header calls it "Software reset (write 1, auto-clear)", and the
//! driver's clock bring-up leans on exactly that: ra8_rtc_clk_init writes
//! the bit on its own, waits the settle the part asks for, and then POLLS
//! THE BIT UNTIL IT FALLS (ra8_rtc.c lines 297-302):
//!
//!     rtc->RCR2 = (uint8_t)(1U << k_ra8_rcr2_bit_reset);
//!     ra8_delay_ms((uint32_t)k_ra8_rtc_clk_reset_ms);
//!     internal_wait_bit(&rtc->RCR2, (uint8_t)(1U << k_ra8_rcr2_bit_reset), 0U);
//!
//! The whole RTC window was a faithful shadow, so that store landed in the
//! shadow and read back as 1 for the rest of the run: firmware taking the
//! driver's own bring-up path spun in that poll until the instruction
//! budget ran out, with nothing in the report to say why. The bit is
//! interpreted here instead. It never lands, so it reads back as the zero
//! the poll is waiting for, and the reset it asked for is performed once
//! and counted.
//!
//! NOT MODELLED, AND NOT GUESSED: the full list of registers the reset
//! initialises. Neither the header nor the driver names one, and the HUM
//! page that would is not in this tree, so the reset clears the sub-second
//! prescaler, which is the piece of counting state this model owns, and
//! leaves the calendar counters, the alarm registers and RCR1 alone. A
//! later fire with the HUM page in hand can widen it; inventing the list
//! now would silently wipe a time firmware had just written.
//!
//! ADJ30, AADJE and AADJP ride in the register and are never read: they are
//! clock trimming against a real 32.768 kHz crystal, and a modelled second
//! has nothing to trim. RTCOE drives the RTCOUT pin, and there is no pin in
//! a headless run to show it on.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// RCR2's offset in the RTC window (ra8_rtc_regs.h).
const off_rcr2: u32 = 0x24;

/// RCR2 bit masks (HUM Ch 26.2.4 p 1230).
pub const mask = struct {
    pub const start: u8 = 0x01;
    pub const reset: u8 = 0x02;
    pub const adj30: u8 = 0x04;
    pub const rtcoe: u8 = 0x08;
    pub const aadje: u8 = 0x10;
    pub const aadjp: u8 = 0x20;
    pub const hr24: u8 = 0x40;
    pub const cntmd: u8 = 0x80;
};

/// What the counters count in. CNTMD picks it, and the driver confirms the
/// mode by polling the bit back (ra8_rtc.c line 317).
pub const Mode = enum {
    calendar,
    binary,

    pub fn of(rcr2: u8) Mode {
        return if (rcr2 & mask.cntmd != 0) .binary else .calendar;
    }

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .calendar => "calendar",
            .binary => "binary",
        };
    }
};

/// Whether this store asked for the software reset.
pub fn requested(byte: u8) bool {
    return byte & mask.reset != 0;
}

/// What the store leaves behind. The command bit auto-clears, so it is
/// never part of the value firmware reads back.
pub fn stored(byte: u8) u8 {
    return byte & ~mask.reset;
}

/// Whether the counters advance.
pub fn running(byte: u8) bool {
    return byte & mask.start != 0;
}

/// Whether the hour counter is 24-hour. The driver polls this one back too
/// (ra8_rtc.c lines 327-330).
fn hours24(byte: u8) bool {
    return byte & mask.hr24 != 0;
}

const test_reset = @This();

const rtc = chip_root.periph.rtc;

test "RCR2 sits where the register file puts it" {
    try std.testing.expectEqual(@as(u32, 0x24), test_reset.off_rcr2);
    try std.testing.expectEqual(test_reset.off_rcr2, rtc.off.rcr2);
}

test "the bit positions are the header's own" {
    try std.testing.expectEqual(@as(u8, 1 << 0), test_reset.mask.start);
    try std.testing.expectEqual(@as(u8, 1 << 1), test_reset.mask.reset);
    try std.testing.expectEqual(@as(u8, 1 << 2), test_reset.mask.adj30);
    try std.testing.expectEqual(@as(u8, 1 << 3), test_reset.mask.rtcoe);
    try std.testing.expectEqual(@as(u8, 1 << 4), test_reset.mask.aadje);
    try std.testing.expectEqual(@as(u8, 1 << 5), test_reset.mask.aadjp);
    try std.testing.expectEqual(@as(u8, 1 << 6), test_reset.mask.hr24);
    try std.testing.expectEqual(@as(u8, 1 << 7), test_reset.mask.cntmd);
}

test "a store with the bit set asks for the reset" {
    try std.testing.expect(test_reset.requested(test_reset.mask.reset));
    try std.testing.expect(test_reset.requested(0xFF));
    try std.testing.expect(!test_reset.requested(0));
    try std.testing.expect(!test_reset.requested(test_reset.mask.start | test_reset.mask.hr24));
}

test "the command bit never lands, and the rest of the byte does" {
    try std.testing.expectEqual(@as(u8, 0), test_reset.stored(test_reset.mask.reset));
    try std.testing.expectEqual(
        @as(u8, test_reset.mask.start | test_reset.mask.hr24),
        test_reset.stored(test_reset.mask.start | test_reset.mask.reset | test_reset.mask.hr24),
    );
    try std.testing.expectEqual(@as(u8, 0xFD), test_reset.stored(0xFF));
    try std.testing.expectEqual(@as(u8, 0x40), test_reset.stored(0x40));
}

test "START says whether the counters advance" {
    try std.testing.expect(test_reset.running(test_reset.mask.start));
    try std.testing.expect(!test_reset.running(test_reset.mask.hr24));
    try std.testing.expect(!test_reset.running(0));
}

test "HR24 is read back by the driver, so it is read here" {
    try std.testing.expect(test_reset.hours24(0x40));
    try std.testing.expect(!test_reset.hours24(test_reset.mask.start));
}

test "CNTMD picks what the counters count in" {
    try std.testing.expectEqual(test_reset.Mode.calendar, test_reset.Mode.of(0));
    try std.testing.expectEqual(test_reset.Mode.calendar, test_reset.Mode.of(test_reset.mask.start));
    try std.testing.expectEqual(test_reset.Mode.binary, test_reset.Mode.of(test_reset.mask.cntmd));
    try std.testing.expectEqualStrings("calendar", test_reset.Mode.of(0).name());
    try std.testing.expectEqualStrings("binary", test_reset.Mode.of(0x80).name());
}

fn write8(unit: *rtc.Rtc, offset: u32, byte: u8) void {
    unit.write(rtc.win_base + offset, 1, byte);
}

fn read8(unit: *rtc.Rtc, offset: u32) u8 {
    return @truncate(unit.read(rtc.win_base + offset, 1));
}

test "the driver's reset poll falls through instead of spinning" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr2, test_reset.mask.reset);
    try std.testing.expectEqual(@as(u8, 0), read8(&unit, rtc.off.rcr2));
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
}

test "a reset clears the sub-second prescaler and leaves the calendar alone" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.hrcnt, 0x12);
    write8(&unit, rtc.off.rcr2, test_reset.mask.start);
    unit.tick();
    try std.testing.expect(read8(&unit, rtc.off.r64cnt) != 0);

    write8(&unit, rtc.off.rcr2, test_reset.mask.reset);
    try std.testing.expectEqual(@as(u8, 0), read8(&unit, rtc.off.r64cnt));
    try std.testing.expectEqual(@as(u8, 0x12), read8(&unit, rtc.off.hrcnt));
}

test "the reset stops the count, because the bit it asked for was alone" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr2, test_reset.mask.start);
    try std.testing.expect(unit.running());
    write8(&unit, rtc.off.rcr2, test_reset.mask.reset);
    try std.testing.expect(!unit.running());
}

test "a control write that never sets the bit resets nothing" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr2, 0x40);
    try std.testing.expectEqual(@as(u8, 0x40), read8(&unit, rtc.off.rcr2));
    try std.testing.expectEqual(@as(u32, 0), unit.resets);
    try std.testing.expect(unit.quiet());
}

test "resets are counted, and a counted reset is not a quiet run" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr2, test_reset.mask.reset);
    write8(&unit, rtc.off.rcr2, test_reset.mask.reset | test_reset.mask.hr24);
    try std.testing.expectEqual(@as(u32, 2), unit.resets);
    try std.testing.expectEqual(@as(u8, 0x40), read8(&unit, rtc.off.rcr2));
    try std.testing.expect(!unit.quiet());
}
