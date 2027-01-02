//! RTC calendar, edge-triggered alarm and periodic-event model.
//!
//! The RTC sits at 0x4020_2000 in an 0x80 window (ra8_hal/regs/rtc.zig). Firmware
//! brings it up by clearing RCR2 and waiting for the mode bit to read back,
//! setting HR24 and waiting again, writing the counters, then setting
//! RCR2.START; from there the counters advance on their own and an armed
//! RxxAR raises the alarm event.
//!
//! Calendar counters (including RWKCNT 0..6 day-of-week rollover) are only
//! writable while RCR2.START is clear. Alarm matching honours second, minute,
//! hour, day-of-week (RWKAR), day, month, and year (RYRAR/RYRAREN) on the
//! rising edge of the match. Periodic events honour both RCR1.PIE and
//! RCR1.PES[3:0] (0x0..0x5 disabled, 0x6..0xF = 1/256 s .. 2 s).
const std = @import("std");

const bounded = @import("../../core/bounded.zig");

pub const clock = @import("clock.zig");
pub const frequency = @import("frequency.zig");
const periph = @import("../registry.zig");
pub const reset = @import("reset.zig");
const rtc_pace = @import("pace.zig");
pub const source = @import("source.zig");

/// RTC geometry (ra8_hal/regs/rtc.zig). The bus folds the Non-secure alias onto
/// this base before it arrives.
pub const win_base: u32 = 0x4020_2000;
pub const win_span: u32 = 0x80;

/// The registers this model interprets. The gaps between them are the
/// 16-bit counter union the FSP type declares.
pub const off = struct {
    pub const r64cnt: u32 = 0x00;
    pub const seccnt: u32 = 0x02;
    pub const mincnt: u32 = 0x04;
    pub const hrcnt: u32 = 0x06;
    pub const wkcnt: u32 = 0x08;
    pub const daycnt: u32 = 0x0A;
    pub const moncnt: u32 = 0x0C;
    pub const yrcnt: u32 = 0x0E;
    pub const secar: u32 = 0x10;
    pub const minar: u32 = 0x12;
    pub const hrar: u32 = 0x14;
    pub const wkar: u32 = 0x16;
    pub const dayar: u32 = 0x18;
    pub const monar: u32 = 0x1A;
    pub const yrar: u32 = 0x1C;
    pub const yraren: u32 = 0x1E;
    pub const rcr1: u32 = 0x22;
    pub const rcr2: u32 = 0x24;
    pub const rcr4: u32 = 0x28;
};

/// The RCR2 rule: which bits mean what, and the reset that auto-clears.
pub const software_reset = reset;

/// The RFRH/RFRL pair and the two ordering rules that govern it.
pub const freq = frequency;

/// Boundary-geared or virtual-time counting.
pub const pace = rtc_pace;

/// The next alarm or periodic edge a virtual-time clock queues.
pub const sched = @import("sched.zig");

/// RCR1 interrupt enables, PES[3:0] periodic rate encodings, and RCR2.START.
pub const control = struct {
    pub const aie: u8 = 0x01;
    pub const cie: u8 = 0x02;
    pub const pie: u8 = 0x04;
    pub const pes_mask: u8 = 0xF0;
    pub const pes_shift: u3 = 4;
    pub const pes_none: u8 = 0x00;
    pub const pes_256hz: u8 = 0x60;
    pub const pes_128hz: u8 = 0x70;
    pub const pes_64hz: u8 = 0x80;
    pub const pes_32hz: u8 = 0x90;
    pub const pes_16hz: u8 = 0xA0;
    pub const pes_8hz: u8 = 0xB0;
    pub const pes_4hz: u8 = 0xC0;
    pub const pes_2hz: u8 = 0xD0;
    pub const pes_1s: u8 = 0xE0;
    pub const pes_2s: u8 = 0xF0;
    pub const start: u8 = 0x01;

    /// Exact periodic interrupt period in nanoseconds for RCR1.PES[3:0]
    /// (RA8D2 HUM Table 28.11): 0x0..0x5 disabled (null), 0x6..0xF = 1/256 s .. 2 s.
    pub fn periodicPeriodNs(rcr1: u8) ?u64 {
        const pes: u4 = @truncate((rcr1 & pes_mask) >> pes_shift);
        return switch (pes) {
            0x6 => 3_906_250,
            0x7 => 7_812_500,
            0x8 => 15_625_000,
            0x9 => 31_250_000,
            0xA => 62_500_000,
            0xB => 125_000_000,
            0xC => 250_000_000,
            0xD => 500_000_000,
            0xE => 1_000_000_000,
            0xF => 2_000_000_000,
            else => null,
        };
    }
};

