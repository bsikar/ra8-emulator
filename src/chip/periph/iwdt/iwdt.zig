//! IWDT: the independent watchdog OFS0 configures and starts, driven by ~15 kHz
//! IWDTCLK with refresh-window checking, NMI/reset selection, and SLCSTP freeze.
//!
//! Sits at 0x4020_2200 (HUM Ch 28, FSP R_IWDT_BASE). On the RA8D2/RA8P1/RA8E1
//! OFS0[14:1] controls auto-start, timeout (TOPS), clock divider (CKS), refresh
//! window (RPSS/RPES), reset-versus-NMI (RSTIRQS), and low-power count-stop
//! (STPCTL / IWDTCSTPR.SLCSTP).
const std = @import("std");

const event_queue = @import("../time/event_queue.zig");
const iwdt_ofs0 = @import("ofs0.zig");
const iwdt_refresh = @import("refresh.zig");
const iwdt_status = @import("status.zig");

const chip_root = @import("../../root.zig");

pub const option_memory = @import("option_memory.zig");
const periph = @import("../registry.zig");
const wdt_clock = @import("../wdt/clock.zig");

pub const ofs0 = iwdt_ofs0;
pub const refresh = iwdt_refresh;
pub const status = iwdt_status;

/// IWDT geometry (ra8_hal/regs/iwdt.zig, r_iwdt_regs_t; HUM Ch 28.2 p 1273).
pub const win_base: u32 = 0x4020_2200;
pub const win_span: u32 = 0x0C;

pub const off = struct {
    pub const rr: u32 = 0x00;
    pub const cr: u32 = 0x02;
    pub const sr: u32 = 0x04;
    pub const rcr: u32 = 0x06;
    pub const cstpr: u32 = 0x08;
};

/// IWDTCR fields (HUM Ch 28.2.3 p 1276).
pub const control = struct {
    pub const tops: u16 = 0x0003;
    pub const cks: u16 = 0x00F0;
    pub const cks_shift: u4 = 4;
    pub const rpes: u16 = 0x0300;
    pub const rpes_shift: u4 = 8;
    pub const rpss: u16 = 0x3000;
    pub const rpss_shift: u4 = 12;
};

/// IWDTRCR (HUM Ch 28.2.4 p 1277): what an underflow or refresh error does.
pub const reset_control = struct {
    /// RSTIRQS, bit 7: 1 = reset the part, 0 = NMI.
    pub const rstirqs: u8 = 0x80;
};

/// IWDTCSTPR (HUM Ch 28.2.5 p 1278).
pub const count_stop = struct {
    /// SLCSTP, bit 7: halt the counter in Sleep / Software Standby.
    pub const slcstp: u8 = 0x80;
};

/// The 14-bit counter mask, kept exported for report formatting.
pub const full_scale: u16 = iwdt_status.field.cntval;

/// Default IWDTCR matching erased OFS0: TOPS=3 (2048), CKS=0xF (/128),
/// RPES=3 (0%), RPSS=3 (100%, window always open).
const default_iwdtcr: u16 = 0x33F3;

