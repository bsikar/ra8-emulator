//! Two 16-bit reloading AGT down-counters (AGT0..AGT1) at 0x4022_1000
//! (RA8D2 silicon window 0x200; HUM Ch 24).
//!
//! AGT/+0x00 seeds the count and reload; AGTCMA/+0x02 and AGTCMB/+0x04
//! select compare values. AGTCR/+0x08 controls TSTART, TCSTF, TSTOP and
//! underflow/compare flags. TSTOP takes precedence over TSTART, clears TCSTF
//! and holds the count (HUM 24.2.6 p1175; ULPT 25.2.1 p1190).
//! Counter writes require a stopped channel; rejected writes are counted.
//! Uninterpreted registers retain narrow writes in each channel's shadow.
//!
//! compare.zig gates compare flags and compare-match events with
//! AGTCMSR.TCMEA/TCMEB, including a valid zero compare. clock.zig selects
//! AGTMR1.TCK (PCLKB, PCLKB/2, PCLKB/8, AGTLCLK, AGTSCLK, AGT0 cascade) and
//! AGTMR2.CKS (+0x0A) clock dividers. Both AGT0 and AGT1 emit underflow and
//! compare-match A/B ELC events (`0x086..0x08B`).
const std = @import("std");

const bounded = @import("../../core/bounded.zig");

const clk = @import("clock.zig");
const periph = @import("../registry.zig");

pub const clock = clk;
const cmp = @import("compare.zig");

pub const compare = cmp;

/// AGT silicon geometry: 2 channels (AGT0..1), 0x100 stride -> 0x200 window.
pub const win_base: u32 = 0x4022_1000;
pub const stride: u32 = 0x100;
pub const channels: usize = 2;
pub const win_span: u32 = stride * @as(u32, channels);

pub const off = struct {
    pub const cnt: u32 = 0x00;
    pub const cma: u32 = 0x02;
    pub const cmb: u32 = 0x04;
    pub const cr: u32 = 0x08;
    pub const mr1: u32 = 0x09;
    pub const mr2: u32 = 0x0A;
    pub const cmsr: u32 = cmp.off_cmsr;
};

/// AGTCR. TSTART is read/write, TCSTF read-only, TSTOP write-only, and the
/// three status flags are write-ZERO-to-clear.
pub const control = struct {
    pub const tstart: u8 = 0x01;
    pub const tcstf: u8 = 0x02;
    pub const tstop: u8 = 0x04;
    pub const tundf: u8 = 0x20;
    pub const tcmaf: u8 = 0x40;
    pub const tcmbf: u8 = 0x80;
    pub const flags: u8 = tundf | tcmaf | tcmbf;
};

/// AGT0/AGT1 underflow and compare-match A/B ELC events
/// (RA8D2 FSP `bsp_elc.h`: ELC_EVENT_AGT0_INT..ELC_EVENT_AGT1_COMPARE_B).
pub const event = struct {
    pub const agt0: u16 = 0x086;
    pub const agt0_cmpa: u16 = 0x087;
    pub const agt0_cmpb: u16 = 0x088;
    pub const agt1: u16 = 0x089;
    pub const agt1_cmpa: u16 = 0x08A;
    pub const agt1_cmpb: u16 = 0x08B;

    pub fn underflow(channel: usize) u16 {
        return if (channel == 0) agt0 else agt1;
    }

    pub fn cmpa(channel: usize) u16 {
        return if (channel == 0) agt0_cmpa else agt1_cmpa;
    }

    pub fn cmpb(channel: usize) u16 {
        return if (channel == 0) agt0_cmpb else agt1_cmpb;
    }
};

/// Counts one 50 us chunk boundary stands for at the default 40.96 MHz PCLKB.
pub const step_per_tick: u16 = 0x0800;

/// Default PCLKB rate matching `step_per_tick` (2048 counts / 50 us = 40.96 MHz).
pub const default_pclkb_hz: u64 = 40_960_000;

