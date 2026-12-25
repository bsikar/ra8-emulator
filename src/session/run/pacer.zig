//! Real-time pacing (RA8EMU-181, slice 1).
//!
//! The machine runs in short chunks. After each one the pacer compares the
//! virtual time the chunk reached with the host's monotonic clock and sleeps
//! off any lead, so 1x virtual time tracks the wall clock.
//!
//! When the host falls behind, nothing sleeps and the run goes as fast as it
//! can. A short lag is caught up on the next chunks; a lag past `slip_ns` is
//! written off as drift and the pacer re-anchors, so a host stall never turns
//! into a burst of catch-up the guest would see. The drift is never hidden:
//! `report` gives the requested speed, the achieved speed and the total.
//!
//! The clock is passed in, so host tests drive a fake one.
const command = @import("../transport/command.zig");

const std = @import("std");

/// One times real time, in thousandths.
const real_time_milli: u64 = 1000;

/// A lag past this is written off as drift rather than caught up.
const default_slip_ns: u64 = 100 * std.time.ns_per_ms;

/// A monotonic clock in nanoseconds that can also wait.
pub const Clock = struct {
    ctx: *anyopaque,
    nowFn: *const fn (ctx: *anyopaque) u64,
    sleepFn: *const fn (ctx: *anyopaque, ns: u64) void,

    pub fn now(self: Clock) u64 {
        return self.nowFn(self.ctx);
    }

    pub fn sleep(self: Clock, ns: u64) void {
        self.sleepFn(self.ctx, ns);
    }
};

/// What a paced run achieved.
pub const Report = struct {
    requested_milli: u64,
    /// Virtual time over wall time, in thousandths; zero before any wall
    /// time has gone by.
    achieved_milli: u64,
    /// Wall nanoseconds the run is behind its schedule: what was written
    /// off plus any lag still outstanding.
    drift_ns: u64,
    /// How many times the pacer re-anchored after a lag past `slip_ns`.
    slips: u64,
    /// Wall nanoseconds spent waiting for the wall clock.
    slept_ns: u64,
};

pub const Pacer = struct {
    speed_milli: u64 = real_time_milli,
    slip_ns: u64 = default_slip_ns,
    /// The wall and virtual times the schedule counts from.
    anchor_wall: u64 = 0,
    anchor_virtual: u64 = 0,
    /// Where the run started, for the achieved speed.
    start_wall: u64 = 0,
    start_virtual: u64 = 0,
    written_off_ns: u64 = 0,
    slips: u64 = 0,
    slept_ns: u64 = 0,

    /// Start pacing at `virtual_ns`. A zero speed is taken as real time.
    pub fn begin(clock: Clock, virtual_ns: u64, speed_milli: u64) Pacer {
        const wall = clock.now();
        return .{
            .speed_milli = if (speed_milli == 0) real_time_milli else speed_milli,
            .anchor_wall = wall,
            .anchor_virtual = virtual_ns,
            .start_wall = wall,
            .start_virtual = virtual_ns,
        };
    }

    /// Call after each chunk with the virtual time it reached.
    pub fn pace(self: *Pacer, clock: Clock, virtual_ns: u64) void {
        const due = self.dueWall(virtual_ns);
        const at = clock.now();
        if (at < due) {
            clock.sleep(due - at);
            self.slept_ns += due - at;
            return;
        }
        const lag = at - due;
        if (lag <= self.slip_ns) return;
        self.written_off_ns += lag;
        self.slips += 1;
        self.anchor_wall = at;
        self.anchor_virtual = virtual_ns;
    }

    /// Change the factor from here on. The schedule re-anchors at this
    /// moment, so virtual time carries on from where it is, with no jump.
    /// A zero factor is ignored; pausing is the session's (RA8EMU-184).
    pub fn setSpeed(self: *Pacer, clock: Clock, virtual_ns: u64, speed_milli: u64) void {
        if (speed_milli == 0) return;
        const at = clock.now();
        self.written_off_ns += at -| self.dueWall(virtual_ns);
        self.anchor_wall = at;
        self.anchor_virtual = virtual_ns;
        self.speed_milli = speed_milli;
    }

    pub fn report(self: *const Pacer, clock: Clock, virtual_ns: u64) Report {
        const at = clock.now();
        const due = self.dueWall(virtual_ns);
        return .{
            .requested_milli = self.speed_milli,
            .achieved_milli = ratioMilli(
                virtual_ns -| self.start_virtual,
                at -| self.start_wall,
            ),
            .drift_ns = self.written_off_ns + (at -| due),
            .slips = self.slips,
            .slept_ns = self.slept_ns,
        };
    }

    /// The wall time `virtual_ns` is due at on the current schedule.
    fn dueWall(self: *const Pacer, virtual_ns: u64) u64 {
        const ran = virtual_ns -| self.anchor_virtual;
        const wall = @as(u128, ran) * real_time_milli / self.speed_milli;
        return self.anchor_wall + @as(u64, @intCast(@min(wall, std.math.maxInt(u64) - self.anchor_wall)));
    }
};