pub const Iwdt = struct {
    pub const EventHook = struct {
        context: *anyopaque,
        underflowFn: *const fn (*anyopaque) void,
    };

    iwdtcr: u16 = default_iwdtcr,
    iwdtrcr: u8 = 0,
    iwdtcstpr: u8 = 0,
    sequence: iwdt_refresh.Sequence = .{},
    counter: u16 = 2047,
    /// Whether the counter is running. Once applyOptionWord has read OFS0,
    /// OFS0 alone decides; bare tests without an option word arm on first refresh.
    armed: bool = false,
    /// True while held frozen by SLCSTP in a low-power state.
    frozen: bool = false,
    /// The option word the board read at OFS0, once it has read one.
    option_word: ?u32 = null,
    /// Refresh sequences that arrived while OFS0 held the counter stopped.
    stopped_refreshes: u32 = 0,
    flags: u16 = 0,
    /// Completed two-byte sequences that reloaded the counter.
    refreshes: u32 = 0,
    /// Refreshes rejected outside the permitted RPSS/RPES window (REFEF).
    early: u32 = 0,
    /// Writes to IWDTRR that were not part of a sequence and did nothing.
    dropped: u32 = 0,
    /// Times the counter reached zero.
    underflows: u32 = 0,
    /// Virtual ns toward the next IWDT count, left over from the last boundary.
    carry_ns: u64 = 0,
    /// Underflows or refresh errors that asked for an NMI (RSTIRQS = 0).
    nmis: u32 = 0,
    /// Latched NMI request waiting for the board to deliver to ICU.NMISR.
    nmi_pending: bool = false,
    /// Set when an underflow or refresh error asked for a reset in RSTIRQS mode.
    reset_requested: bool = false,
    /// Stores to IWDTSR that wrote a one at a standing flag, clearing nothing.
    bad_acks: u32 = 0,
    /// Stores to IWDTSR that carried counter bits, which never land.
    frozen_writes: u32 = 0,
    event_hook: ?EventHook = null,

    pub fn init() Iwdt {
        return .{};
    }

    pub fn quiet(self: *const Iwdt) bool {
        return !self.armed and self.refreshes == 0 and self.early == 0 and self.dropped == 0 and
            self.flags == 0 and self.bad_acks == 0 and self.frozen_writes == 0 and
            self.stopped_refreshes == 0;
    }

    /// Take the OFS0 word the image carries, the way the boot ROM does at reset:
    /// decode all OFS0[14:1] fields into IWDTCR, IWDTRCR, IWDTCSTPR, and counter.
    pub fn applyOptionWord(self: *Iwdt, word: u32) void {
        const cfg = iwdt_ofs0.decode(word);
        self.option_word = word;
        self.iwdtcr = cfg.iwdtcr();
        self.iwdtrcr = cfg.iwdtrcr();
        self.iwdtcstpr = cfg.iwdtcstpr();
        self.armed = cfg.auto_start;
        self.counter = cfg.reload();
        self.carry_ns = 0;
    }

    /// OFS0 was read and selected the stopped counter.
    pub fn stoppedByOptions(self: *const Iwdt) bool {
        const word = self.option_word orelse return false;
        return !iwdt_ofs0.autoStarts(word);
    }

    /// Reload count for the active TOPS encoding (`timeoutCycles - 1`).
    pub fn reload(self: *const Iwdt) u16 {
        return iwdt_ofs0.timeoutCycles(@truncate(self.iwdtcr & control.tops)) - 1;
    }

    /// Virtual ns per single counter decrement from ~15 kHz IWDTCLK / CKS.
    pub fn nsPerCount(self: *const Iwdt) u64 {
        const cks: u4 = @truncate((self.iwdtcr & control.cks) >> control.cks_shift);
        return iwdt_ofs0.nsPerCount(cks);
    }

    /// Inclusive counter bounds where a refresh is permitted.
    pub fn windowBounds(self: *const Iwdt) iwdt_ofs0.WindowBounds {
        const tops: u2 = @truncate(self.iwdtcr & control.tops);
        const rpes: u2 = @truncate((self.iwdtcr & control.rpes) >> control.rpes_shift);
        const rpss: u2 = @truncate((self.iwdtcr & control.rpss) >> control.rpss_shift);
        return iwdt_ofs0.windowBounds(tops, rpss, rpes);
    }

    /// True while `counter` sits inside the permitted RPSS/RPES refresh window.
    pub fn windowOpen(self: *const Iwdt) bool {
        const bounds = self.windowBounds();
        return self.counter <= bounds.opens and self.counter >= bounds.closes;
    }

    /// True when IWDTCSTPR.SLCSTP (or OFS0.IWDTSTPCTL) stops counting in low power.
    pub fn stopsInLowPower(self: *const Iwdt) bool {
        return self.iwdtcstpr & count_stop.slcstp != 0;
    }

    /// Freeze or thaw the counter based on CPU low-power state and SLCSTP.
    pub fn setLowPower(self: *Iwdt, low_power: bool) void {
        self.frozen = low_power and self.stopsInLowPower();
    }

    /// Consume a pending NMI request raised under RSTIRQS = 0.
    pub fn takeNmi(self: *Iwdt) bool {
        if (!self.nmi_pending) return false;
        self.nmi_pending = false;
        return true;
    }

    /// Advance the counter by `elapsed_ns` of virtual time at ~15 kHz IWDTCLK / CKS.
    pub fn tickFor(self: *Iwdt, elapsed_ns: u64) void {
        if (!self.armed or self.frozen or elapsed_ns == 0) return;
        const period = self.nsPerCount();
        const total: u128 = @as(u128, self.carry_ns) + elapsed_ns;
        self.carry_ns = @intCast(total % period);
        const counts: u64 = @intCast(@min(total / period, std.math.maxInt(u64)));
        self.advanceCounts(counts);
    }

    /// Step the counter by a single IWDT clock count.
    pub fn tick(self: *Iwdt) void {
        if (!self.armed or self.frozen) return;
        self.advanceCounts(1);
    }

    fn advanceCounts(self: *Iwdt, counts: u64) void {
        if (counts == 0) return;
        if (counts <= self.counter) {
            self.counter -= @intCast(counts);
            return;
        }
        const top = self.reload();
        const period: u64 = @as(u64, top) + 1;
        const past_zero = counts - (@as(u64, self.counter) + 1);
        const extra = past_zero / period;
        const rem: u16 = @intCast(past_zero % period);
        self.counter = top - rem;
        self.underflows +%= @intCast(@min(1 + extra, std.math.maxInt(u32)));
        if (self.event_hook) |hook| hook.underflowFn(hook.context);
        self.flags |= iwdt_status.field.undff;
        self.signalExpiry();
    }

    fn signalExpiry(self: *Iwdt) void {
        if (self.iwdtrcr & reset_control.rstirqs != 0) {
            self.reset_requested = true;
        } else {
            self.nmis +%= 1;
            self.nmi_pending = true;
        }
    }

    /// Virtual ns the next underflow lands at, from `now_ns`. Null while stopped
    /// or frozen by SLCSTP.
    pub fn underflowDueAt(self: *const Iwdt, now_ns: u64) ?u64 {
        if (!self.armed or self.frozen) return null;
        const counts: u128 = @as(u128, self.counter) + 1;
        const period: u128 = self.nsPerCount();
        const at = (@as(u128, now_ns) + counts * period) -| self.carry_ns;
        return @intCast(@min(at, std.math.maxInt(u64)));
    }

    /// Put the next underflow on `queue` under `wdt_clock.queue_id.iwdt`.
    pub fn arm(self: *const Iwdt, queue: *event_queue.EventQueue, now_ns: u64) event_queue.Error!void {
        _ = queue.cancel(wdt_clock.queue_id.iwdt);
        const at = self.underflowDueAt(now_ns) orelse return;
        try queue.schedule(at, wdt_clock.queue_id.iwdt);
    }

    fn refreshWrite(self: *Iwdt, value: u8) void {
        switch (self.sequence.accept(value)) {
            .reloaded => {
                if (self.stoppedByOptions()) {
                    self.stopped_refreshes +%= 1;
                    return;
                }
                if (self.armed and !self.windowOpen()) {
                    self.early +%= 1;
                    self.flags |= iwdt_status.field.refef;
                    self.signalExpiry();
                    return;
                }
                self.armed = true;
                self.counter = self.reload();
                self.carry_ns = 0;
                self.refreshes +%= 1;
            },
            .primed => {},
            .ignored => self.dropped +%= 1,
        }
    }

    fn ackWrite(self: *Iwdt, written: u16) void {
        if (iwdt_status.refused(self.flags, written)) self.bad_acks +%= 1;
        if (iwdt_status.carriesCount(written)) self.frozen_writes +%= 1;
        self.flags = iwdt_status.ack(self.flags, written);
    }

    pub fn read(self: *Iwdt, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const word: u16 = switch (offset & ~@as(u32, 1)) {
            off.rr => @intFromBool(self.sequence.pending()) * iwdt_refresh.byte.second,
            off.cr => self.iwdtcr,
            off.sr => iwdt_status.value(self.counter, self.flags),
            off.rcr => self.iwdtrcr,
            off.cstpr => self.iwdtcstpr,
            else => 0,
        };
        if (width >= 2 and offset & 1 == 0) return word;
        const shift: u4 = @intCast((offset & 1) * 8);
        return (@as(u32, word) >> shift) & 0xFF;
    }

    pub fn write(self: *Iwdt, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        switch (offset & ~@as(u32, 1)) {
            off.rr => self.refreshWrite(@truncate(value)),
            off.cr => self.iwdtcr = merge(self.iwdtcr, offset, width, value),
            off.sr => self.ackWrite(merge(iwdt_status.value(self.counter, self.flags), offset, width, value)),
            off.rcr => self.iwdtrcr = @truncate(merge(self.iwdtrcr, offset, width, value)),
            off.cstpr => self.iwdtcstpr = @truncate(merge(self.iwdtcstpr, offset, width, value)),
            else => {},
        }
    }

    pub fn block(self: *Iwdt) periph.Block {
        return .{
            .name = "IWDT",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// A halfword store carries the whole register; a byte store replaces one
/// half of it and leaves the other standing.
fn merge(current: u16, offset: u32, width: u3, value: u32) u16 {
    if (width >= 2 and offset & 1 == 0) return @truncate(value);
    const shift: u4 = @intCast((offset & 1) * 8);
    const keep: u16 = if (shift == 0) 0xFF00 else 0x00FF;
    return (current & keep) | (@as(u16, @truncate(value & 0xFF)) << shift);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Iwdt = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Iwdt = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const test_iwdt = @This();

fn refreshed(unit: *test_iwdt.Iwdt) void {
    unit.write(test_iwdt.win_base + test_iwdt.off.rr, 1, test_iwdt.refresh.byte.first);
    unit.write(test_iwdt.win_base + test_iwdt.off.rr, 1, test_iwdt.refresh.byte.second);
}

test "an untouched block is quiet and its counter is not running" {
    var unit = test_iwdt.Iwdt.init();
    try std.testing.expect(unit.quiet());
    const start = unit.counter;
    unit.tick();
    try std.testing.expectEqual(start, unit.counter);
}

test "the two-byte sequence arms the counter" {
    var unit = test_iwdt.Iwdt.init();
    refreshed(&unit);
    try std.testing.expect(unit.armed);
    try std.testing.expectEqual(@as(u32, 1), unit.refreshes);
}

test "a single write to IWDTRR refreshes nothing" {
    var unit = test_iwdt.Iwdt.init();
    unit.write(test_iwdt.win_base + test_iwdt.off.rr, 1, test_iwdt.refresh.byte.second);
    try std.testing.expect(!unit.armed);
    try std.testing.expectEqual(@as(u32, 0), unit.refreshes);
    try std.testing.expectEqual(@as(u32, 1), unit.dropped);
}

test "an armed counter falls one count per tick" {
    var unit = test_iwdt.Iwdt.init();
    refreshed(&unit);
    const start = unit.reload();
    unit.tick();
    try std.testing.expectEqual(start - 1, unit.counter);
    try std.testing.expectEqual(
        @as(u32, start - 1),
        unit.read(test_iwdt.win_base + test_iwdt.off.sr, 2),
    );
}

test "a refresh puts the counter back to reload" {
    var unit = test_iwdt.Iwdt.init();
    refreshed(&unit);
    unit.tick();
    unit.tick();
    refreshed(&unit);
    try std.testing.expectEqual(unit.reload(), unit.counter);
}

test "an unfed counter underflows and latches UNDFF" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300; // TOPS=0 (128 cycles), CKS=/1, open window.
    refreshed(&unit);
    unit.tickFor(128 * unit.nsPerCount());
    try std.testing.expectEqual(@as(u32, 1), unit.underflows);
    try std.testing.expect(unit.read(test_iwdt.win_base + test_iwdt.off.sr, 2) & test_iwdt.status.field.undff != 0);
}

test "an underflow asks for reset when RSTIRQS is set and NMI when clear" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300;
    refreshed(&unit);
    unit.tickFor(128 * unit.nsPerCount());
    try std.testing.expect(!unit.reset_requested);
    try std.testing.expectEqual(@as(u32, 1), unit.nmis);
    try std.testing.expect(unit.takeNmi());
    try std.testing.expect(!unit.takeNmi());

    var armed = test_iwdt.Iwdt.init();
    armed.iwdtcr = 0x3300;
    armed.write(test_iwdt.win_base + test_iwdt.off.rcr, 1, test_iwdt.reset_control.rstirqs);
    refreshed(&armed);
    armed.tickFor(128 * armed.nsPerCount());
    try std.testing.expect(armed.reset_requested);
    try std.testing.expect(!armed.takeNmi());
}

test "the counter keeps running past an underflow, since software cannot stop it" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300;
    refreshed(&unit);
    unit.tickFor(129 * unit.nsPerCount());
    try std.testing.expect(unit.armed);
    try std.testing.expectEqual(@as(u16, 126), unit.counter);
}

test "the driver's own status clear takes the flag off and never moves the counter" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300;
    refreshed(&unit);
    unit.tickFor(128 * unit.nsPerCount());
    const before = unit.counter;
    const read_back = unit.read(test_iwdt.win_base + test_iwdt.off.sr, 2);
    unit.write(test_iwdt.win_base + test_iwdt.off.sr, 2, read_back & ~@as(u32, test_iwdt.status.field.flags));
    try std.testing.expectEqual(@as(u16, 0), unit.flags);
    try std.testing.expectEqual(before, unit.counter);
    try std.testing.expectEqual(@as(u32, 1), unit.frozen_writes);
}

