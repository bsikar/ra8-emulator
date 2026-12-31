//! WDT0 window watchdog at 0x4020_2600 (HUM Ch 27).
//! WDTRR accepts 0x00 then 0xFF; WDTCR sets timeout/divider/window edges.
//! Refresh outside RPSS/RPES latches REFEF and does not reload. Underflow
//! latches UNDFF; WDTRCR.RSTIRQS selects reset instead of NMI/IRQ.
//! Both status flags clear only on a write of zero (Ch 27.2.3, p 1076).
//!
//! CNTVAL counts TOPS cycles minus one after reload; clock.zig supplies the
//! measured count rate. Control registers accept one write after reset
//! (Ch 27.3.2; write_once.zig), including WDTCSTPR's sleep-stop policy.
//! WDTRCR retains unimplemented bits, and odd-byte accesses above the 8-bit
//! controls retain the model's existing narrow-access behavior.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const clock = @import("clock.zig");
const event_queue = @import("../time/event_queue.zig");
const periph = @import("../registry.zig");
pub const wdt1 = @import("wdt1.zig");
pub const write_once = @import("write_once.zig");

/// WDT0 geometry (ra8_hal/regs/wdt.zig, r_wdt_regs_t; HUM Ch 27.2 p 1070).
pub const win_base: u32 = 0x4020_2600;
pub const win_span: u32 = 0x10;

pub const off = struct {
    pub const wdtrr: u32 = 0x00;
    pub const wdtcr: u32 = 0x02;
    pub const wdtsr: u32 = 0x04;
    pub const wdtrcr: u32 = 0x06;
    pub const wdtcstpr: u32 = 0x08;
};

/// The refresh register takes a two-byte sequence, not a value.
pub const refresh = struct {
    pub const first: u8 = 0x00;
    pub const second: u8 = 0xFF;
};

/// WDTCR fields (HUM Ch 27.2.2 p 1072).
pub const control = struct {
    const tops: u16 = 0x0003;
    const cks: u16 = 0x00F0;
    const cks_shift: u4 = 4;
    const rpes: u16 = 0x0300;
    const rpes_shift: u4 = 8;
    const rpss: u16 = 0x3000;
    const rpss_shift: u4 = 12;
};

/// WDTSR fields (HUM Ch 27.2.3 p 1076). Both flags are write-ZERO-to-clear.
pub const status = struct {
    pub const cntval: u16 = 0x3FFF;
    pub const undff: u16 = 0x4000;
    pub const refef: u16 = 0x8000;
    pub const flags: u16 = undff | refef;
};

/// WDTRCR (HUM Ch 27.2.4 p 1077): what an underflow or refresh error does.
pub const reset_control = struct {
    pub const rstirqs: u8 = 0x80;
};

/// WDTCSTPR (HUM Ch 27.2.5 p 1262): SLCSTP is the only bit there is, and it
/// halts the counter while the CPU is asleep.
pub const count_stop = struct {
    pub const slcstp: u8 = 0x80;
};

/// TOPS[1:0]: the counter's full reload, in watchdog cycles.
const tops_cycles = [4]u32{ 1024, 4096, 8192, 16384 };

/// RPSS[1:0]: where the permitted window opens, as a percentage of the count
/// still to run. 100% means the window is open from the reload.
const window_start_percent = [4]u8{ 25, 50, 75, 100 };

/// RPES[1:0]: where the window closes. 0% means it stays open to underflow.
const window_end_percent = [4]u8{ 75, 50, 25, 0 };

/// The largest count CNTVAL can hold.
const max_count: u32 = status.cntval;