fn ratioMilli(virtual_ns: u64, wall_ns: u64) u64 {
    if (wall_ns == 0) return 0;
    const r = @as(u128, virtual_ns) * real_time_milli / wall_ns;
    return @intCast(@min(r, std.math.maxInt(u64)));
}

/// The host's monotonic clock: the awake clock, read and slept on through
/// the run's io.
pub const HostClock = struct {
    io: std.Io,
    start: std.Io.Timestamp,

    pub fn init(io: std.Io) HostClock {
        return .{ .io = io, .start = .now(io, .awake) };
    }

    pub fn clock(self: *HostClock) Clock {
        return .{ .ctx = self, .nowFn = nowHost, .sleepFn = sleepHost };
    }

    /// The transport's wall view of this clock: host nanoseconds since init,
    /// read-only, so a front end paces a job without sleeping against it.
    pub fn wall(self: *HostClock) command.Wall {
        return .{ .context = self, .nowFn = nowHost };
    }

    fn nowHost(ctx: *anyopaque) u64 {
        const self: *HostClock = @ptrCast(@alignCast(ctx));
        const ran = self.start.untilNow(self.io, .awake).nanoseconds;
        return @intCast(std.math.clamp(ran, 0, std.math.maxInt(u64)));
    }

    /// A cancelled sleep wakes early; the pacer reads the clock again and
    /// counts any shortfall as drift, so there is nothing to report.
    fn sleepHost(ctx: *anyopaque, ns: u64) void {
        const self: *HostClock = @ptrCast(@alignCast(ctx));
        self.io.sleep(.fromNanoseconds(ns), .awake) catch |err| switch (err) {
            error.Canceled => return,
        };
    }
};

const test_self = @This();

const test_pacer = test_self;

const test_Pacer = test_pacer.Pacer;
const ms = std.time.ns_per_ms;
const test_s = std.time.ns_per_s;

/// Wall time only moves when the test says so or the pacer sleeps.
const Fake = struct {
    at: u64 = 0,
    slept: u64 = 0,

    fn clock(self: *Fake) test_pacer.Clock {
        return .{ .ctx = self, .nowFn = now, .sleepFn = sleep };
    }

    fn now(ctx: *anyopaque) u64 {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return self.at;
    }

    fn sleep(ctx: *anyopaque, ns: u64) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.at += ns;
        self.slept += ns;
    }
};

test "a fast host sleeps off its lead so 1x tracks the wall clock" {
    var fake = Fake{};
    var p = test_Pacer.begin(fake.clock(), 0, test_pacer.real_time_milli);
    var virtual: u64 = 0;
    // 60 s of virtual time in 10 ms chunks, each taking 1 ms of host time.
    for (0..6000) |_| {
        fake.at += 1 * ms;
        virtual += 10 * ms;
        p.pace(fake.clock(), virtual);
    }
    try std.testing.expectEqual(@as(u64, 60 * test_s), fake.at);
    const r = p.report(fake.clock(), virtual);
    try std.testing.expectEqual(@as(u64, 1000), r.requested_milli);
    try std.testing.expectEqual(@as(u64, 1000), r.achieved_milli);
    try std.testing.expectEqual(@as(u64, 0), r.drift_ns);
    try std.testing.expectEqual(@as(u64, 54 * test_s), r.slept_ns);
}