/// Up to 3 events (underflow, CMPA, CMPB) per channel across AGT0 and AGT1.
pub const Due = bounded.Bounded(u16, channels * 3);
pub const sched = @import("sched.zig");

/// Result of stepping one channel: wrap count and enabled compare-match triggers.
pub const AdvanceResult = struct {
    wraps: u32 = 0,
    match_a: bool = false,
    match_b: bool = false,
};

/// One channel: the live count, the two compare values, control/mode bytes,
/// and a shadow for every register this model does not interpret.
pub const Channel = struct {
    counter: u16 = 0,
    reload: u16 = 0,
    cmpa: u16 = 0,
    cmpb: u16 = 0,
    cr: u8 = 0,
    mr1: u8 = 0,
    mr2: u8 = 0,
    cmsr: u8 = 0,
    shadow: [stride]u8 = @splat(0),
    underflows: u32 = 0,
    matches_a: u32 = 0,
    matches_b: u32 = 0,
    /// Compare values the count passed while AGTCMSR had that side
    /// disabled, so a flag nobody armed is reported rather than raised.
    masked: u32 = 0,
    /// Stops taken through TSTOP, the bit dev discards.
    forced_stops: u32 = 0,
    /// Counter and compare writes refused because the count was running.
    refused_running: u32 = 0,
    /// Boundaries this channel was stepped by the channel it cascades from.
    cascaded_steps: u32 = 0,
    /// Underflows handed to this channel while its own count was stopped.
    dropped_cascade: u32 = 0,

    pub fn running(self: Channel) bool {
        return self.cr & control.tstart != 0;
    }

    /// What AGTMR1 selects for this channel. The index matters: only
    /// channel 1 can take AGT0's underflow as its source.
    pub fn source(self: Channel, index: usize) clk.Source {
        return clk.sourceOf(self.mr1, index);
    }

    /// One chunk of counting at whatever source AGTMR1 and AGTMR2 select.
    pub fn tick(self: *Channel, index: usize) u32 {
        return self.tickForClock(index, default_pclkb_hz).wraps;
    }

    /// One chunk of counting scaled by bus clock `pclkb_hz`, returning full
    /// underflow and compare-match triggers.
    pub fn tickForClock(self: *Channel, index: usize, pclkb_hz: u64) AdvanceResult {
        const count = clk.stepForClock(pclkb_hz, self.source(index), self.mr2);
        return self.advanceDetailed(count);
    }

    /// A cascaded channel counts the underflows handed to it, not a clock.
    pub fn tickCascade(self: *Channel, underflows: u32) u32 {
        return self.tickCascadeDetailed(underflows).wraps;
    }

    /// Cascaded step returning both wrap count and enabled compare-match triggers.
    pub fn tickCascadeDetailed(self: *Channel, underflows: u32) AdvanceResult {
        if (underflows == 0) return .{};
        if (!self.running()) {
            self.dropped_cascade +%= underflows;
            return .{};
        }
        self.cascaded_steps +%= 1;
        return self.advanceDetailed(underflows);
    }

    /// Step the count down by `step`, flagging whatever it passed, and return the wrap count.
    pub fn advance(self: *Channel, step: u32) u32 {
        return self.advanceDetailed(step).wraps;
    }

    /// Step the count down by `step`, flagging whatever it passed, and return
    /// wraps plus whether enabled compare A / B matched.
    pub fn advanceDetailed(self: *Channel, step: u32) AdvanceResult {
        if (!self.running() or step == 0) return .{};
        const before = self.counter;
        if (before >= step) {
            self.counter = before - @as(u16, @intCast(step));
            const hits = self.match(before, false, false);
            return .{ .wraps = 0, .match_a = hits.a, .match_b = hits.b };
        }
        const span = @as(u32, self.reload) + 1;
        const deficit = step - before;
        const wraps = 1 + (deficit - 1) / span;
        self.counter = self.reload - @as(u16, @intCast((deficit - 1) % span));
        self.cr |= control.tundf;
        self.underflows +%= wraps;
        const hits = self.match(before, true, wraps > 1);
        return .{ .wraps = wraps, .match_a = hits.a, .match_b = hits.b };
    }

    const MatchHits = struct { a: bool = false, b: bool = false };

    /// Flag the compare values this chunk counted past, on the sides
    /// AGTCMSR armed. A side the driver never enabled counts the crossing
    /// and raises nothing.
    fn match(self: *Channel, before: u16, wrapped: bool, multi_wrap: bool) MatchHits {
        var hits: MatchHits = .{};
        const hit_a = (multi_wrap and self.cmpa <= self.reload) or
            crossed(before, self.counter, wrapped, self.reload, self.cmpa);
        if (hit_a) hits.a = self.side(.a, control.tcmaf, &self.matches_a);
        const hit_b = (multi_wrap and self.cmpb <= self.reload) or
            crossed(before, self.counter, wrapped, self.reload, self.cmpb);
        if (hit_b) hits.b = self.side(.b, control.tcmbf, &self.matches_b);
        return hits;
    }

    /// One crossing, on one side: the flag when the function is enabled,
    /// the masked count when it is not. Returns true when enabled & matched.
    fn side(self: *Channel, which: cmp.Side, flag: u8, count: *u32) bool {
        if (!cmp.enabled(self.cmsr, which)) {
            self.masked +%= 1;
            return false;
        }
        self.cr |= flag;
        count.* +%= 1;
        return true;
    }

    /// Whether either compare side is armed, which is what makes a compare
    /// value worth printing at all.
    pub fn comparing(self: Channel) bool {
        return cmp.enabled(self.cmsr, .a) or cmp.enabled(self.cmsr, .b);
    }

    /// TSTOP beats TSTART in the same write, and a status flag only survives
    /// a write that carried its bit set.
    fn writeControl(self: *Channel, value: u8) void {
        const keep = self.cr & value & control.flags;
        if (value & control.tstop != 0) {
            if (self.running()) self.forced_stops +%= 1;
            self.cr = keep;
            return;
        }
        const start = value & control.tstart;
        self.cr = start | (if (start != 0) control.tcstf else 0) | keep;
    }

    fn readByte(self: *const Channel, local: u32) u8 {
        if (local >= stride) return 0;
        return switch (local) {
            off.cnt, off.cnt + 1 => lane(self.counter, local - off.cnt),
            off.cma, off.cma + 1 => lane(self.cmpa, local - off.cma),
            off.cmb, off.cmb + 1 => lane(self.cmpb, local - off.cmb),
            off.cr => self.cr,
            off.mr1 => self.mr1,
            off.mr2 => self.mr2,
            off.cmsr => self.cmsr,
            else => self.shadow[local],
        };
    }

    fn writeByte(self: *Channel, local: u32, byte: u8) void {
        if (local >= stride) return;
        switch (local) {
            off.cnt, off.cnt + 1 => self.seed(local - off.cnt, byte),
            off.cma, off.cma + 1 => self.compare(&self.cmpa, local - off.cma, byte),
            off.cmb, off.cmb + 1 => self.compare(&self.cmpb, local - off.cmb, byte),
            off.cr => self.writeControl(byte),
            off.mr1 => self.mr1 = byte,
            off.mr2 => self.mr2 = byte,
            off.cmsr => self.cmsr = byte,
            else => self.shadow[local] = byte,
        }
    }

    /// A counter write sets both the live count and the value it reloads
    /// from, and only with the count stopped.
    fn seed(self: *Channel, index: u32, byte: u8) void {
        if (self.running()) {
            self.refused_running +%= 1;
            return;
        }
        self.counter = merge(self.counter, index, byte);
        self.reload = self.counter;
    }

    fn compare(self: *Channel, target: *u16, index: u32, byte: u8) void {
        if (self.running()) {
            self.refused_running +%= 1;
            return;
        }
        target.* = merge(target.*, index, byte);
    }

    pub fn quiet(self: Channel) bool {
        return self.underflows == 0 and self.matches_a == 0 and self.matches_b == 0 and
            self.masked == 0 and self.forced_stops == 0 and self.refused_running == 0 and
            self.cascaded_steps == 0 and self.dropped_cascade == 0 and !self.running();
    }
};