test "a write-one ack clears nothing and is counted" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300;
    refreshed(&unit);
    unit.tickFor(128 * unit.nsPerCount());
    unit.write(test_iwdt.win_base + test_iwdt.off.sr, 2, test_iwdt.status.field.flags);
    try std.testing.expect(unit.flags & test_iwdt.status.field.undff != 0);
    try std.testing.expectEqual(@as(u32, 1), unit.bad_acks);
}

test "IWDTCR and IWDTCSTPR hold what they are given" {
    var unit = test_iwdt.Iwdt.init();
    unit.write(test_iwdt.win_base + test_iwdt.off.cr, 2, 0x3312);
    unit.write(test_iwdt.win_base + test_iwdt.off.cstpr, 1, test_iwdt.count_stop.slcstp);
    try std.testing.expectEqual(@as(u32, 0x3312), unit.read(test_iwdt.win_base + test_iwdt.off.cr, 2));
    try std.testing.expectEqual(
        @as(u32, test_iwdt.count_stop.slcstp),
        unit.read(test_iwdt.win_base + test_iwdt.off.cstpr, 1),
    );
}

test "a byte store replaces one half of IWDTCR and leaves the other" {
    var unit = test_iwdt.Iwdt.init();
    unit.write(test_iwdt.win_base + test_iwdt.off.cr, 2, 0x1234);
    unit.write(test_iwdt.win_base + test_iwdt.off.cr + 1, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0xAB34), unit.read(test_iwdt.win_base + test_iwdt.off.cr, 2));
}

