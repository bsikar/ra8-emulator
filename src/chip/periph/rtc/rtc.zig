//! RTC calendar, edge-triggered alarm and periodic-event model.
//!
//! The RTC sits at 0x4020_2000 in an 0x80 window (ra8_hal/regs/rtc.zig). Firmware
//! brings it up by clearing RCR2 and waiting for the mode bit to read back,
//! setting HR24 and waiting again, writing the counters, then setting
//! RCR2.START; from there the counters advance on their own and an armed
//! RxxAR raises the alarm event. Every readback in that sequence is a poll
//! loop, so a register that does not answer is an image that never leaves
//! init, which is why the block is a faithful shadow with a real time mirror
//! behind it rather than a handful of interpreted bits.
//!
//! A COUNTER IS NOT WRITABLE WHILE THE CLOCK RUNS. dev stores into the
//! calendar counters whenever firmware asks and reseeds the running mirror
//! from them, so an image that sets the time without first clearing
//! RCR2.START works there and loses the write on silicon, where the counters
//! are only writable with the count stopped. Here the store is refused and
//! counted, so the run says which writes went nowhere.
//!
//! THE ALARM IS AN EDGE. dev re-evaluates the match every modelled second
//! and raises the event again on each one, so an alarm armed on the hour
//! alone raises 3600 events and reports 3600 alarms for what firmware asked
//! to be told about once. The match here has to become true to raise
//! anything, and re-arms only once the time no longer matches.
//!
//! THE WHOLE ALARM IS HONOURED. dev compares the second, minute and hour
//! registers and ignores the day, month and year alarms entirely, so an
//! alarm armed for a date fires on the first matching time of any day. The
//! day and month fields take part here on the same enable-bit rule, and
//! RYRAREN arms the year.
//!
//! R64CNT IS READ-ONLY. dev writes any offset in the window into its
//! shadow, R64CNT included, so firmware can store a sub-second count and
//! read its own invention back out of a free-running counter. Refused and
//! counted here.
//!
//! RCR2.RESET IS A COMMAND, NOT A SETTING. The bit auto-clears on silicon
//! and the driver polls it until it falls, so a shadow that answers 1 is an
//! image that never leaves bring-up. It is interpreted in reset.zig,
//! which carries the rule and says what the reset does and does not touch.
//!
//! NOT MODELLED: RCR1.PES (periodic fires 1 Hz when enabled), day-of-week
//! counter/alarm, and RCR2 adjustment/output bits (shadowed for readback
//! only; see reset.zig and source.zig for RCR2.RESET and RCR4 rules).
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

/// The second edge a virtual-time clock queues.
pub const sched = @import("sched.zig");

/// RCR1 interrupt enables and the RCR2 run bit.
pub const control = struct {
    pub const aie: u8 = 0x01;
    pub const cie: u8 = 0x02;
    pub const pie: u8 = 0x04;
    pub const start: u8 = 0x01;
};

/// R64CNT counts 0..63.
const r64_mask: u8 = 0x3F;

/// The RTC's two ELC events (RA8D2 ELC signal table; FSP bsp_elc.h).
pub const event = struct {
    pub const alarm: u16 = 0x0BB;
    const periodic: u16 = 0x0BC;
};

/// Modelled seconds per chunk boundary. dev uses eight boundaries to the
/// second, which is right for a run loop that ticks thousands of times; this
/// board's chunk is half a million instructions, so a default run reaches
/// the boundary about four times and a clock geared like dev's would never
/// reach its first second. One second per boundary is what makes a
/// multi-second alarm reachable inside the instruction budget.
const seconds_per_tick: u8 = 1;

/// Both events can come due in the same boundary.
pub const Due = bounded.Bounded(u16, 2);

