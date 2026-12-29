//! GTPR and GTPBR: the period a channel wraps at, and the one waiting to
//! become it.
//!
//! GTPR sits at +0x64 and GTPBR, its buffer, at +0x68 (ra8_hal/regs/gpt.zig lines
//! 79..80, `R_GPT0.GTPR` "Period" and `R_GPT0.GTPBR` "Period buffer"). The
//! live register was a plain `u32` on the channel and GTPBR was not
//! interpreted at all, so a store to it fell through to the window shadow:
//! readable, and inert.
//!
//! THAT IS THE ONLY WAY THE HAL CHANGES A RUNNING CHANNEL'S PERIOD. Both
//! period setters write the buffer unconditionally and touch the live
//! register only when the counter is stopped. `ra8_gpt_period_set`
//! (ra8_hal/gpt.zig line 600) is the shape of it:
//!
//!     reg->GTPBR = period_counts;
//!     if ((reg->GTCR & ra8_gpt_gtcr_cst_mask) == 0U) {
//!       reg->GTPR  = period_counts;
//!       reg->GTCNT = 0U;
//!     }
//!
//! and `ra8_gpt_set_period` (line 388) does the same. The driver's own
//! contract says what the part then does with the buffer, twice, in
//! ra8_hal/gpt.zig line 347: "Writes ``period_counts`` to GTPBR; on the next
//! overflow the timer loads GTPBR into GTPR", and again at line 364 as a
//! postcondition, "On the next overflow GTPR is reloaded from GTPBR". It
//! cites HUM Ch 22.2.21 "GTPR" p 938 and Ch 22.2.17 "GTBER" p 932..935.
//!
//! So against the old model every runtime period change on a RUNNING channel
//! returned success and changed nothing. GTCNT went on wrapping at the period
//! `ra8_gpt_init` gave it for the rest of the run, the overflow rate the
//! report printed was the old rate, and a driver stepping a PWM frequency up
//! read back the period it asked for out of the shadow while the counter
//! ignored it. A stopped channel was never affected, which is why the gap
//! hid: the demos that set a period once, before starting, were right.
//!
//! THE TRANSFER IS UNCONDITIONAL HERE, AND THAT IS A DELIBERATE CHOICE
//! rather than an invented enable. GTBER's compare halves are modelled from
//! bit positions ra8_hal/gpt.zig names (`ra8_gpt_gtber_ccra_single`
//! 0x0001_0000, `ccrb_single` 0x0004_0000), so buffer.zig can ask
//! whether firmware enabled a duty transfer. Neither this tree nor
//! ra8-firmware carries a position for GTBER's PERIOD buffer field, and the
//! HAL never writes one: it parks the value and documents the reload with no
//! precondition at all. Guessing a bit number to gate this on would be
//! guessing; the reload therefore happens whenever firmware has actually
//! parked a period, and if a later HUM read turns up an enable bit, this is
//! the one place it goes.
//!
//! A CHANNEL THAT NEVER WROTE GTPBR IS UNTOUCHED, which is the other half of
//! not guessing. GTPBR's reset value is not carried here either, so an
//! unwritten buffer is not handed over: it would mean inventing a number and
//! feeding it to the counter at the first wrap. The buffer only becomes live
//! once a store has put something in it.
//!
//! NOT MODELLED, AND NOT GUESSED: GTPDBR (+0x6C), the double buffer, which
//! stays shadow storage the way buffer.zig leaves the compare side's
//! double buffering alone.

const std = @import("std");

const chip_root = @import("../../root.zig");

/// Where the live register and its buffer sit in a channel
/// (ra8_hal/regs/gpt.zig lines 79..80).
pub const off = struct {
    pub const gtpr: u32 = 0x64;
    pub const gtpbr: u32 = 0x68;
    pub const gtpdbr: u32 = 0x6C;
};

/// The period a zero GTPR stands for, carried from dev: a channel started
/// before its period is loaded still counts, to the 16-bit wrap.
pub const default: u32 = 0xFFFF;

/// Which of the pair an access landed on.
pub const Which = enum { live, buffer, double_buf };

/// One channel's period and the value parked to replace it.
pub const Period = struct {
    live: u32 = 0,
    buffer: u32 = 0,
    double_buf: u32 = 0,
    parked: bool = false,
    double_parked: bool = false,
    /// Transfers made at a cycle end.
    loads: u32 = 0,
    /// Transfers that actually moved the period, so an image that parks the
    /// period it already had is distinguishable from one that changed it.
    changes: u32 = 0,

    /// The period the counter wraps at.
    pub fn span(self: *const Period) u32 {
        return if (self.live == 0) default else self.live;
    }

    pub fn value(self: *const Period, part: Which) u32 {
        return switch (part) {
            .live => self.live,
            .buffer => self.buffer,
            .double_buf => self.double_buf,
        };
    }

    pub fn set(self: *Period, part: Which, new_value: u32) void {
        switch (part) {
            .live => self.live = new_value,
            .buffer => {
                self.buffer = new_value;
                self.parked = true;
            },
            .double_buf => {
                self.double_buf = new_value;
                self.double_parked = true;
            },
        }
    }

    /// Take the buffer up as the live period, shifting GTPDBR -> GTPBR when parked.
    pub fn reload(self: *Period) void {
        if (!self.parked) return;
        self.loads +%= 1;
        if (self.buffer != self.live) {
            self.changes +%= 1;
            self.live = self.buffer;
        }
        if (self.double_parked) self.buffer = self.double_buf;
    }

    pub fn quiet(self: *const Period) bool {
        return !self.parked and self.live == 0 and self.loads == 0;
    }
};