test "the block covers the window the header gives it" {
    var unit = test_iwdt.Iwdt.init();
    const desc = unit.block();
    try std.testing.expectEqual(@as(u32, 0x4020_2200), desc.base);
    try std.testing.expectEqual(@as(u32, 0x0C), desc.size);
    try std.testing.expectEqualStrings("IWDT", desc.name);
}

test "an erased OFS0 keeps the counter stopped through every refresh" {
    var unit = test_iwdt.Iwdt.init();
    unit.applyOptionWord(test_iwdt.ofs0.erased);
    refreshed(&unit);
    refreshed(&unit);
    try std.testing.expect(!unit.armed);
    try std.testing.expectEqual(@as(u32, 0), unit.refreshes);
    try std.testing.expectEqual(@as(u32, 2), unit.stopped_refreshes);
    try std.testing.expect(unit.stoppedByOptions());
    unit.tickFor(10_000_000_000);
    try std.testing.expectEqual(@as(u32, 0), unit.underflows);
    try std.testing.expectEqual(@as(u16, 2047), unit.counter);
}

test "an erased OFS0 that nothing refreshes stays quiet" {
    var unit = test_iwdt.Iwdt.init();
    unit.applyOptionWord(test_iwdt.ofs0.erased);
    try std.testing.expect(unit.quiet());
}