/// R64CNT counts 0..63.
const r64_mask: u8 = 0x3F;
/// RWKCNT / RWKAR hold day-of-week 0..6 in bits [2:0].
const weekday_mask: u8 = 0x07;

/// The RTC's two ELC events (RA8D2 ELC signal table; FSP bsp_elc.h).
pub const event = struct {
    pub const alarm: u16 = 0x0BB;
    const periodic: u16 = 0x0BC;
};

/// Modelled seconds per chunk boundary in `.boundary` mode.
const seconds_per_tick: u8 = 1;

/// Both events can come due in the same boundary.
pub const Due = bounded.Bounded(u16, 2);

/// The modelled RTC: the register shadow firmware reads, the binary time
/// behind it, and what the run should be told happened.
pub const Rtc = struct {
    reg: [win_span]u8 = @splat(0),
    now: clock.Calendar = .{},
    /// Day-of-week counter (0..6, Sunday..Saturday), mirrored in RWKCNT.
    weekday: u8 = 0,
    /// The sub-second counter: one step a boundary when geared, 64 Hz of
    /// virtual time otherwise.
    r64: u8 = 0,
    /// The gear the counters move in.
    pace: rtc_pace.Pace = .{},
    /// Cumulative seconds stepped in `.boundary` mode for PES pacing.
    boundary_ticks: u64 = 0,
    /// The alarm edge: whether the time matched at the last evaluation.
    matched: bool = false,
    /// Modelled seconds the clock has counted.
    seconds: u32 = 0,
    /// Times the armed alarm came round.
    matches: u32 = 0,
    /// Alarm events actually raised, which needs RCR1.AIE.
    alarms: u32 = 0,
    /// Periodic events raised, which needs RCR1.PIE and RCR1.PES in 0x6..0xF.
    periodics: u32 = 0,
    /// Counter writes refused because the count was running.
    refused_running: u32 = 0,
    /// Stores into R64CNT, which is read-only.
    refused_read_only: u32 = 0,
    /// Software resets RCR2.RESET asked for and this model performed.
    resets: u32 = 0,
    /// The frequency registers and what the run made of their two rules.
    divisor: frequency.Frequency = .{},
    /// RCR4's count source, and what the run made of the order it was
    /// selected in.
    count_source: source.Select = .{},
    due_alarm: bool = false,
    due_periodic: bool = false,

    pub fn init() Rtc {
        var self = Rtc{};
        self.publish();
        return self;
    }

    pub fn quiet(self: *const Rtc) bool {
        return self.seconds == 0 and self.matches == 0 and self.periodics == 0 and
            self.refused_running == 0 and self.refused_read_only == 0 and
            self.resets == 0 and self.divisor.quiet() and self.count_source.quiet();
    }

    pub fn running(self: *const Rtc) bool {
        return reset.running(self.reg[off.rcr2]);
    }

    /// Start counting virtual time from `at`, the way a battery-backed
    /// clock is already running when the board comes up (--rtc-start).
    pub fn seed(self: *Rtc, at: clock.Calendar) void {
        self.now = at;
        self.pace = .{ .mode = .virtual };
        self.reg[off.rcr2] |= control.start;
        self.publish();
        self.matched = self.alarmMatches();
    }

    /// One geared chunk boundary.
    pub fn tick(self: *Rtc) void {
        self.tickFor(0);
    }

    /// One chunk boundary `elapsed_ns` of virtual time after the last. A
    /// stopped clock holds its time, which is what lets firmware write the
    /// counters at all.
    pub fn tickFor(self: *Rtc, elapsed_ns: u64) void {
        if (!self.running()) return;
        const before_ns: u128 = if (self.pace.mode == .virtual)
            self.pace.run_ns
        else
            @as(u128, self.boundary_ticks) * rtc_pace.ns_per_second;

        const owed = self.pace.step(elapsed_ns, seconds_per_tick);
        if (self.pace.mode == .boundary) self.boundary_ticks +%= owed.seconds;

        const after_ns: u128 = if (self.pace.mode == .virtual)
            before_ns + elapsed_ns
        else
            @as(u128, self.boundary_ticks) * rtc_pace.ns_per_second;

        self.r64 = @intCast((@as(u64, self.r64) + (owed.r64 & r64_mask)) & r64_mask);
        var elapsed: u64 = 0;
        while (elapsed < owed.seconds) : (elapsed += 1) {
            if (self.now.advanceAndRolledDay()) {
                self.weekday = if (self.weekday >= 6) 0 else self.weekday + 1;
            }
            self.seconds +%= 1;
            self.checkAlarm();
        }
        if (owed.seconds != 0 or owed.r64 != 0) self.publish();

        if (self.reg[off.rcr1] & control.pie != 0) {
            if (control.periodicPeriodNs(self.reg[off.rcr1])) |period_ns| {
                const events = after_ns / period_ns - before_ns / period_ns;
                if (events != 0) {
                    self.periodics +%= @intCast(@min(events, std.math.maxInt(u32)));
                    self.due_periodic = true;
                }
            }
        }
    }

    /// The events this boundary earned, offered once.
    pub fn dueEvents(self: *Rtc) Due {
        var due = Due{};
        if (self.due_alarm) {
            self.due_alarm = false;
            due.appendAssumeCapacity(event.alarm);
        }
        if (self.due_periodic) {
            self.due_periodic = false;
            due.appendAssumeCapacity(event.periodic);
        }
        return due;
    }

    pub fn read(self: *Rtc, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        var value: u32 = 0;
        var index: u32 = 0;
        while (index < width and offset + index < win_span) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            value |= @as(u32, self.reg[offset + index]) << shift;
        }
        return value;
    }

    pub fn write(self: *Rtc, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        var reseed = false;
        var index: u32 = 0;
        while (index < width and offset + index < win_span) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            const byte: u8 = @truncate(value >> shift);
            if (self.store(offset + index, byte)) reseed = true;
        }
        if (reseed) self.latch();
    }

    /// One byte of a store. Returns whether it landed on a calendar counter.
    fn store(self: *Rtc, offset: u32, byte: u8) bool {
        if (offset == off.r64cnt) {
            self.refused_read_only +%= 1;
            return false;
        }
        if (offset == off.rcr2) {
            self.reg[offset] = reset.stored(byte);
            if (reset.requested(byte)) self.softwareReset();
            return false;
        }
        if (offset == off.rcr4) {
            self.count_source.select(byte);
            self.reg[offset] = byte;
            return false;
        }
        if (frequency.names(offset)) {
            self.divisor.note(offset, self.running());
            self.reg[offset] = byte;
            return false;
        }
        if (!isCalendar(offset)) {
            self.reg[offset] = byte;
            if (isAlarm(offset) and !self.alarmMatches()) self.matched = false;
            return false;
        }
        if (self.running()) {
            self.refused_running +%= 1;
            return false;
        }
        self.reg[offset] = byte;
        return true;
    }

    /// The reset RCR2.RESET asks for: the sub-second prescaler goes back to zero.
    fn softwareReset(self: *Rtc) void {
        self.resets +%= 1;
        self.count_source.initialise();
        self.r64 = 0;
        self.reg[off.r64cnt] = 0;
        self.divisor.clear();
    }

    /// Publish the binary time into the BCD/weekday counters firmware reads.
    fn publish(self: *Rtc) void {
        self.reg[off.r64cnt] = self.r64 & r64_mask;
        self.reg[off.seccnt] = clock.bcd.fromBinary(self.now.second);
        self.reg[off.mincnt] = clock.bcd.fromBinary(self.now.minute);
        self.reg[off.hrcnt] = clock.bcd.fromBinary(self.now.hour);
        self.reg[off.wkcnt] = self.weekday & weekday_mask;
        self.reg[off.daycnt] = clock.bcd.fromBinary(self.now.day);
        self.reg[off.moncnt] = clock.bcd.fromBinary(self.now.month);
        self.reg[off.yrcnt] = clock.bcd.fromBinary(self.now.year);
    }

    /// Reload the binary time from counters firmware has just written.
    fn latch(self: *Rtc) void {
        self.now = .{
            .second = clock.bcd.toBinary(self.reg[off.seccnt]),
            .minute = clock.bcd.toBinary(self.reg[off.mincnt]),
            .hour = clock.bcd.toBinary(self.reg[off.hrcnt]),
            .day = clock.bcd.toBinary(self.reg[off.daycnt]),
            .month = clock.bcd.toBinary(self.reg[off.moncnt]),
            .year = clock.bcd.toBinary(self.reg[off.yrcnt]),
        };
        self.weekday = self.reg[off.wkcnt] & weekday_mask;
        self.matched = self.alarmMatches();
    }

    /// Raise on the rising edge of the match, and only with AIE set.
    fn checkAlarm(self: *Rtc) void {
        const matches_now = self.alarmMatches();
        defer self.matched = matches_now;
        if (!matches_now or self.matched) return;
        self.matches +%= 1;
        if (self.reg[off.rcr1] & control.aie == 0) return;
        self.alarms +%= 1;
        self.due_alarm = true;
    }

    /// Every armed field has to agree, and at least one has to be armed.
    fn alarmMatches(self: *const Rtc) bool {
        if (!self.armed()) return false;
        return clock.alarm.agrees(self.reg[off.secar], self.now.second) and
            clock.alarm.agrees(self.reg[off.minar], self.now.minute) and
            clock.alarm.agrees(self.reg[off.hrar], self.now.hour) and
            self.weekdayAgrees() and
            clock.alarm.agrees(self.reg[off.dayar], self.now.day) and
            clock.alarm.agrees(self.reg[off.monar], self.now.month) and
            self.yearAgrees();
    }

    pub fn armed(self: *const Rtc) bool {
        const fields = [_]u8{
            self.reg[off.secar],  self.reg[off.minar], self.reg[off.hrar],
            self.reg[off.wkar],   self.reg[off.dayar], self.reg[off.monar],
            self.reg[off.yraren],
        };
        for (fields) |field| {
            if (clock.alarm.armed(field)) return true;
        }
        return false;
    }

    fn weekdayAgrees(self: *const Rtc) bool {
        const wkar = self.reg[off.wkar];
        if (!clock.alarm.armed(wkar)) return true;
        return (wkar & weekday_mask) == (self.weekday & weekday_mask);
    }

    /// The year alarm keeps its value in RYRAR and its enable next door in RYRAREN.
    fn yearAgrees(self: *const Rtc) bool {
        if (!clock.alarm.armed(self.reg[off.yraren])) return true;
        return clock.bcd.toBinary(self.reg[off.yrar]) == self.now.year;
    }

    pub fn block(self: *Rtc) periph.Block {
        return .{
            .name = "RTC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn isCalendar(offset: u32) bool {
    return switch (offset) {
        off.seccnt, off.mincnt, off.hrcnt, off.wkcnt, off.daycnt, off.moncnt, off.yrcnt => true,
        else => false,
    };
}

fn isAlarm(offset: u32) bool {
    return (offset >= off.secar and offset <= off.yraren);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Rtc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Rtc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

test "reset publishes a date that exists and a stopped clock holds it" {
    var unit = rtc.Rtc.init();
    try std.testing.expectEqual(@as(u8, 0x01), read8(&unit, rtc.off.daycnt));
    try std.testing.expectEqual(@as(u8, 0x01), read8(&unit, rtc.off.moncnt));
    unit.tick();
    unit.tick();
    try std.testing.expectEqual(@as(u8, 0x00), read8(&unit, rtc.off.seccnt));
    try std.testing.expectEqual(@as(u32, 0), unit.seconds);
    try std.testing.expect(unit.quiet());
}

test "a control write reads back, which is what the bring-up poll waits on" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr2, 0x40);
    try std.testing.expectEqual(@as(u8, 0x40), read8(&unit, rtc.off.rcr2));
    write8(&unit, rtc.off.rcr1, rtc.control.aie | rtc.control.pie);
    try std.testing.expectEqual(@as(u8, 0x05), read8(&unit, rtc.off.rcr1));
}