/// Whether a count stepping from `before` down to `after` passed `target`.
pub fn crossed(before: u16, after: u16, wrapped: bool, reload: u16, target: u16) bool {
    if (!wrapped) return target < before and target >= after;
    return target < before or (target >= after and target <= reload);
}

fn lane(value: u16, index: u32) u8 {
    return @truncate(value >> @intCast(index * 8));
}

fn merge(value: u16, index: u32, byte: u8) u16 {
    const shift: u4 = @intCast(index * 8);
    const mask = ~(@as(u16, 0xFF) << shift);
    return (value & mask) | (@as(u16, byte) << shift);
}

pub const Agt = struct {
    channels: [channels]Channel = @splat(.{}),
    /// Configured PCLKB frequency in Hz used to derive AGT pacing.
    pclkb_hz: u64 = default_pclkb_hz,
    /// Channel 0 underflows not yet handed to the event path.
    pending: u32 = 0,
    /// Channel 1 underflows not yet handed to the event path.
    pending_agt1: u32 = 0,
    /// Pending compare-match A/B events per channel (`[ch][0=A, 1=B]`).
    pending_cmp: [channels][2]u32 = @splat(.{ 0, 0 }),

    pub fn init() Agt {
        return .{};
    }

    /// Update the bus PCLKB clock frequency in Hz used for AGT pacing.
    pub fn setBusClockHz(self: *Agt, hz: u64) void {
        self.pclkb_hz = hz;
    }

    /// Record underflow and compare-match events produced by stepping `index`.
    pub fn recordChannelEvents(self: *Agt, index: usize, res: AdvanceResult) void {
        if (index == 0) {
            self.pending +%= res.wraps;
        } else if (index == 1) {
            self.pending_agt1 +%= res.wraps;
        }
        if (index < channels) {
            if (res.match_a) self.pending_cmp[index][0] +%= 1;
            if (res.match_b) self.pending_cmp[index][1] +%= 1;
        }
    }

    /// One boundary. Channels count in index order, so AGT0's underflow is
    /// already known by the time the cascade pair's high half is reached.
    pub fn tick(self: *Agt) void {
        var carried: u32 = 0;
        for (&self.channels, 0..) |*channel, index| {
            const cascaded = channel.source(index).cascaded();
            const res = if (cascaded)
                channel.tickCascadeDetailed(carried)
            else
                channel.tickForClock(index, self.pclkb_hz);
            if (index == clk.cascade.low) carried +%= res.wraps;
            self.recordChannelEvents(index, res);
        }
    }

    /// Drain up to one event per event line (AGT0/AGT1 underflow + CMPA/CMPB).
    pub fn dueEvents(self: *Agt) Due {
        var due = Due{};
        if (self.pending > 0) {
            self.pending -= 1;
            due.appendAssumeCapacity(event.agt0);
        }
        if (self.pending_cmp[0][0] > 0) {
            self.pending_cmp[0][0] -= 1;
            due.appendAssumeCapacity(event.agt0_cmpa);
        }
        if (self.pending_cmp[0][1] > 0) {
            self.pending_cmp[0][1] -= 1;
            due.appendAssumeCapacity(event.agt0_cmpb);
        }
        if (self.pending_agt1 > 0) {
            self.pending_agt1 -= 1;
            due.appendAssumeCapacity(event.agt1);
        }
        if (self.pending_cmp[1][0] > 0) {
            self.pending_cmp[1][0] -= 1;
            due.appendAssumeCapacity(event.agt1_cmpa);
        }
        if (self.pending_cmp[1][1] > 0) {
            self.pending_cmp[1][1] -= 1;
            due.appendAssumeCapacity(event.agt1_cmpb);
        }
        return due;
    }

    pub fn quiet(self: *const Agt) bool {
        for (self.channels) |channel| {
            if (!channel.quiet()) return false;
        }
        return true;
    }

    pub fn read(self: *Agt, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const channel = &self.channels[offset / stride];
        const local = offset % stride;
        var value: u32 = 0;
        var index: u32 = 0;
        while (index < width and local + index < stride) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            value |= @as(u32, channel.readByte(local + index)) << shift;
        }
        return value;
    }

    pub fn write(self: *Agt, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const channel = &self.channels[offset / stride];
        const local = offset % stride;
        var index: u32 = 0;
        while (index < width and local + index < stride) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            channel.writeByte(local + index, @truncate(value >> shift));
        }
    }

    pub fn block(self: *Agt) periph.Block {
        return .{
            .name = "AGT",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Agt = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Agt = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const agt = @This();

const ch0 = agt.win_base;

const ch1 = agt.win_base + agt.stride;

fn armed(unit: *agt.Agt, base: u32, period: u16) void {
    unit.write(base + agt.off.cnt, 2, period);
    unit.write(base + agt.off.cr, 1, agt.control.tstart);
}

test "a reset channel is stopped, empty and silent" {
    var unit = agt.Agt.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + agt.off.cr, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + agt.off.cnt, 2));
    try std.testing.expect(unit.quiet());
}