pub const Wdt = struct {
    pub const EventHook = struct {
        context: *anyopaque,
        refreshErrorFn: *const fn (*anyopaque) void,
        underflowFn: *const fn (*anyopaque) void,
    };

    wdtcr: u16 = 0,
    wdtrcr: u8 = 0,
    wdtcstpr: u8 = 0,
    /// Which control registers have spent their one post-reset write.
    once: write_once.Once = .{},
    last_rr: u8 = 0xFF,
    armed: bool = false,
    counter: u32 = 0,
    /// Ticks run since the counter last moved.
    pace: u32 = 0,
    /// Virtual ns toward the next tick, left over from the last boundary.
    carry_ns: u64 = 0,
    flags: u16 = 0,
    /// Refreshes that reloaded the counter.
    refreshes: u32 = 0,
    /// Refreshes refused because the window was not open yet.
    early: u32 = 0,
    /// Underflows reached.
    underflows: u32 = 0,
    /// Set once an underflow or refresh error asked for a reset in RSTIRQS
    /// mode. The reset itself belongs to the reset block, which is not ported
    /// yet, so the request is latched and reported rather than performed.
    reset_requested: bool = false,
    /// Acks that cleared nothing because they wrote a one at a flag.
    bad_acks: u32 = 0,
    /// Control-register stores that landed nowhere because that register had
    /// already had its one write.
    locked_writes: u32 = 0,

    event_hook: ?EventHook = null,
    pub fn init() Wdt {
        return .{};
    }

    pub fn quiet(self: *const Wdt) bool {
        return !self.armed and self.refreshes == 0 and self.flags == 0 and
            self.early == 0 and self.bad_acks == 0 and self.locked_writes == 0;
    }

    /// The full reload for the programmed TOPS, in watchdog counts: a
    /// 1024-cycle period reloads to 1023 and counts down to zero.
    pub fn reload(self: *const Wdt) u32 {
        return @min(tops_cycles[self.wdtcr & control.tops] - 1, max_count);
    }

    /// True while the counter sits inside the refresh window RPSS/RPES marks
    /// out. Both edges are percentages of the FULL timeout, the TOPS cycle
    /// count, not of the reload one below it: ra8_hal/wdt.zig says so for both
    /// fields, and wdt_window_demo bounds its own refreshes at 25% and 75%
    /// of 1024, 256 and 768. Taken against the 1023 reload, 75% came out at
    /// 767 and the demo's refresh at 768 was refused. Both edges inclusive.
    pub fn windowOpen(self: *const Wdt) bool {
        const edges = self.windowCounts();
        return self.counter <= edges.opens and self.counter >= edges.closes;
    }

    /// The counter values the window opens and closes at, both inclusive.
    fn windowCounts(self: *const Wdt) struct { opens: u32, closes: u32 } {
        const full = tops_cycles[self.wdtcr & control.tops];
        return .{
            .opens = percentOf(full, window_start_percent[(self.wdtcr & control.rpss) >> control.rpss_shift]),
            .closes = percentOf(full, window_end_percent[(self.wdtcr & control.rpes) >> control.rpes_shift]),
        };
    }

    /// The virtual ns the window next opens and closes at, from `now_ns`.
    /// Null for an edge already passed, for a window that stays open to
    /// underflow (RPES 0%), and for both while disarmed. The counter
    /// reaches `v` after `counter - v` counts, less the ticks already paced.
    pub fn windowEdgesAt(self: *const Wdt, now_ns: u64) WindowEdges {
        if (!self.armed) return .{};
        const edges = self.windowCounts();
        const opens_at = if (self.counter > edges.opens) self.reachesAt(edges.opens, now_ns) else null;
        const closes_at = if (edges.closes > 0 and
            self.counter >= edges.closes) self.reachesAt(edges.closes - 1, now_ns) else null;
        return .{ .opens_at = opens_at, .closes_at = closes_at };
    }

    fn reachesAt(self: *const Wdt, value: u32, now_ns: u64) u64 {
        const per = clock.ticksPerCount(@truncate((self.wdtcr & control.cks) >> control.cks_shift));
        const ticks = (@as(u128, self.counter -| value) * per) -| self.pace;
        const at = (@as(u128, now_ns) + ticks * clock.ns_per_tick) -| self.carry_ns;
        return @intCast(@min(at, std.math.maxInt(u64)));
    }

    /// Advance `pace`, `counter`, and underflow in O(1) for `elapsed_ns`.
    pub fn tickFor(self: *Wdt, elapsed_ns: u64) void {
        if (!self.armed) return;
        const n = clock.ticksIn(&self.carry_ns, elapsed_ns);
        if (n == 0) return;
        const per: u64 = clock.ticksPerCount(@truncate((self.wdtcr & control.cks) >> control.cks_shift));
        const extra: u128 = if (self.pace >= per) 1 else 0;
        const total_pace: u128 = if (extra != 0) n - 1 else @as(u128, self.pace) + n;
        const counts: u128 = extra + total_pace / per;
        if (counts > self.counter) {
            self.counter = 0;
            self.pace = 0;
            self.count();
            return;
        }
        self.counter -= @intCast(counts);
        self.pace = @intCast(total_pace % per);
    }

    /// One run-loop chunk. The counter moves once every
    /// `clock.ticksPerCount` of these at the programmed divider.
    pub fn tick(self: *Wdt) void {
        if (!self.armed) return;
        self.pace += 1;
        if (self.pace < clock.ticksPerCount(@truncate((self.wdtcr & control.cks) >> control.cks_shift))) return;
        self.pace = 0;
        self.count();
    }

    /// The virtual ns the next underflow lands at, from `now_ns`, at the
    /// per-tick pacing: `counter + 1` counts, each `ticksPerCount` ticks, less
    /// the ticks already paced toward the first and the ns already carried
    /// toward the next tick. Null while disarmed.
    pub fn underflowDueAt(self: *const Wdt, now_ns: u64) ?u64 {
        if (!self.armed) return null;
        const per = clock.ticksPerCount(@truncate((self.wdtcr & control.cks) >> control.cks_shift));
        const ticks = ((@as(u128, self.counter) + 1) * per) -| self.pace;
        const at = (@as(u128, now_ns) + ticks * clock.ns_per_tick) -| self.carry_ns;
        return @intCast(@min(at, std.math.maxInt(u64)));
    }

    /// Put the next underflow on `queue` under `clock.queue_id.wdt`, and the
    /// next window edge under `clock.queue_id.wdt_window`, dropping whatever
    /// was there. Called every boundary, so a refresh, a start and an
    /// underflow all re-arm, and a disarmed counter leaves nothing queued.
    pub fn arm(self: *const Wdt, queue: *event_queue.EventQueue, now_ns: u64) event_queue.Error!void {
        _ = queue.cancel(clock.queue_id.wdt);
        _ = queue.cancel(clock.queue_id.wdt_window);
        const at = self.underflowDueAt(now_ns) orelse return;
        try queue.schedule(at, clock.queue_id.wdt);
        const edges = self.windowEdgesAt(now_ns);
        if (edges.opens_at orelse edges.closes_at) |edge| try queue.schedule(edge, clock.queue_id.wdt_window);
    }

    /// One watchdog count. An armed counter that reaches zero underflows
    /// once: the flag latches, a reset is asked for in RSTIRQS mode, and the
    /// counter disarms so it cannot fire again unrefreshed.
    pub fn count(self: *Wdt) void {
        if (!self.armed) return;
        if (self.counter > 0) {
            self.counter -= 1;
            return;
        }
        self.armed = false;
        self.underflows +%= 1;
        if (self.event_hook) |hook| hook.underflowFn(hook.context);
        self.flags |= status.undff;
        if (self.wdtrcr & reset_control.rstirqs != 0) self.reset_requested = true;
    }

    /// The 0x00 then 0xFF sequence. The first one arms a stopped counter; any
    /// later one is a reload, and a reload before the window opens is a
    /// refresh error that reloads nothing.
    fn refreshWrite(self: *Wdt, byte: u8) void {
        defer self.last_rr = byte;
        if (self.last_rr != refresh.first or byte != refresh.second) return;
        if (self.armed and !self.windowOpen()) {
            self.early +%= 1;
            if (self.event_hook) |hook| hook.refreshErrorFn(hook.context);
            self.flags |= status.refef;
            if (self.wdtrcr & reset_control.rstirqs != 0) self.reset_requested = true;
            return;
        }
        self.armed = true;
        self.counter = self.reload();
        self.pace = 0;
        self.refreshes +%= 1;
    }

    /// WDTSR takes a write of zero at a flag to clear it. A write of one
    /// leaves it standing, and cannot set it either.
    fn ackWrite(self: *Wdt, value: u16) void {
        const held = self.flags & status.flags;
        const ones = value & held;
        if (ones != 0) self.bad_acks +%= 1;
        self.flags = ones;
    }

    /// Ask one of the three locked control registers for its one post-reset
    /// write. True means the store lands nowhere: HUM Ch 27.3.2 gives each of
    /// them a single write and nothing reopens them short of a reset. The
    /// width does not matter, so a driver that programmes WDTCR as two byte
    /// stores spends the register's one write on the first of them.
    fn locked(self: *Wdt, which: write_once.Register) bool {
        if (self.once.claim(which)) return false;
        self.locked_writes +%= 1;
        return true;
    }

    pub fn read(self: *Wdt, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const word: u16 = switch (offset & ~@as(u32, 1)) {
            off.wdtcr => self.wdtcr,
            off.wdtsr => @as(u16, @intCast(self.counter & status.cntval)) | self.flags,
            off.wdtrcr => self.wdtrcr,
            off.wdtcstpr => self.wdtcstpr,
            // WDTRR reads 0 outside a refresh sequence (HUM Ch 27.2.1).
            else => 0,
        };
        if (width >= 2 and offset & 1 == 0) return word;
        const shift: u4 = @intCast((offset & 1) * 8);
        return (@as(u32, word) >> shift) & 0xFF;
    }

    pub fn write(self: *Wdt, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        switch (offset & ~@as(u32, 1)) {
            off.wdtrr => self.refreshWrite(@truncate(value)),
            off.wdtcr => if (!self.locked(.control)) {
                self.wdtcr = self.merge(self.wdtcr, offset, width, value);
            },
            off.wdtsr => self.ackWrite(
                self.merge(
                    self.flags | @as(u16, @intCast(self.counter & status.cntval)),
                    offset,
                    width,
                    value,
                ),
            ),
            off.wdtrcr => if (!self.locked(.reset_control)) {
                self.wdtrcr = @truncate(self.merge(self.wdtrcr, offset, width, value));
            },
            off.wdtcstpr => if (!self.locked(.count_stop)) {
                self.wdtcstpr = @truncate(self.merge(
                    self.wdtcstpr,
                    offset,
                    width,
                    value,
                ) & @as(u16, count_stop.slcstp));
            },
            else => {},
        }
    }

    /// A halfword store carries the whole register; a byte store replaces one
    /// half of it and leaves the other standing.
    fn merge(self: *const Wdt, current: u16, offset: u32, width: u3, value: u32) u16 {
        _ = self;
        if (width >= 2 and offset & 1 == 0) return @truncate(value);
        const shift: u4 = @intCast((offset & 1) * 8);
        const keep: u16 = if (shift == 0) 0xFF00 else 0x00FF;
        return (current & keep) | (@as(u16, @truncate(value & 0xFF)) << shift);
    }

    pub fn block(self: *Wdt) periph.Block {
        return .{
            .name = "WDT0",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// When the refresh window next opens and closes, in virtual ns.
pub const WindowEdges = struct {
    opens_at: ?u64 = null,
    closes_at: ?u64 = null,
};

fn percentOf(full: u32, percent: u8) u32 {
    return @intCast((@as(u64, full) * percent) / 100);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Wdt = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Wdt = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The WDTCR word for a timeout period, divider and window pair, so firmware
/// and tests say what they mean instead of assembling bit fields by hand.
pub fn controlWord(tops: u2, cks: u4, rpss: u2, rpes: u2) u16 {
    return @as(u16, tops) |
        (@as(u16, cks) << control.cks_shift) |
        (@as(u16, rpes) << control.rpes_shift) |
        (@as(u16, rpss) << control.rpss_shift);
}

const test_wdt = @This();

const test_periph = chip_root.periph.registry;

/// A watchdog with the shortest timeout and a window that is open from the
/// reload, which is what a firmware that does not care about the window sets.
fn openWindow() test_wdt.Wdt {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0, 3, 3));
    return unit;
}

fn test_refresh(unit: *test_wdt.Wdt) void {
    unit.write(test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.first);
    unit.write(test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.second);
}

fn statusOf(unit: *test_wdt.Wdt) u16 {
    return @truncate(unit.read(test_wdt.win_base + test_wdt.off.wdtsr, 2));
}

test "a watchdog nobody has refreshed counts nothing and reads clean" {
    var unit = openWindow();
    for (0..64) |_| {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u16, 0), statusOf(&unit));
    // Programming WDTCR is not touching the watchdog: nothing counts until a
    // refresh arms it, so the run stays out of the report.
    try std.testing.expect(unit.quiet());
}

test "the first refresh arms the counter at the programmed reload" {
    var unit = openWindow();
    test_refresh(&unit);
    try std.testing.expect(unit.armed);
    try std.testing.expectEqual(unit.reload(), unit.counter);
    try std.testing.expectEqual(@as(u16, @intCast(unit.reload())), statusOf(&unit));
}

test "a lone 0xFF is not a refresh sequence" {
    var unit = openWindow();
    unit.write(test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.second);
    try std.testing.expect(!unit.armed);
    try std.testing.expectEqual(@as(u32, 0), unit.refreshes);
}

test "an armed counter runs down a count at a time" {
    var unit = openWindow();
    test_refresh(&unit);
    const start = unit.counter;
    for (0..3) |_| {
        unit.count();
    }
    try std.testing.expectEqual(start - 3, unit.counter);
}

test "a longer timeout period reloads further, which dev flattens to one constant" {
    var short = test_wdt.Wdt.init();
    short.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0, 3, 3));
    var long = test_wdt.Wdt.init();
    long.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(3, 0, 3, 3));
    try std.testing.expect(long.reload() > short.reload());
}