test "the counters advance in BCD once START is set" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x11, 0x59, 0x58);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    try std.testing.expectEqual(@as(u8, 0x59), read8(&unit, rtc.off.seccnt));
    unit.tick();
    try std.testing.expectEqual(@as(u8, 0x00), read8(&unit, rtc.off.seccnt));
    try std.testing.expectEqual(@as(u8, 0x00), read8(&unit, rtc.off.mincnt));
    try std.testing.expectEqual(@as(u8, 0x12), read8(&unit, rtc.off.hrcnt));
    try std.testing.expectEqual(@as(u32, 2), unit.seconds);
}

test "a counter write while the clock runs is refused, not taken like dev" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x08, 0x00, 0x00);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    write8(&unit, rtc.off.hrcnt, 0x23);
    try std.testing.expectEqual(@as(u32, 1), unit.refused_running);
    try std.testing.expectEqual(@as(u8, 0x08), read8(&unit, rtc.off.hrcnt));
    try std.testing.expectEqual(@as(u8, 8), unit.now.hour);
    // Stopped, the same write lands and reseeds the running time.
    write8(&unit, rtc.off.rcr2, 0);
    write8(&unit, rtc.off.hrcnt, 0x23);
    try std.testing.expectEqual(@as(u8, 0x23), read8(&unit, rtc.off.hrcnt));
    try std.testing.expectEqual(@as(u8, 23), unit.now.hour);
    try std.testing.expectEqual(@as(u32, 1), unit.refused_running);
}