/// The modelled RTC: the register shadow firmware reads, the binary time
/// behind it, and what the run should be told happened.
pub const Rtc = struct {
    reg: [win_span]u8 = @splat(0),
    now: clock.Calendar = .{},
    /// The sub-second counter: one step a boundary when geared, 64 Hz of
    /// virtual time otherwise.
    r64: u8 = 0,
    /// The gear the counters move in.
    pace: rtc_pace.Pace = .{},
    /// The alarm edge: whether the time matched at the last evaluation.
    matched: bool = false,
    /// Modelled seconds the clock has counted.
    seconds: u32 = 0,
    /// Times the armed alarm came round.
    matches: u32 = 0,
    /// Alarm events actually raised, which needs RCR1.AIE.
    alarms: u32 = 0,
    /// Periodic events raised, which needs RCR1.PIE.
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
        const owed = self.pace.step(elapsed_ns, seconds_per_tick);
        self.r64 = @intCast((@as(u64, self.r64) + (owed.r64 & r64_mask)) & r64_mask);
        var elapsed: u64 = 0;
        while (elapsed < owed.seconds) : (elapsed += 1) {
            self.now.advance();
            self.seconds +%= 1;
            self.checkAlarm();
        }
        if (owed.seconds == 0 and owed.r64 == 0) return;
        self.publish();
        if (owed.seconds != 0 and self.reg[off.rcr1] & control.pie != 0) {
            self.periodics +%= 1;
            self.due_periodic = true;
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
        // A counter write is how firmware sets the time, so the binary
        // mirror is reloaded from what was just written, once per store
        // rather than once per byte.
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

    /// The reset RCR2.RESET asks for: the sub-second prescaler goes back to
    /// zero, and the calendar it feeds is left as firmware wrote it. What
    /// else silicon initialises here is not written down in this tree, so
    /// nothing else is touched.
    fn softwareReset(self: *Rtc) void {
        self.resets +%= 1;
        self.count_source.initialise();
        self.r64 = 0;
        self.reg[off.r64cnt] = 0;
        self.divisor.clear();
    }

    /// Publish the binary time into the BCD counters firmware reads.
    fn publish(self: *Rtc) void {
        self.reg[off.r64cnt] = self.r64 & r64_mask;
        self.reg[off.seccnt] = clock.bcd.fromBinary(self.now.second);
        self.reg[off.mincnt] = clock.bcd.fromBinary(self.now.minute);
        self.reg[off.hrcnt] = clock.bcd.fromBinary(self.now.hour);
        self.reg[off.daycnt] = clock.bcd.fromBinary(self.now.day);
        self.reg[off.moncnt] = clock.bcd.fromBinary(self.now.month);
        self.reg[off.yrcnt] = clock.bcd.fromBinary(self.now.year);
    }

    /// Reload the binary time from counters firmware has just written. The
    /// edge state is taken from the new time without raising: setting the
    /// clock onto the alarm value is not the counter reaching it.
    fn latch(self: *Rtc) void {
        self.now = .{
            .second = clock.bcd.toBinary(self.reg[off.seccnt]),
            .minute = clock.bcd.toBinary(self.reg[off.mincnt]),
            .hour = clock.bcd.toBinary(self.reg[off.hrcnt]),
            .day = clock.bcd.toBinary(self.reg[off.daycnt]),
            .month = clock.bcd.toBinary(self.reg[off.moncnt]),
            .year = clock.bcd.toBinary(self.reg[off.yrcnt]),
        };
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

    /// Every armed field has to agree, and at least one has to be armed:
    /// an alarm nobody armed is not a match against a zeroed register file.
    fn alarmMatches(self: *const Rtc) bool {
        if (!self.armed()) return false;
        return clock.alarm.agrees(self.reg[off.secar], self.now.second) and
            clock.alarm.agrees(self.reg[off.minar], self.now.minute) and
            clock.alarm.agrees(self.reg[off.hrar], self.now.hour) and
            clock.alarm.agrees(self.reg[off.dayar], self.now.day) and
            clock.alarm.agrees(self.reg[off.monar], self.now.month) and
            self.yearAgrees();
    }

    pub fn armed(self: *const Rtc) bool {
        const fields = [_]u8{
            self.reg[off.secar], self.reg[off.minar], self.reg[off.hrar],
            self.reg[off.dayar], self.reg[off.monar], self.reg[off.yraren],
        };
        for (fields) |field| {
            if (clock.alarm.armed(field)) return true;
        }
        return false;
    }

    /// The year alarm keeps its value in RYRAR and its enable next door in
    /// RYRAREN, the one field whose two halves live in different registers.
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
        off.seccnt, off.mincnt, off.hrcnt, off.daycnt, off.moncnt, off.yrcnt => true,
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
    // Hour only: dev would re-raise for every second of the hour.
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
    // Second 00 comes round twice inside this window, both of them on the
    // first of the month. dev compares only hh:mm:ss, so it would raise on
    // each; the armed day is what holds them back here.
    var ticks: u32 = 0;
    while (ticks < 122) : (ticks += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 0), unit.alarms);
    try std.testing.expectEqual(@as(u8, 1), unit.now.day);
    // The same second, on the armed day, is the alarm.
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
    // Set the year to the armed one and the same second matches.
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

test "PIE offers one periodic event per modelled second" {
    var unit = rtc.Rtc.init();
    write8(&unit, rtc.off.rcr1, rtc.control.pie);
    write8(&unit, rtc.off.rcr2, rtc.control.start);
    unit.tick();
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(rtc.event.periodic, due.constSlice()[0]);
    unit.tick();
    unit.tick();
    try std.testing.expectEqual(@as(u32, 3), unit.periodics);
}

test "an alarm and a periodic in the same second are both offered" {
    var unit = rtc.Rtc.init();
    setTime(&unit, 0x00, 0x00, 0x00);
    write8(&unit, rtc.off.secar, 0x80 | 0x01);
    write8(&unit, rtc.off.rcr1, rtc.control.aie | rtc.control.pie);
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