test "an auto-start OFS0 applies TOPS, CKS, window, RSTIRQS, and STPCTL" {
    var unit = test_iwdt.Iwdt.init();
    // Auto-start, TOPS=1 (512 cycles -> reload 511), CKS=0 (/1), RPSS=2 (75% -> 384),
    // RPES=2 (25% -> 128), RSTIRQS=0 (NMI), STPCTL=1 (stop in low power).
    const word: u32 = (1 << test_iwdt.ofs0.field.tops_shift) |
        (0 << test_iwdt.ofs0.field.cks_shift) |
        (2 << test_iwdt.ofs0.field.rpes_shift) |
        (2 << test_iwdt.ofs0.field.rpss_shift) |
        test_iwdt.ofs0.field.stpctl;
    unit.applyOptionWord(word);
    try std.testing.expect(unit.armed);
    try std.testing.expect(!unit.stoppedByOptions());
    try std.testing.expectEqual(@as(u16, 511), unit.counter);
    try std.testing.expect(unit.stopsInLowPower());

    // Early refresh before window opens (counter=511 > 384) latches REFEF and NMI, no reload.
    refreshed(&unit);
    try std.testing.expectEqual(@as(u32, 1), unit.early);
    try std.testing.expect(unit.flags & test_iwdt.status.field.refef != 0);
    try std.testing.expect(unit.takeNmi());
    try std.testing.expectEqual(@as(u16, 511), unit.counter);

    // Count down into the window (511 - 200 = 311, inside [128, 384]) -> refresh reloads!
    unit.tickFor(200 * unit.nsPerCount());
    try std.testing.expectEqual(@as(u16, 311), unit.counter);
    try std.testing.expect(unit.windowOpen());
    refreshed(&unit);
    try std.testing.expectEqual(@as(u32, 1), unit.refreshes);
    try std.testing.expectEqual(@as(u16, 511), unit.counter);

    // Freezing via SLCSTP stops counting and cancels due time until thawed.
    unit.setLowPower(true);
    try std.testing.expectEqual(@as(?u64, null), unit.underflowDueAt(0));
    unit.tickFor(1000 * unit.nsPerCount());
    try std.testing.expectEqual(@as(u16, 511), unit.counter);
    unit.setLowPower(false);
    unit.tickFor(10 * unit.nsPerCount());
    try std.testing.expectEqual(@as(u16, 501), unit.counter);
}