test "R64CNT is read-only, where dev takes the store" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.r64cnt, 0x2A);
    try std.testing.expectEqual(@as(u32, 1), unit.refused_read_only);
    try std.testing.expectEqual(@as(u8, 0x00), read8(&unit, rtc.off.r64cnt));
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    try std.testing.expectEqual(@as(u8, 0x01), read8(&unit, rtc.off.r64cnt));
}

test "an alarm raises once on the match, not every second it stays matched" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x10, 0x30, 0x00);
    write8(&unit, rtc.off.hrar, 0x80 | 0x10);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    var ticks: u32 = 0;
    while (ticks < 5) : (ticks += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 1), unit.matches);
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
}

test "the alarm event is offered once and the boundary takes it" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x04);
    write8(&unit, rtc.off.secar, 0x80 | 0x05);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(rtc.event.alarm, due.constSlice()[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "a match with AIE clear is counted but raises nothing" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x00);
    write8(&unit, rtc.off.secar, 0x80 | 0x01);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.matches);
    try std.testing.expectEqual(@as(u32, 0), unit.alarms);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "the alarm re-arms once the time moves off the match" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x58);
    write8(&unit, rtc.off.secar, 0x80 | 0x00);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    var ticks: u32 = 0;
    while (ticks < 121) : (ticks += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 2), unit.alarms);
}