test "the divider slows the count and leaves the reload alone" {
    var plain = test_wdt.Wdt.init();
    plain.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 1, 3, 3));
    var divided = test_wdt.Wdt.init();
    divided.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 4, 3, 3));
    try std.testing.expectEqual(plain.reload(), divided.reload());
}

test "a 1024-cycle period reloads CNTVAL to 1023, the count the firmware compares" {
    var unit = openWindow();
    test_refresh(&unit);
    try std.testing.expectEqual(@as(u16, 1023), statusOf(&unit));
}

test "the counter moves once per ticksPerCount ticks, not once a tick" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 1, 3, 3));
    test_refresh(&unit);
    const step = test_wdt.clock.ticksPerCount(1);
    for (0..step - 1) |_| {
        unit.tick();
    }
    try std.testing.expectEqual(unit.reload(), unit.counter);
    unit.tick();
    try std.testing.expectEqual(unit.reload() - 1, unit.counter);
}

test "a refresh starts the next count afresh" {
    var unit = openWindow();
    test_refresh(&unit);
    for (0..test_wdt.clock.ticksPerCount(0) - 1) |_| {
        unit.tick();
    }
    test_refresh(&unit);
    unit.tick();
    try std.testing.expectEqual(unit.reload(), unit.counter);
}

test "a 50 ms supervisor at TOPS 1024, CKS /4 never runs its watchdog out" {
    // wdt_supervisor_demo: refresh every 50 ms, 1000 ticks of 50000
    // instructions at 1e9 instructions a second.
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 1, 3, 3));
    for (0..40) |_| {
        test_refresh(&unit);
        for (0..1000) |_| {
            unit.tick();
        }
    }
    try std.testing.expectEqual(@as(u32, 0), unit.underflows);
    try std.testing.expectEqual(@as(u32, 40), unit.refreshes);
}