test "silicon window exposes exactly two channels (0x200) and drops phantom ch 2..9" {
    var unit = agt.Agt.init();
    try std.testing.expectEqual(@as(usize, 2), agt.channels);
    try std.testing.expectEqual(@as(u32, 0x200), agt.win_span);
    unit.write(agt.win_base + 0x200 + agt.off.cnt, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), unit.read(agt.win_base + 0x200 + agt.off.cnt, 2));
    try std.testing.expect(unit.quiet());
}

test "a counter write seeds both the count and the reload" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cnt, 2, 0x4000);
    try std.testing.expectEqual(@as(u32, 0x4000), unit.read(ch0 + agt.off.cnt, 2));
    try std.testing.expectEqual(@as(u16, 0x4000), unit.channels[0].reload);
}

test "TSTART raises the read-only count-status flag firmware polls" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x4000);
    const cr = unit.read(ch0 + agt.off.cr, 1);
    try std.testing.expect(cr & agt.control.tstart != 0);
    try std.testing.expect(cr & agt.control.tcstf != 0);
}

test "TSTOP beats TSTART in the same write, which dev discards" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x4000);
    unit.write(ch0 + agt.off.cr, 1, agt.control.tstart | agt.control.tstop);
    try std.testing.expect(!unit.channels[0].running());
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + agt.off.cr, 1) & agt.control.tcstf);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].forced_stops);
}