test "the day and month alarms take part, where dev ignores them" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x58);
    write8(&unit, rtc.off.secar, 0x80 | 0x00);
    write8(&unit, rtc.off.dayar, 0x80 | 0x02);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    var ticks: u32 = 0;
    while (ticks < 122) : (ticks += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 0), unit.alarms);
    try std.testing.expectEqual(@as(u8, 1), unit.now.day);
    write8(&unit, rtc.off.rcr2, 0);
    write8(&unit, rtc.off.daycnt, 0x02);
    write8(&unit, rtc.off.seccnt, 0x58);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    ticks = 0;
    while (ticks < 2) : (ticks += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
    try std.testing.expectEqual(@as(u8, 2), unit.now.day);
}

test "RWKCNT rolls 0..6 across midnight and RWKAR participates in alarm matching" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x23, 0x59, 0x59);
    write8(&unit, rtc.off.wkcnt, 6); // Saturday
    write8(&unit, rtc.off.secar, 0x80 | 0x00);
    write8(&unit, rtc.off.wkar, 0x80 | 0x00); // Sunday
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);

    // Running write to RWKCNT is refused.
    write8(&unit, rtc.off.wkcnt, 3);
    try std.testing.expectEqual(@as(u32, 1), unit.refused_running);
    try std.testing.expectEqual(@as(u8, 6), read8(&unit, rtc.off.wkcnt));

    // Midnight rolls Saturday (6) -> Sunday (0) and matches RWKAR = 0.
    unit.tick();
    try std.testing.expectEqual(@as(u8, 0), read8(&unit, rtc.off.wkcnt));
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);

    // Armed on Tuesday (2) while weekday is Sunday (0): must not match.
    write8(&unit, rtc.off.wkar, 0x80 | 0x02);
    write8(&unit, rtc.off.secar, 0x80 | 0x02);
    unit.tick();
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
}

