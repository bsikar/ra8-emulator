//! GTPR, GTPBR, and GTPDBR: the period a channel wraps at, its single buffer,
//! and its double buffer (+0x64, +0x68, +0x6C; HUM Ch 22.2.21 & 22.2.17).
//!
//! When firmware writes GTPBR without setting GTBER.BD1, the parked period is
//! loaded into GTPR at cycle end (preserving HAL `ra8_gpt_period_set` contract).
//! When GTBER.PR selects double buffering (`10b`/`11b`) and GTPDBR has been
//! written, cycle end shifts `GTPDBR -> GTPBR` after `GTPBR -> GTPR`. Setting
//! `GTBER.BD1` disables period buffer transfers.

const std = @import("std");

const buf = @import("buffer.zig");

const chip_root = @import("../../root.zig");

/// Where the live register, single buffer, and double buffer sit in a channel.
pub const off = struct {
    pub const gtpr: u32 = 0x64;
    pub const gtpbr: u32 = 0x68;
    pub const gtpdbr: u32 = 0x6C;
};

/// The period a zero GTPR stands for, carried from dev: a channel started
/// before its period is loaded still counts, to the 16-bit wrap.
pub const default: u32 = 0xFFFF;

/// Which of the period registers an access landed on.
pub const Which = enum { live, buffer, double };

/// Channel-local base offset of `part`.
pub fn offset(part: Which) u32 {
    return switch (part) {
        .live => off.gtpr,
        .buffer => off.gtpbr,
        .double => off.gtpdbr,
    };
}

/// One channel's period and the values parked to replace it.
pub const Period = struct {
    live: u32 = 0,
    buffer: u32 = 0,
    double_buffer: u32 = 0,
    /// Has firmware put anything in GTPBR?
    parked: bool = false,
    /// Has firmware put anything in GTPDBR?
    double_parked: bool = false,
    /// Transfers made at a cycle end.
    loads: u32 = 0,
    /// Transfers that actually moved the period.
    changes: u32 = 0,

    /// The period the counter wraps at.
    pub fn span(self: *const Period) u32 {
        return if (self.live == 0) default else self.live;
    }

    pub fn value(self: *const Period, part: Which) u32 {
        return switch (part) {
            .live => self.live,
            .buffer => self.buffer,
            .double => self.double_buffer,
        };
    }

    pub fn set(self: *Period, part: Which, new_value: u32) void {
        switch (part) {
            .live => self.live = new_value,
            .buffer => {
                self.buffer = new_value;
                self.parked = true;
            },
            .double => {
                self.double_buffer = new_value;
                self.double_parked = true;
            },
        }
    }

    /// Take the buffer up as the live period at cycle end (GTBER = 0 default).
    pub fn reload(self: *Period) void {
        self.reloadWithBer(0);
    }

    /// Take the buffer up as the live period, honoring GTBER.BD1 and GTBER.PR
    /// double-buffer shifting (`GTPDBR -> GTPBR -> GTPR`).
    pub fn reloadWithBer(self: *Period, ber: u32) void {
        if (ber & buf.field.bd1 != 0) return;
        if (!self.parked) return;
        self.loads +%= 1;
        if (self.buffer != self.live) {
            self.changes +%= 1;
            self.live = self.buffer;
        }
        if ((ber & buf.field.pr_double) != 0 and self.double_parked) {
            self.buffer = self.double_buffer;
        }
    }

    pub fn quiet(self: *const Period) bool {
        return !self.parked and !self.double_parked and self.live == 0 and self.loads == 0;
    }
};

/// Which period register a channel-local offset belongs to, or null.
pub fn which(local: u32) ?Which {
    if (local >= off.gtpr and local < off.gtpr + 4) return .live;
    if (local >= off.gtpbr and local < off.gtpbr + 4) return .buffer;
    if (local >= off.gtpdbr and local < off.gtpdbr + 4) return .double;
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

test "GTPDBR double-buffer shifts through GTPBR into GTPR and BD1 suppresses it" {
    var unit = gpt.Gpt.init();
    unit.write(base + gpt.protection.off.gtwp, 4, 0xA500);
    unit.write(base + gpt.periods.off.gtpr, 4, 0x4000);
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x5000);
    unit.write(base + gpt.periods.off.gtpdbr, 4, 0x6000);
    unit.write(base + gpt.buffers.off.gtber, 4, gpt.buffers.field.pr_double);
    unit.write(base + gpt.off.gtstr, 4, 1);

    // Cycle 1: 0x5000 -> GTPR, 0x6000 -> GTPBR.
    unit.tick();
    try testing.expectEqual(@as(u32, 0x5000), unit.read(base + gpt.periods.off.gtpr, 4));
    try testing.expectEqual(@as(u32, 0x6000), unit.read(base + gpt.periods.off.gtpbr, 4));

    // Cycle 2: 0x6000 -> GTPR.
    unit.tick();
    unit.tick();
    try testing.expectEqual(@as(u32, 0x6000), unit.read(base + gpt.periods.off.gtpr, 4));

    // BD1 disables further period transfers.
    unit.write(base + gpt.periods.off.gtpbr, 4, 0x7000);
    unit.write(base + gpt.buffers.off.gtber, 4, gpt.buffers.field.pr_double | gpt.buffers.field.bd1);
    unit.tick();
    unit.tick();
    try testing.expectEqual(@as(u32, 0x6000), unit.read(base + gpt.periods.off.gtpr, 4));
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

test "the period group owns GTPR, GTPBR, and GTPDBR and nothing else" {
    try testing.expectEqual(period.Which.live, period.which(period.off.gtpr).?);
    try testing.expectEqual(period.Which.buffer, period.which(period.off.gtpbr + 3).?);
    try testing.expectEqual(period.Which.double, period.which(period.off.gtpdbr).?);
    try testing.expectEqual(period.Which.double, period.which(period.off.gtpdbr + 3).?);
    try testing.expectEqual(@as(?period.Which, null), period.which(period.off.gtpdbr + 4));
}

test "an untouched pair is quiet" {
    var pair = period.Period{};
    try testing.expect(pair.quiet());
    pair.set(.buffer, 0x10);
    try testing.expect(!pair.quiet());
}