test "a stopped channel holds its count" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cnt, 2, 0x4000);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 0x4000), unit.read(ch0 + agt.off.cnt, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].underflows);
}

test "a running channel counts down by one step per boundary" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x4000);
    unit.tick();
    try std.testing.expectEqual(
        @as(u32, 0x4000 - agt.step_per_tick),
        unit.read(ch0 + agt.off.cnt, 2),
    );
}

test "the count underflows, reloads and latches TUNDF" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x0400);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].underflows);
    try std.testing.expect(unit.read(ch0 + agt.off.cr, 1) & agt.control.tundf != 0);
    try std.testing.expect(unit.channels[0].counter <= 0x0400);
}

test "the underflow raises the AGT0 combined event once" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x0400);
    unit.tick();
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(agt.event.agt0, due.get(0));
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "AGT1 underflow and enabled CMPA/CMPB matches emit distinct ELC events" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cmsr, 1, agt.compare.mask.tcmea | agt.compare.mask.tcmeb);
    unit.write(ch0 + agt.off.cma, 2, 0x3C00);
    unit.write(ch0 + agt.off.cmb, 2, 0x3900);
    armed(&unit, ch0, 0x4000);

    unit.write(ch1 + agt.off.cmsr, 1, agt.compare.mask.tcmea);
    unit.write(ch1 + agt.off.cma, 2, 0x0200);
    armed(&unit, ch1, 0x0400);

    unit.tick();
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 4), due.len);
    try std.testing.expectEqual(agt.event.agt0_cmpa, due.get(0));
    try std.testing.expectEqual(agt.event.agt0_cmpb, due.get(1));
    try std.testing.expectEqual(agt.event.agt1, due.get(2));
    try std.testing.expectEqual(agt.event.agt1_cmpa, due.get(3));
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "AGTMR2.CKS and setBusClockHz pace channel step rates" {
    var unit = agt.Agt.init();
    unit.setBusClockHz(60_000_000); // 3000 counts per 50 us undivided
    unit.write(ch0 + agt.off.mr2, 1, 0);
    unit.write(ch1 + agt.off.mr2, 1, 2); // /4 -> 750 counts per 50 us
    armed(&unit, ch0, 0x8000);
    armed(&unit, ch1, 0x8000);
    unit.tick();
    try std.testing.expectEqual(@as(u16, 0x8000 - 3000), unit.channels[0].counter);
    try std.testing.expectEqual(@as(u16, 0x8000 - 750), unit.channels[1].counter);
}