test "an armed year alarm needs RYRAREN, and disagrees on the wrong year" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x00);
    write8(&unit, rtc.off.secar, 0x80 | 0x01);
    write8(&unit, rtc.off.yrar, 0x26);
    write8(&unit, rtc.off.yraren, 0x80);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 0), unit.alarms);
    write8(&unit, rtc.off.rcr2, 0);
    write8(&unit, rtc.off.yrcnt, 0x26);
    write8(&unit, rtc.off.seccnt, 0x00);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
}

test "an alarm nobody armed never matches a zeroed register file" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    var ticks: u32 = 0;
    while (ticks < 10) : (ticks += 1) {
        unit.tick();
    }
    try std.testing.expect(!unit.armed());
    try std.testing.expectEqual(@as(u32, 0), unit.matches);
}

test "PIE with PES=1s offers one periodic event per modelled second" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr1, rtc.control.pie | rtc.control.pes_1s);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(rtc.event.periodic, due.constSlice()[0]);
    unit.tick();
    unit.tick();
    try std.testing.expectEqual(@as(u32, 3), unit.periodics);
}

test "RCR1.PES[3:0] controls periodic interrupt rates from disabled through 1/256s..2s" {
    // PES = 0x0..0x5 -> disabled even when PIE = 1.
    for (0..6) |pes| {
        const rcr1: u8 = rtc.control.pie | (@as(u8, @intCast(pes)) << rtc.control.pes_shift);
        try std.testing.expectEqual(@as(?u64, null), rtc.control.periodicPeriodNs(rcr1));
        var disabled = rtc.Rtc.init();
        disabled.pace.mode = .virtual;
        write8(&disabled, rtc.off.rcr1, rcr1);
        write8(&disabled, rtc.off.rcr2, rtc.control.start);
        disabled.tickFor(2_000_000_000);
        try std.testing.expectEqual(@as(u32, 0), disabled.periodics);
        try std.testing.expectEqual(@as(usize, 0), disabled.dueEvents().len);
    }

    // PES = 0x6 (1/256 s = 3_906_250 ns): fires on a single sub-R64CNT interval.
    var fast = rtc.Rtc.init();
    fast.pace.mode = .virtual;
    write8(&fast, rtc.off.rcr1, rtc.control.pie | rtc.control.pes_256hz);
    write8(&fast, rtc.off.rcr2, rtc.control.start);
    fast.tickFor(3_906_249);
    try std.testing.expectEqual(@as(u32, 0), fast.periodics);
    fast.tickFor(1);
    try std.testing.expectEqual(@as(u32, 1), fast.periodics);
    try std.testing.expectEqual(@as(usize, 1), fast.dueEvents().len);

    // PES = 0xD (1/2 s = 500 ms): 4 events over 2 s.
    var half = rtc.Rtc.init();
    half.pace.mode = .virtual;
    write8(&half, rtc.off.rcr1, rtc.control.pie | rtc.control.pes_2hz);
    write8(&half, rtc.off.rcr2, rtc.control.start);
    half.tickFor(2_000_000_000);
    try std.testing.expectEqual(@as(u32, 4), half.periodics);

    // PES = 0xF (2 s): fires once every 2 seconds in both virtual and boundary modes.
    var slow = rtc.Rtc.init();
    write8(&slow, rtc.off.rcr1, rtc.control.pie | rtc.control.pes_2s);
    write8(&slow, rtc.off.rcr2, rtc.control.start);
    slow.tick();
    try std.testing.expectEqual(@as(u32, 0), slow.periodics);
    slow.tick();
    try std.testing.expectEqual(@as(u32, 1), slow.periodics);
    try std.testing.expectEqual(@as(usize, 1), slow.dueEvents().len);
}