test "a speed factor scales the wall time a run takes" {
    var fake = Fake{};
    var p = test_Pacer.begin(fake.clock(), 5 * test_s, 2000);
    p.pace(fake.clock(), 15 * test_s);
    try std.testing.expectEqual(@as(u64, 5 * test_s), fake.at);
    p = test_Pacer.begin(fake.clock(), 0, 500);
    p.pace(fake.clock(), 1 * test_s);
    try std.testing.expectEqual(@as(u64, 7 * test_s), fake.at);
    try std.testing.expectEqual(@as(u64, 500), p.report(fake.clock(), 1 * test_s).achieved_milli);
}

test "a short lag is caught up without sleeping and leaves no drift" {
    var fake = Fake{};
    var p = test_Pacer.begin(fake.clock(), 0, test_pacer.real_time_milli);
    fake.at += 50 * ms; // a 10 ms chunk took 50 ms
    p.pace(fake.clock(), 10 * ms);
    try std.testing.expectEqual(@as(u64, 0), fake.slept);
    try std.testing.expectEqual(@as(u64, 40 * ms), p.report(fake.clock(), 10 * ms).drift_ns);
    fake.at += 1 * ms; // a fast chunk eats into the lag without sleeping
    p.pace(fake.clock(), 50 * ms);
    try std.testing.expectEqual(@as(u64, 0), fake.slept);
    fake.at += 1 * ms; // once caught up it is back on schedule
    p.pace(fake.clock(), 100 * ms);
    try std.testing.expectEqual(@as(u64, 100 * ms), fake.at);
    try std.testing.expectEqual(@as(u64, 48 * ms), fake.slept);
    const r = p.report(fake.clock(), 100 * ms);
    try std.testing.expectEqual(@as(u64, 0), r.drift_ns);
    try std.testing.expectEqual(@as(u64, 0), r.slips);
}

test "a stall past the slip limit is written off as drift and re-anchored" {
    var fake = Fake{};
    var p = test_Pacer.begin(fake.clock(), 0, test_pacer.real_time_milli);
    fake.at += 2 * test_s; // the host stalled during a 10 ms chunk
    p.pace(fake.clock(), 10 * ms);
    var r = p.report(fake.clock(), 10 * ms);
    try std.testing.expectEqual(@as(u64, 1), r.slips);
    try std.testing.expectEqual(@as(u64, 2 * test_s - 10 * ms), r.drift_ns);
    // Afterwards it paces at 1x again from the new anchor, without a burst.
    fake.at += 1 * ms;
    p.pace(fake.clock(), 20 * ms);
    try std.testing.expectEqual(@as(u64, 2 * test_s + 10 * ms), fake.at);
    r = p.report(fake.clock(), 20 * ms);
    try std.testing.expectEqual(@as(u64, 2 * test_s - 10 * ms), r.drift_ns);
    try std.testing.expect(r.achieved_milli < 1000);
}

test "a host that can never keep up runs flat out and reports it" {
    var fake = Fake{};
    var p = test_Pacer.begin(fake.clock(), 0, test_pacer.real_time_milli);
    var virtual: u64 = 0;
    for (0..100) |_| {
        fake.at += 20 * ms; // every 10 ms chunk takes 20 ms
        virtual += 10 * ms;
        p.pace(fake.clock(), virtual);
    }
    const r = p.report(fake.clock(), virtual);
    try std.testing.expectEqual(@as(u64, 0), fake.slept);
    try std.testing.expectEqual(@as(u64, 500), r.achieved_milli);
    try std.testing.expectEqual(@as(u64, 1 * test_s), r.drift_ns);
}

test "a zero speed means real time and no wall time reports zero" {
    var fake = Fake{};
    const p = test_Pacer.begin(fake.clock(), 0, 0);
    try std.testing.expectEqual(@as(u64, 1000), p.speed_milli);
    try std.testing.expectEqual(@as(u64, 0), p.report(fake.clock(), 0).achieved_milli);
}

test "the host clock moves forward" {
    var host = test_pacer.HostClock.init(std.testing.io);
    const c = host.clock();
    const a = c.now();
    c.sleep(1000);
    try std.testing.expect(c.now() >= a);
}
