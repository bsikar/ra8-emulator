//! Thread switches as a trace, from stores to the RTOS (`_tx_*` ABI) current-thread
//! pointer (RA8EMU-222).
//!
//! The `_tx_*` ABI names the running thread in `_tx_thread_current_ptr`: the
//! scheduler writes the next thread's control block there as it switches,
//! and zero while no thread runs. A store of a new value is a switch, a
//! store of zero is idle, and a store of the value already there is no
//! switch at all, so it is not recorded.
//!
//! Exception entry and return go in the same trace (RA8EMU-224), so a
//! switch reads between the PendSV that made it and the return after.
//!
//! This file knows nothing about the core. Whatever sees the
//! store hands it the core, the virtual time and the value; the hook that
//! does so is RA8EMU-221.
const std = @import("std");

const rtos_load = @import("load.zig");

pub const limits = struct {
    /// Events kept, oldest first. A run that switches more than this keeps
    /// the opening and counts the rest, so the memory a trace costs is
    /// fixed however long the run goes.
    pub const kept: usize = 256;
    /// Cores the RA8 parts have: CPU0 and CPU1.
    pub const cores: usize = 2;
};

pub const Kind = enum { switch_to, idle, enter, leave };

/// One change of the running thread, or one exception entered or returned
/// from, on one core.
pub const Event = struct {
    /// Virtual time as the store landed, in the run's timebase.
    when: u64,
    core: u1,
    kind: Kind,
    /// The control block now running; zero for idle and for exceptions.
    thread: u32 = 0,
    /// The exception entered or returned from; zero for thread events.
    exception: u16 = 0,
};

/// Sees every event as it is recorded, before the kept-events cap, so an
/// index fed from it never loses the events a long run drops from the list.
pub const Observer = struct {
    context: *anyopaque,
    eventFn: *const fn (context: *anyopaque, event: Event) void,
};

pub const Trace = struct {
    /// Called for every event, kept or dropped; null sees nothing.
    observer: ?Observer = null,
    events: [limits.kept]Event = undefined,
    len: usize = 0,
    /// Events past `limits.kept`, counted and not kept.
    dropped: usize = 0,
    /// What each core last stored, so a repeat is not taken for a switch.
    current: [limits.cores]?u32 = .{ null, null },
    /// CPU load, fed every event, kept ones and dropped ones alike
    /// (RA8EMU-267), so `--cpu-load` covers the whole run.
    load: rtos_load.Load = .{},
    /// The clock the load is charged in, borrowed: instructions retired on
    /// the traced core. Null charges in each event's own stamp, which is
    /// every unit test. The period clock is too coarse for load: a few
    /// SysTick periods cover millions of instructions.
    fine: ?*const u64 = null,

    /// Take one store to the current-thread pointer.
    pub fn store(self: *Trace, core: u1, when: u64, value: u32) void {
        if (self.current[core]) |was| {
            if (was == value) return;
        }
        self.current[core] = value;
        self.push(.{
            .when = when,
            .core = core,
            .kind = if (value == 0) .idle else .switch_to,
            .thread = value,
        });
    }

    /// Take one exception entered (`.enter`) or returned from (`.leave`).
    pub fn exception(self: *Trace, core: u1, when: u64, kind: Kind, number: u16) void {
        self.push(.{ .when = when, .core = core, .kind = kind, .exception = number });
    }

    fn push(self: *Trace, one: Event) void {
        var timed = one;
        if (self.fine) |clock| timed.when = clock.*;
        self.load.feed(timed);
        if (self.observer) |watching| watching.eventFn(watching.context, timed);
        if (self.len == limits.kept) {
            self.dropped += 1;
            return;
        }
        self.events[self.len] = one;
        self.len += 1;
    }

    /// The load clock now: the borrowed fine clock, else `fallback`.
    pub fn loadNow(self: *const Trace, fallback: u64) u64 {
        return if (self.fine) |clock| clock.* else fallback;
    }

    /// The events kept, oldest first.
    pub fn list(self: *const Trace) []const Event {
        return self.events[0..self.len];
    }

    /// The events kept for one core, written into the caller's buffer.
    fn onCore(self: *const Trace, core: u1, into: []Event) []const Event {
        var count: usize = 0;
        for (self.list()) |one| {
            if (one.core != core) continue;
            if (count == into.len) break;
            into[count] = one;
            count += 1;
        }
        return into[0..count];
    }
};

const test_self = @This();

const rtos_trace = test_self;

test "a new thread pointer is a switch, zero is idle" {
    var trace = rtos_trace.Trace{};
    trace.store(0, 10, 0x2200_1000);
    trace.store(0, 25, 0);
    trace.store(0, 40, 0x2200_2000);
    const got = trace.list();
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqual(rtos_trace.Kind.switch_to, got[0].kind);
    try std.testing.expectEqual(@as(u32, 0x2200_1000), got[0].thread);
    try std.testing.expectEqual(@as(u64, 10), got[0].when);
    try std.testing.expectEqual(rtos_trace.Kind.idle, got[1].kind);
    try std.testing.expectEqual(@as(u64, 25), got[1].when);
    try std.testing.expectEqual(@as(u32, 0x2200_2000), got[2].thread);
}

test "storing the thread already running is not a switch" {
    var trace = rtos_trace.Trace{};
    trace.store(0, 1, 0x2200_1000);
    trace.store(0, 2, 0x2200_1000);
    trace.store(0, 3, 0x2200_1000);
    try std.testing.expectEqual(@as(usize, 1), trace.list().len);
}

test "each core keeps its own running thread" {
    var trace = rtos_trace.Trace{};
    trace.store(0, 1, 0x2200_1000);
    trace.store(1, 2, 0x2200_1000);
    trace.store(1, 3, 0x2200_1000);
    var room: [4]rtos_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 2), trace.list().len);
    const second = trace.onCore(1, &room);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqual(@as(u64, 2), second[0].when);
}

test "a full trace keeps the opening and counts the rest" {
    var trace = rtos_trace.Trace{};
    const extra: usize = 5;
    for (0..rtos_trace.limits.kept + extra) |n| {
        trace.store(0, n, @intCast(n + 1));
    }
    try std.testing.expectEqual(rtos_trace.limits.kept, trace.list().len);
    try std.testing.expectEqual(extra, trace.dropped);
    try std.testing.expectEqual(@as(u32, 1), trace.list()[0].thread);
}