test "an alarm and a periodic in the same second are both offered" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x00);
    write8(&unit, rtc.off.secar, 0x80 | 0x01);
    write8(&unit, rtc.off.rcr1, rtc.control.aie | rtc.control.pie | rtc.control.pes_1s);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 2), due.len);
    try std.testing.expectEqual(rtc.event.alarm, due.constSlice()[0]);
    try std.testing.expectEqual(rtc.event.periodic, due.constSlice()[1]);
}

test "a halfword store lands on both bytes, and the window rejects an address past it" {
    var unit = rtc.Rtc.init();
    unit.write(rtc.win_base + rtc.off.secar, 2, 0x8515);
    try std.testing.expectEqual(@as(u8, 0x15), read8(&unit, rtc.off.secar));
    try std.testing.expectEqual(@as(u8, 0x85), read8(&unit, rtc.off.secar + 1));
    unit.write(rtc.win_base + rtc.win_span, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(rtc.win_base + rtc.win_span, 1));
}

test "the block answers for its own window" {
    var unit = rtc.Rtc.init();
    const block = unit.block();
    try std.testing.expectEqual(rtc.win_base, block.base);
    try std.testing.expectEqual(rtc.win_span, block.size);
    try std.testing.expect(block.covers(rtc.win_base + rtc.off.rcr2));
    try std.testing.expect(!block.covers(rtc.win_base + rtc.win_span));
    block.writeFn(block.context, rtc.win_base + rtc.off.rcr2, 1, rtc.control.start);
    try std.testing.expect(unit.running());
}

test "a multi-second virtual tick does not skip an intermediate armed alarm" {
    var unit = rtc.Rtc.init();
    unit.pace.mode = .virtual;
    setTime(&unit, 0x00, 0x00, 0x00);
    write8(&unit, rtc.off.secar, 0x80 | 0x02);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tickFor(5_000_000_000);
    try std.testing.expectEqual(@as(u32, 1), unit.matches);
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(rtc.event.alarm, due.constSlice()[0]);
}

test {
    _ = clock;
    _ = frequency;
    _ = reset;
    _ = rtc_pace;
    _ = sched;
    _ = source;
}

const rtc = @This();

fn read8(unit: *rtc.Rtc, offset: u32) u8 {
    return @truncate(unit.read(rtc.win_base + offset, 1));
}

fn write8(unit: *rtc.Rtc, offset: u32, value: u8) void {
    unit.write(rtc.win_base + offset, 1, value);
}

/// Stop the clock, set the time, arm nothing. The order firmware uses.
fn setTime(unit: *rtc.Rtc, hour: u8, minute: u8, second: u8) void {
    write8(unit, rtc.off.rcr2, 0);
    write8(unit, rtc.off.hrcnt, hour);
    write8(unit, rtc.off.mincnt, minute);
    write8(unit, rtc.off.seccnt, second);
}

test "reprogramming alarm registers refreshes edge latch for back-to-back 1-second alarms" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x05);
    write8(&unit, rtc.off.rcr1, rtc.control.aie);
    write8(&unit, rtc.off.secar, 0x80 | 0x06);
    write8(&unit, rtc.off.rcr2, rtc.control.start);

    unit.tick(); // T = 6 -> matches!
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
    _ = unit.dueEvents();

    // ISR reprograms alarm for T+1 (second = 7) while clock is still at T = 6.
    write8(&unit, rtc.off.secar, 0x80 | 0x07);
    unit.tick(); // T = 7 -> must fire again!
    try std.testing.expectEqual(@as(u32, 2), unit.alarms);
}