test "a refresh before the window opens is refused and latches REFEF" {
    var unit = test_wdt.Wdt.init();
    // RPSS 25%: the window opens only once three quarters of the count is gone.
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0, 0, 3));
    test_refresh(&unit);
    const loaded = unit.counter;
    unit.count();
    test_refresh(&unit);
    try std.testing.expectEqual(@as(u32, 1), unit.early);
    try std.testing.expectEqual(loaded - 1, unit.counter);
    try std.testing.expect(statusOf(&unit) & test_wdt.status.refef != 0);
}

test "the same refresh inside the window reloads and latches nothing" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0, 0, 3));
    test_refresh(&unit);
    while (unit.counter > unit.reload() / 4) {
        unit.count();
    }
    test_refresh(&unit);
    try std.testing.expectEqual(@as(u32, 0), unit.early);
    try std.testing.expectEqual(@as(u32, 2), unit.refreshes);
    try std.testing.expectEqual(@as(u16, 0), statusOf(&unit) & test_wdt.status.flags);
}

test "a refresh after the window closes is refused as well" {
    var unit = test_wdt.Wdt.init();
    // RPES 75%: the window shuts once a quarter of the count has gone.
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0, 3, 0));
    test_refresh(&unit);
    while (unit.counter > (unit.reload() * 3) / 4) {
        unit.count();
    }
    unit.count();
    test_refresh(&unit);
    try std.testing.expectEqual(@as(u32, 1), unit.early);
    try std.testing.expect(statusOf(&unit) & test_wdt.status.refef != 0);
}