test "an IWDT underflow lands at the exact ~15 kHz virtual ns its due time names" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300; // TOPS=0 (128), CKS=/1 (66_666 ns/count).
    try std.testing.expectEqual(@as(?u64, null), unit.underflowDueAt(0));
    refreshed(&unit);
    const due = unit.underflowDueAt(0).?;
    try std.testing.expectEqual(@as(u64, 128 * 66_666), due);
    unit.tickFor(due - 1);
    try std.testing.expectEqual(@as(u32, 0), unit.underflows);
    unit.tickFor(1);
    try std.testing.expectEqual(@as(u32, 1), unit.underflows);
    unit.counter = 0;
    try std.testing.expectEqual(@as(?u64, 9 + 66_666), unit.underflowDueAt(9));
}

test "the IWDT counts the virtual ns that passed across short boundaries" {
    var unit = test_iwdt.Iwdt.init();
    unit.iwdtcr = 0x3300; // 66_666 ns/count
    unit.armed = true;
    unit.counter = 2;
    unit.tickFor(30_000);
    unit.tickFor(36_665);
    try std.testing.expectEqual(@as(u16, 2), unit.counter);
    unit.tickFor(1);
    try std.testing.expectEqual(@as(u16, 1), unit.counter);
    unit.tickFor(2 * 66_666);
    try std.testing.expectEqual(@as(u32, 1), unit.underflows);
}

test "an armed IWDT puts its underflow on the queue, and only once" {
    var queue = chip_root.periph.clocks.event_queue.EventQueue{};
    var unit = test_iwdt.Iwdt.init();
    try unit.arm(&queue, 0);
    try std.testing.expectEqual(@as(?u64, null), queue.next());
    refreshed(&unit);
    try unit.arm(&queue, 1_000);
    try unit.arm(&queue, 1_000);
    try std.testing.expectEqual(@as(usize, 1), queue.count);
    try std.testing.expectEqual(unit.underflowDueAt(1_000), queue.next());
    try std.testing.expectEqual(chip_root.periph.wdt.clock.queue_id.iwdt, queue.items[0].id);
}

test "the IWDT's due time takes off the ns already carried toward its next count" {
    var unit = test_iwdt.Iwdt.init();
    refreshed(&unit);
    const plain = unit.underflowDueAt(0).?;
    unit.carry_ns = 20_000;
    try std.testing.expectEqual(plain - 20_000, unit.underflowDueAt(0).?);
}

test {
    _ = iwdt_ofs0;
    _ = iwdt_refresh;
    _ = iwdt_status;
    _ = option_memory;
    _ = wdt_clock;
}

test "IWDT underflowDueAt saturates at maxInt(u64) and zero without overflow or underflow" {
    var unit = test_iwdt.Iwdt.init();
    refreshed(&unit);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), unit.underflowDueAt(std.math.maxInt(u64)));
    unit.carry_ns = unit.nsPerCount() * 10_000;
    try std.testing.expectEqual(@as(?u64, 0), unit.underflowDueAt(0));
}