test "a status flag is cleared by writing its bit zero, not one" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x0400);
    unit.tick();
    unit.write(ch0 + agt.off.cr, 1, agt.control.tstart | agt.control.tundf);
    try std.testing.expect(unit.read(ch0 + agt.off.cr, 1) & agt.control.tundf != 0);
    unit.write(ch0 + agt.off.cr, 1, agt.control.tstart);
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + agt.off.cr, 1) & agt.control.tundf);
}

test "a count passing an enabled compare value sets TCMAF, which dev never raises" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cmsr, 1, agt.compare.mask.tcmea);
    unit.write(ch0 + agt.off.cma, 2, 0x3800);
    armed(&unit, ch0, 0x4000);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].matches_a);
    try std.testing.expect(unit.read(ch0 + agt.off.cr, 1) & agt.control.tcmaf != 0);
}

test "a compare value the count has not reached does not match" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cmsr, 1, agt.compare.mask.tcmeb);
    unit.write(ch0 + agt.off.cmb, 2, 0x0100);
    armed(&unit, ch0, 0x4000);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].matches_b);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].masked);
}

test "a compare AGTCMSR never enabled raises nothing and is counted instead" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cma, 2, 0x3800);
    armed(&unit, ch0, 0x4000);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].matches_a);
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + agt.off.cr, 1) & agt.control.tcmaf);
    try std.testing.expect(unit.channels[0].masked != 0);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "a counter write with the count running is refused" {
    var unit = agt.Agt.init();
    armed(&unit, ch0, 0x4000);
    unit.write(ch0 + agt.off.cnt, 2, 0x0010);
    try std.testing.expectEqual(@as(u32, 0x4000), unit.read(ch0 + agt.off.cnt, 2));
    try std.testing.expectEqual(@as(u32, 2), unit.channels[0].refused_running);
}

test "an uninterpreted register keeps what was written" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.mr1, 1, 0x5A);
    try std.testing.expectEqual(@as(u32, 0x5A), unit.read(ch0 + agt.off.mr1, 1));
    unit.write(ch0 + 0x0C, 1, 0xC3);
    try std.testing.expectEqual(@as(u32, 0xC3), unit.read(ch0 + 0x0C, 1));
}

test "a byte store lands on its own lane of the counter" {
    var unit = agt.Agt.init();
    unit.write(ch0 + agt.off.cnt, 2, 0x1234);
    unit.write(ch0 + agt.off.cnt + 1, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0xAB34), unit.read(ch0 + agt.off.cnt, 2));
}

test "the crossing test covers a chunk that wrapped through the reload" {
    try std.testing.expect(agt.crossed(0x0100, 0x3F00, true, 0x4000, 0x0080));
    try std.testing.expect(agt.crossed(0x0100, 0x3F00, true, 0x4000, 0x3F80));
    try std.testing.expect(!agt.crossed(0x0100, 0x3F00, true, 0x4000, 0x3E00));
}