test "running out latches UNDFF once and stops the counter" {
    var unit = openWindow();
    test_refresh(&unit);
    for (0..unit.reload() + 8) |_| {
        unit.count();
    }
    try std.testing.expectEqual(@as(u32, 1), unit.underflows);
    try std.testing.expect(!unit.armed);
    try std.testing.expect(statusOf(&unit) & test_wdt.status.undff != 0);
}

test "an underflow in reset mode asks for a reset, in IRQ mode it does not" {
    var irq = openWindow();
    test_refresh(&irq);
    for (0..irq.reload() + 1) |_| {
        irq.count();
    }
    try std.testing.expect(!irq.reset_requested);

    var reset = openWindow();
    reset.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    test_refresh(&reset);
    for (0..reset.reload() + 1) |_| {
        reset.count();
    }
    try std.testing.expect(reset.reset_requested);
}

test "a refresh error in reset mode asks for a reset too" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0, 0, 3));
    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    test_refresh(&unit);
    unit.count();
    test_refresh(&unit);
    try std.testing.expect(unit.reset_requested);
}

test "a flag is cleared by writing zero at it, and a one clears nothing" {
    var unit = openWindow();
    test_refresh(&unit);
    for (0..unit.reload() + 1) |_| {
        unit.count();
    }
    try std.testing.expect(statusOf(&unit) & test_wdt.status.undff != 0);

    // The ack every other flag on this part wants: write the bit as a one.
    unit.write(test_wdt.win_base + test_wdt.off.wdtsr, 2, test_wdt.status.undff);
    try std.testing.expect(statusOf(&unit) & test_wdt.status.undff != 0);
    try std.testing.expectEqual(@as(u32, 1), unit.bad_acks);

    unit.write(test_wdt.win_base + test_wdt.off.wdtsr, 2, 0);
    try std.testing.expectEqual(@as(u16, 0), statusOf(&unit) & test_wdt.status.flags);
}