/// Which of the pair a channel-local offset belongs to, or null when the
/// offset is neither.
pub fn which(local: u32) ?Which {
    if (local >= off.gtpr and local < off.gtpr + 4) return .live;
    if (local >= off.gtpbr and local < off.gtpbr + 4) return .buffer;
    if (local >= off.gtpdbr and local < off.gtpdbr + 4) return .double_buf;
    return null;
}

const testing = std.testing;

const gpt = chip_root.periph.gpt;

const period = chip_root.periph.gpt.period;

const base = gpt.win_base;

fn started(unit: *gpt.Gpt) void {
    unit.write(base + gpt.protection.off.gtwp, 4, 0xA500);
    unit.write(base + gpt.periods.off.gtpr, 4, 0x1000);
    unit.write(base + gpt.off.gtstr, 4, 1);
}

test "an unwritten buffer is never handed over" {
    var unit = gpt.Gpt.init();
    started(&unit);
    var spins: u32 = 0;
    while (spins < 4) : (spins += 1) {
        unit.tick();
    }
    try testing.expectEqual(@as(u32, 0x1000), unit.read(base + gpt.periods.off.gtpr, 4));
    try testing.expectEqual(@as(u32, 0), unit.channels[0].period.loads);
}

test "a period parked in GTPBR becomes live at the end of a cycle" {
    var unit = gpt.Gpt.init();
    started(&unit);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x2000);
    try testing.expectEqual(@as(u32, 0x2000), unit.read(base + gpt.periods.off.gtpbr, 4));
    // Not yet: the parked period waits for a cycle to finish.
    try testing.expectEqual(@as(u32, 0x1000), unit.read(base + gpt.periods.off.gtpr, 4));
    var spins: u32 = 0;
    while (spins < 2) : (spins += 1) {
        unit.tick();
    }
    try testing.expectEqual(@as(u32, 0x2000), unit.read(base + gpt.periods.off.gtpr, 4));
    try testing.expect(unit.channels[0].period.changes >= 1);
}

test "the count stays inside the period it was given" {
    var unit = gpt.Gpt.init();
    started(&unit);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x2000);
    var spins: u32 = 0;
    while (spins < 8) : (spins += 1) {
        unit.tick();
        try testing.expect(unit.read(base + gpt.off.gtcnt, 4) <= 0x2000);
    }
}

test "a stopped channel keeps the parked period until it runs" {
    var unit = gpt.Gpt.init();
    unit.write(base + gpt.protection.off.gtwp, 4, 0xA500);
    unit.write(base + gpt.periods.off.gtpr, 4, 0x1000);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x2000);
    var spins: u32 = 0;
    while (spins < 4) : (spins += 1) {
        unit.tick();
    }
    try testing.expectEqual(@as(u32, 0x1000), unit.read(base + gpt.periods.off.gtpr, 4));
    try testing.expectEqual(@as(u32, 0), unit.channels[0].period.loads);
    try testing.expect(unit.channels[0].period.parked);
}

test "GTPBR takes a narrow store on its own lane" {
    var unit = gpt.Gpt.init();
    unit.write(base + gpt.protection.off.gtwp, 4, 0xA500);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x1122_3344);
    unit.write(base + gpt.periods.off.gtpbr + 2, 2, 0xBEEF);
    try testing.expectEqual(@as(u32, 0xBEEF_3344), unit.read(base + gpt.periods.off.gtpbr, 4));
}

test "GTPBR is behind the write protection the HAL brackets it with" {
    var unit = gpt.Gpt.init();
    unit.write(base + gpt.protection.off.gtwp, 4, 0xA501);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x2000);
    try testing.expectEqual(@as(u32, 0), unit.read(base + gpt.periods.off.gtpbr, 4));
    try testing.expect(!unit.channels[0].period.parked);
}

test "parking the period the channel already has is a load but not a change" {
    var unit = gpt.Gpt.init();
    started(&unit);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x1000);
    var spins: u32 = 0;
    while (spins < 2) : (spins += 1) {
        unit.tick();
    }
    try testing.expect(unit.channels[0].period.loads >= 1);
    try testing.expectEqual(@as(u32, 0), unit.channels[0].period.changes);
}

test "a zero GTPR still counts to the 16-bit wrap" {
    var pair = period.Period{};
    try testing.expectEqual(period.default, pair.span());
    pair.set(.live, 0x40);
    try testing.expectEqual(@as(u32, 0x40), pair.span());
}

test "the pair owns its two offsets and nothing else" {
    try testing.expectEqual(period.Which.live, period.which(period.off.gtpr).?);
    try testing.expectEqual(period.Which.buffer, period.which(period.off.gtpbr + 3).?);
    try testing.expectEqual(@as(?period.Which, .double_buf), period.which(period.off.gtpdbr));
    try testing.expectEqual(@as(?period.Which, null), period.which(period.off.gtpdbr + 4));
}

test "an untouched pair is quiet" {
    var pair = period.Period{};
    try testing.expect(pair.quiet());
    pair.set(.buffer, 0x10);
    try testing.expect(!pair.quiet());
}

test "GTPDBR double-buffers GTPBR -> GTPR on successive cycle ends" {
    var prd: Period = .{ .live = 100 };
    prd.set(.buffer, 200);
    prd.set(.double_buf, 400);
    prd.reload();
    try std.testing.expectEqual(@as(u32, 200), prd.live);
    try std.testing.expectEqual(@as(u32, 400), prd.buffer);
    prd.reload();
    try std.testing.expectEqual(@as(u32, 400), prd.live);
}