test "a block answers on its own window and nowhere else" {
    var unit = agt.Agt.init();
    const block = unit.block();
    try std.testing.expect(block.covers(agt.win_base));
    try std.testing.expect(block.covers(agt.win_base + agt.win_span - 1));
    try std.testing.expect(!block.covers(agt.win_base + agt.win_span));
}

/// AGT1's TCK = 101b, the cascade encoding, written with the count stopped.
fn cascadeHigh(unit: *agt.Agt) void {
    unit.write(ch1 + agt.off.mr1, 1, @backingInt(agt.clock.Source.agt0_underflow));
}

test "the cascade pair started in the documented order loses nothing" {
    var unit = agt.Agt.init();
    cascadeHigh(&unit);
    unit.write(ch1 + agt.off.cnt, 2, 0x0010);
    unit.write(ch1 + agt.off.cr, 1, agt.control.tstart);
    armed(&unit, ch0, 0x0010);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].dropped_cascade);
    try std.testing.expect(unit.channels[1].cascaded_steps != 0);
}

test "an underflow handed to a stopped high half is lost and counted" {
    var unit = agt.Agt.init();
    cascadeHigh(&unit);
    armed(&unit, ch0, 0x0010);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        unit.tick();
    }
    try std.testing.expect(unit.channels[0].underflows != 0);
    try std.testing.expectEqual(unit.channels[0].underflows, unit.channels[1].dropped_cascade);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].cascaded_steps);
    try std.testing.expectEqual(@as(u32, 0x0000), unit.channels[1].counter);
}

test "the loss stops the moment the high half is started" {
    var unit = agt.Agt.init();
    cascadeHigh(&unit);
    armed(&unit, ch0, 0x0010);
    unit.tick();
    const lost = unit.channels[1].dropped_cascade;
    try std.testing.expect(lost != 0);
    unit.write(ch1 + agt.off.cnt, 2, 0x0010);
    unit.write(ch1 + agt.off.cr, 1, agt.control.tstart);
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(lost, unit.channels[1].dropped_cascade);
    try std.testing.expect(unit.channels[1].cascaded_steps != 0);
}

test "a stopped cascade channel with no source underflow loses nothing" {
    var unit = agt.Agt.init();
    cascadeHigh(&unit);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].dropped_cascade);
    try std.testing.expect(unit.quiet());
}

test "a lost cascade underflow breaks the channel's silence" {
    var unit = agt.Agt.init();
    cascadeHigh(&unit);
    armed(&unit, ch0, 0x0010);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        unit.tick();
    }
    try std.testing.expect(!unit.channels[1].quiet());
}

test {
    _ = clk;
    _ = cmp;
    _ = sched;
}

test "multi-wrap advance flags enabled compare values in [before, after]" {
    var ch: agt.Channel = .{
        .counter = 5,
        .reload = 10,
        .cmpa = 6,
        .cr = agt.control.tstart,
        .cmsr = agt.compare.mask.tcmea,
    };
    try std.testing.expectEqual(@as(u32, 9), ch.advance(97));
    try std.testing.expectEqual(@as(u32, 9), ch.underflows);
    try std.testing.expectEqual(@as(u16, 7), ch.counter);
    try std.testing.expect(ch.cr & agt.control.tcmaf != 0);
    try std.testing.expectEqual(@as(u32, 1), ch.matches_a);
}

test "cascaded AGT1 receives exact multi-wrap count from AGT0 in one boundary" {
    var timer = agt.Agt.init();
    timer.channels[0].counter = 1;
    timer.channels[0].reload = 1; // span = 2
    timer.channels[0].cr = agt.control.tstart;
    timer.channels[1].counter = 2000;
    timer.channels[1].reload = 2000;
    timer.channels[1].mr1 = @backingInt(agt.clock.Source.agt0_underflow);
    timer.channels[1].cr = agt.control.tstart;
    timer.tick(); // step_per_tick = 2048 -> 1024 wraps on AGT0
    try std.testing.expectEqual(@as(u32, 1024), timer.channels[0].underflows);
    try std.testing.expectEqual(@as(u16, 2000 - 1024), timer.channels[1].counter);
}