test "a write cannot raise a flag that is not latched" {
    var unit = openWindow();
    unit.write(test_wdt.win_base + test_wdt.off.wdtsr, 2, test_wdt.status.flags);
    try std.testing.expectEqual(@as(u16, 0), statusOf(&unit) & test_wdt.status.flags);
}

test "WDTCR and WDTRCR read back, a byte at a time as well" {
    var unit = test_wdt.Wdt.init();
    const word = test_wdt.controlWord(2, 5, 1, 2);
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, word);
    try std.testing.expectEqual(@as(u32, word), unit.read(test_wdt.win_base + test_wdt.off.wdtcr, 2));
    try std.testing.expectEqual(@as(u32, word & 0xFF), unit.read(test_wdt.win_base + test_wdt.off.wdtcr, 1));
    try std.testing.expectEqual(@as(u32, word >> 8), unit.read(test_wdt.win_base + test_wdt.off.wdtcr + 1, 1));

    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    try std.testing.expectEqual(
        @as(u32, test_wdt.reset_control.rstirqs),
        unit.read(test_wdt.win_base + test_wdt.off.wdtrcr, 1),
    );
}

test "an untouched watchdog stays out of the report" {
    var unit = test_wdt.Wdt.init();
    try std.testing.expect(unit.quiet());
    for (0..16) |_| {
        unit.tick();
    }
    try std.testing.expect(unit.quiet());
}

test "the block answers on the bus at its documented address" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = openWindow();
    try bus.add(unit.block());

    bus.write(test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.first);
    bus.write(test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.second);
    try std.testing.expect(unit.armed);
    try std.testing.expectEqual(@as(u32, unit.reload()), bus.read(test_wdt.win_base + test_wdt.off.wdtsr, 2));
}

test "the Non-secure alias reaches the same watchdog" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = openWindow();
    try bus.add(unit.block());

    bus.write(test_periph.ns_offset + test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.first);
    bus.write(test_periph.ns_offset + test_wdt.win_base + test_wdt.off.wdtrr, 1, test_wdt.refresh.second);
    try std.testing.expectEqual(@as(u32, 1), unit.refreshes);
}

test "WDTCSTPR reads zero out of reset and keeps the one value it is given" {
    var unit = test_wdt.Wdt.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_wdt.win_base + test_wdt.off.wdtcstpr, 1));
    unit.write(test_wdt.win_base + test_wdt.off.wdtcstpr, 1, test_wdt.count_stop.slcstp);
    try std.testing.expectEqual(
        @as(u32, test_wdt.count_stop.slcstp),
        unit.read(test_wdt.win_base + test_wdt.off.wdtcstpr, 1),
    );
    // ra8_wdt_exit_stop writes 0 here expecting the counter to run in Sleep
    // again. HUM Ch 27.3.2 says the register has already had its one write.
    unit.write(test_wdt.win_base + test_wdt.off.wdtcstpr, 1, 0);
    try std.testing.expectEqual(
        @as(u32, test_wdt.count_stop.slcstp),
        unit.read(test_wdt.win_base + test_wdt.off.wdtcstpr, 1),
    );
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
}

test "WDTCSTPR keeps only SLCSTP, the one bit the register implements" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcstpr, 1, 0x7F);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_wdt.win_base + test_wdt.off.wdtcstpr, 1));
}

test "a second WDTCR store lands nowhere and the first settings stand" {
    var unit = openWindow();
    const first = unit.read(test_wdt.win_base + test_wdt.off.wdtcr, 2);
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(3, 8, 0, 0));
    try std.testing.expectEqual(first, unit.read(test_wdt.win_base + test_wdt.off.wdtcr, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
}

test "a second WDTRCR store cannot move the part off reset-on-underflow" {
    var unit = openWindow();
    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, 0);
    try std.testing.expectEqual(
        @as(u32, test_wdt.reset_control.rstirqs),
        unit.read(test_wdt.win_base + test_wdt.off.wdtrcr, 1),
    );
    // The underflow still asks for a reset, because RSTIRQS never came off.
    test_refresh(&unit);
    for (0..unit.reload() + 2) |_| {
        unit.count();
    }
    try std.testing.expect(unit.reset_requested);
}

test "the three control registers are latched one by one, not together" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(1, 0, 3, 3));
    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    unit.write(test_wdt.win_base + test_wdt.off.wdtcstpr, 1, test_wdt.count_stop.slcstp);
    try std.testing.expectEqual(@as(u32, 0), unit.locked_writes);
    try std.testing.expectEqual(
        @as(u32, test_wdt.reset_control.rstirqs),
        unit.read(test_wdt.win_base + test_wdt.off.wdtrcr, 1),
    );
    try std.testing.expectEqual(
        @as(u32, test_wdt.count_stop.slcstp),
        unit.read(test_wdt.win_base + test_wdt.off.wdtcstpr, 1),
    );
}

test "a byte store spends WDTCR's one write, so the other half never lands" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 1, 0x03);
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr + 1, 1, 0x30);
    try std.testing.expectEqual(@as(u32, 0x0003), unit.read(test_wdt.win_base + test_wdt.off.wdtcr, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
}

test "the refresh register is not one of the three and takes every sequence" {
    var unit = openWindow();
    test_refresh(&unit);
    for (0..unit.reload()) |_| {
        unit.count();
    }
    test_refresh(&unit);
    try std.testing.expectEqual(@as(u32, 2), unit.refreshes);
    try std.testing.expectEqual(@as(u32, 0), unit.locked_writes);
}

test "a dropped control store alone is enough to put WDT0 in the report" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    try std.testing.expect(unit.quiet());
    unit.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, 0);
    try std.testing.expect(!unit.quiet());
}

test "the window edges are percentages of the full 1024, so 768 and 256 are inside" {
    var unit = test_wdt.Wdt.init();
    // wdt_window_demo: RPSS 75%, RPES 25%, refreshes while 256 <= CNTVAL <= 768.
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 1, 2, 2));
    test_refresh(&unit);
    while (unit.counter > 768) {
        unit.count();
    }
    try std.testing.expect(unit.windowOpen());
    while (unit.counter > 256) {
        unit.count();
    }
    try std.testing.expect(unit.windowOpen());
}

test "one count either side of the 75%/25% window is outside it" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 1, 2, 2));
    test_refresh(&unit);
    while (unit.counter > 769) {
        unit.count();
    }
    try std.testing.expect(!unit.windowOpen());
    while (unit.counter > 255) {
        unit.count();
    }
    try std.testing.expect(!unit.windowOpen());
}

test "a demo that refreshes at 768 of a 75%/25% window is accepted, not refused" {
    var unit = test_wdt.Wdt.init();
    unit.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 1, 2, 2));
    test_refresh(&unit);
    while (unit.counter > 768) {
        unit.count();
    }
    test_refresh(&unit);
    try std.testing.expectEqual(@as(u32, 0), unit.early);
    try std.testing.expectEqual(@as(u32, 2), unit.refreshes);
    try std.testing.expectEqual(unit.reload(), unit.counter);
}

test {
    _ = wdt1;
    _ = write_once;
}

test "WDT underflowDueAt and windowEdgesAt saturate near maxInt(u64) without overflow" {
    var unit = openWindow();
    test_refresh(&unit);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), unit.underflowDueAt(std.math.maxInt(u64)));
    unit.carry_ns = test_wdt.clock.ns_per_tick * 1000;
    unit.pace = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(?u64, 0), unit.underflowDueAt(0));
}

test "WDT tickFor matches tick-by-tick behavior and completes multi-day jumps in O(1)" {
    // Disarmed early-return does not mutate carry_ns even for multi-day / maxInt(u64) jumps.
    var idle = openWindow();
    idle.carry_ns = 12_345;
    idle.tickFor(7 * 24 * 3600 * std.time.ns_per_s);
    idle.tickFor(std.math.maxInt(u64));
    try std.testing.expect(!idle.armed);
    try std.testing.expectEqual(@as(u64, 12_345), idle.carry_ns);
    try std.testing.expectEqual(@as(u32, 0), idle.underflows);

    // Exact equivalence with tick-by-tick across partial ticks, reloads, and underflow.
    const per = test_wdt.clock.ticksPerCount(0x1);
    const steps = [_]u64{
        1_000,
        test_wdt.clock.ns_per_tick - 1,
        test_wdt.clock.ns_per_tick * 17 + 777,
        test_wdt.clock.ns_per_tick * (per * 2 + 13) + 42,
        test_wdt.clock.ns_per_tick * (per * 5 + 99) + 11,
    };
    for ([_]u32{ 0, 120, per - 1, per + 5 }) |init_pace| {
        var fast = test_wdt.Wdt.init();
        fast.write(test_wdt.win_base + test_wdt.off.wdtcr, 2, test_wdt.controlWord(0, 0x1, 3, 3));
        fast.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
        test_refresh(&fast);
        fast.counter = 4;
        fast.pace = init_pace;
        var slow = fast;
        for (steps) |dt| {
            fast.tickFor(dt);
            if (slow.armed) {
                var n = test_wdt.clock.ticksIn(&slow.carry_ns, dt);
                while (n > 0) : (n -= 1) {
                    slow.tick();
                }
            }
            try std.testing.expectEqual(slow.armed, fast.armed);
            try std.testing.expectEqual(slow.counter, fast.counter);
            try std.testing.expectEqual(slow.pace, fast.pace);
            try std.testing.expectEqual(slow.carry_ns, fast.carry_ns);
            try std.testing.expectEqual(slow.underflows, fast.underflows);
            try std.testing.expectEqual(slow.flags, fast.flags);
            try std.testing.expectEqual(slow.reset_requested, fast.reset_requested);
        }
    }

    // Armed multi-hour and multi-day jumps underflow once and disarm in O(1).
    var armed = openWindow();
    armed.write(test_wdt.win_base + test_wdt.off.wdtrcr, 1, test_wdt.reset_control.rstirqs);
    test_refresh(&armed);
    armed.tickFor(48 * 3600 * std.time.ns_per_s + 123);
    try std.testing.expect(!armed.armed);
    try std.testing.expectEqual(@as(u32, 0), armed.counter);
    try std.testing.expectEqual(@as(u32, 0), armed.pace);
    try std.testing.expectEqual(@as(u32, 1), armed.underflows);
    try std.testing.expect(armed.flags & test_wdt.status.undff != 0);
    try std.testing.expect(armed.reset_requested);
}
