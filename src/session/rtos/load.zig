//! CPU load from the RTOS trace's events (RA8EMU-269).
//!
//! Fed the same events src/session/rtos/trace.zig records, in order, this
//! charges the virtual time between two of them to whatever ran in it on
//! that core: the innermost active exception if one is, else the running
//! thread, else idle. Time before a core's first event goes to `before`,
//! because nothing yet says what ran.
//!
//! One exception to "innermost exception first": ThreadX's Cortex-M
//! scheduler waits for work inside PendSV_Handler, looping on WFI in
//! `__tx_ts_wait` in Handler mode after storing 0 to the current-thread
//! pointer (RA8EMU-303). Charged as PendSV, an idle board reads as 99%
//! scheduler. So once an `idle` arrives while PendSV is the innermost
//! exception, that PendSV's time goes to idle until a thread is switched
//! in or the PendSV returns. An exception nested inside the wait (SysTick)
//! still charges itself.
//!
//! Only time inside the window [from, to) is charged, and totals run as the
//! events arrive, so the load does not depend on the trace's 256-event ring
//! and costs fixed memory however long the run goes.
const std = @import("std");

const rtos_trace = @import("trace.zig");
const test_hook = @import("hook.zig");

pub const limits = struct {
    /// Distinct owners (threads, exceptions, idle) kept per core. Time for
    /// any past this goes to `Core.other`.
    pub const slots: usize = 32;
    /// Exceptions nested deeper than this keep charging the deepest kept.
    pub const depth: usize = 8;
    pub const cores: usize = rtos_trace.limits.cores;
};

/// PendSV's exception number (DDI0553 B3.30).
const pend_sv: u16 = 14;

pub const Kind = enum { before, idle, thread, exception };

/// What time is charged to: a thread by its control block, an exception
/// by its number, or idle or `before` with no id.
pub const Owner = struct {
    kind: Kind,
    id: u32 = 0,

    fn eql(self: Owner, other: Owner) bool {
        return self.kind == other.kind and self.id == other.id;
    }
};

pub const Slot = struct {
    owner: Owner,
    ticks: u64 = 0,
};

/// One core's running state and totals.
pub const Core = struct {
    since: u64 = 0,
    thread: Owner = .{ .kind = .before },
    stack: [limits.depth]u16 = undefined,
    depth: usize = 0,
    /// The depth of the PendSV a scheduler is idling in, or 0 for none.
    waiting: usize = 0,
    slots: [limits.slots]Slot = undefined,
    len: usize = 0,
    /// Ticks owed to owners past `limits.slots`.
    other: u64 = 0,

    pub fn running(self: *const Core) Owner {
        if (self.depth == 0) return self.thread;
        if (self.waiting == self.depth) return .{ .kind = .idle };
        const top = @min(self.depth, limits.depth) - 1;
        return .{ .kind = .exception, .id = self.stack[top] };
    }

    fn add(self: *Core, owner: Owner, ticks: u64) void {
        if (ticks == 0) return;
        for (self.slots[0..self.len]) |*one| {
            if (one.owner.eql(owner)) {
                one.ticks += ticks;
                return;
            }
        }
        if (self.len == limits.slots) {
            self.other += ticks;
            return;
        }
        self.slots[self.len] = .{ .owner = owner, .ticks = ticks };
        self.len += 1;
    }

    pub fn take(self: *Core, one: rtos_trace.Event) void {
        switch (one.kind) {
            .switch_to => {
                self.thread = .{ .kind = .thread, .id = one.thread };
                self.waiting = 0;
            },
            .idle => {
                self.thread = .{ .kind = .idle };
                if (self.innermost() == pend_sv) self.waiting = self.depth;
            },
            .enter => {
                if (self.depth < limits.depth) self.stack[self.depth] = one.exception;
                self.depth += 1;
            },
            .leave => {
                if (self.waiting == self.depth) self.waiting = 0;
                self.depth -|= 1;
            },
        }
    }

    /// The innermost active exception's number, or null in Thread mode.
    fn innermost(self: *const Core) ?u16 {
        if (self.depth == 0) return null;
        return self.stack[@min(self.depth, limits.depth) - 1];
    }
};

/// The stretch of virtual time a load is charged over, [from, to).
pub const Window = struct {
    from: u64 = 0,
    to: u64 = std.math.maxInt(u64),
};

pub const Load = struct {
    from: u64 = 0,
    to: u64 = std.math.maxInt(u64),
    cores: [limits.cores]Core = .{ .{}, .{} },

    /// Take one trace event. Events for one core must come in time order.
    pub fn feed(self: *Load, one: rtos_trace.Event) void {
        self.charge(one.core, one.when);
        self.cores[one.core].take(one);
    }

    /// Charge every core up to `now`, as the run ends.
    pub fn finish(self: *Load, now: u64) void {
        for (0..limits.cores) |index| {
            self.charge(@intCast(index), now);
        }
    }

    /// The owners one core's time went to, in the order first charged.
    pub fn rows(self: *const Load, core: u1) []const Slot {
        const one = &self.cores[core];
        return one.slots[0..one.len];
    }

    /// Every tick charged on one core, `other` included.
    pub fn total(self: *const Load, core: u1) u64 {
        const one = &self.cores[core];
        var sum: u64 = one.other;
        for (one.slots[0..one.len]) |slot| {
            sum += slot.ticks;
        }
        return sum;
    }

    fn charge(self: *Load, core: u1, now: u64) void {
        const one = &self.cores[core];
        const start = @max(one.since, self.from);
        const end = @min(now, self.to);
        if (end > start) one.add(one.running(), end - start);
        if (now > one.since) one.since = now;
    }
};

const test_self = @This();

const rtos_load = test_self;
const test_Event = test_hook.rtos.trace.Event;

const blink_a: u32 = 0x2200_10F0;
const blink_b: u32 = 0x2200_11A0;
const systick: u16 = 15;
const pendsv: u16 = 14;

fn ticksOf(load: *const rtos_load.Load, core: u1, owner: rtos_load.Owner) u64 {
    for (load.rows(core)) |slot| {
        if (slot.owner.kind == owner.kind and slot.owner.id == owner.id) return slot.ticks;
    }
    return 0;
}

fn test_thread(id: u32) rtos_load.Owner {
    return .{ .kind = .thread, .id = id };
}

fn test_exception(number: u16) rtos_load.Owner {
    return .{ .kind = .exception, .id = number };
}

test "threads are charged from their switch to the next one" {
    var load = rtos_load.Load{};
    load.feed(.{ .when = 10, .core = 0, .kind = .switch_to, .thread = blink_a });
    load.feed(.{ .when = 40, .core = 0, .kind = .switch_to, .thread = blink_b });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 10), ticksOf(&load, 0, .{ .kind = .before }));
    try std.testing.expectEqual(@as(u64, 30), ticksOf(&load, 0, test_thread(blink_a)));
    try std.testing.expectEqual(@as(u64, 60), ticksOf(&load, 0, test_thread(blink_b)));
    try std.testing.expectEqual(@as(u64, 100), load.total(0));
}

test "idle is its own owner" {
    var load = rtos_load.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .switch_to, .thread = blink_a });
    load.feed(.{ .when = 25, .core = 0, .kind = .idle });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 25), ticksOf(&load, 0, test_thread(blink_a)));
    try std.testing.expectEqual(@as(u64, 75), ticksOf(&load, 0, .{ .kind = .idle }));
}

test "nested exceptions charge the innermost, then hand back" {
    var load = rtos_load.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .switch_to, .thread = blink_a });
    load.feed(.{ .when = 10, .core = 0, .kind = .enter, .exception = systick });
    load.feed(.{ .when = 14, .core = 0, .kind = .enter, .exception = pendsv });
    load.feed(.{ .when = 20, .core = 0, .kind = .switch_to, .thread = blink_b });
    load.feed(.{ .when = 21, .core = 0, .kind = .leave, .exception = pendsv });
    load.feed(.{ .when = 23, .core = 0, .kind = .leave, .exception = systick });
    load.finish(50);
    try std.testing.expectEqual(@as(u64, 10), ticksOf(&load, 0, test_thread(blink_a)));
    try std.testing.expectEqual(@as(u64, 4 + 2), ticksOf(&load, 0, test_exception(systick)));
    try std.testing.expectEqual(@as(u64, 7), ticksOf(&load, 0, test_exception(pendsv)));
    try std.testing.expectEqual(@as(u64, 27), ticksOf(&load, 0, test_thread(blink_b)));
    try std.testing.expectEqual(@as(u64, 50), load.total(0));
}

test "the window cuts the intervals that cross it" {
    var load = rtos_load.Load{ .from = 20, .to = 60 };
    load.feed(.{ .when = 0, .core = 0, .kind = .switch_to, .thread = blink_a });
    load.feed(.{ .when = 30, .core = 0, .kind = .switch_to, .thread = blink_b });
    load.feed(.{ .when = 50, .core = 0, .kind = .idle });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 10), ticksOf(&load, 0, test_thread(blink_a)));
    try std.testing.expectEqual(@as(u64, 20), ticksOf(&load, 0, test_thread(blink_b)));
    try std.testing.expectEqual(@as(u64, 10), ticksOf(&load, 0, .{ .kind = .idle }));
    try std.testing.expectEqual(@as(u64, 40), load.total(0));
}

test "two cores keep their own owners and clocks" {
    var load = rtos_load.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .switch_to, .thread = blink_a });
    load.feed(.{ .when = 5, .core = 1, .kind = .switch_to, .thread = blink_b });
    load.feed(.{ .when = 8, .core = 1, .kind = .enter, .exception = systick });
    load.feed(.{ .when = 9, .core = 1, .kind = .leave, .exception = systick });
    load.finish(20);
    try std.testing.expectEqual(@as(u64, 20), ticksOf(&load, 0, test_thread(blink_a)));
    try std.testing.expectEqual(@as(u64, 0), ticksOf(&load, 0, test_exception(systick)));
    try std.testing.expectEqual(@as(u64, 5), ticksOf(&load, 1, .{ .kind = .before }));
    try std.testing.expectEqual(@as(u64, 3 + 11), ticksOf(&load, 1, test_thread(blink_b)));
    try std.testing.expectEqual(@as(u64, 1), ticksOf(&load, 1, test_exception(systick)));
    try std.testing.expectEqual(@as(u64, 20), load.total(1));
}

test "owners past the slot limit go to other, and a stray leave is harmless" {
    var load = rtos_load.Load{};
    var when: u64 = 0;
    for (0..rtos_load.limits.slots + 2) |index| {
        load.feed(
            .{ .when = when, .core = 0, .kind = .switch_to, .thread = 0x2200_0000 + @as(u32, @intCast(index)) * 0x100 },
        );
        when += 10;
    }
    load.feed(.{ .when = when, .core = 0, .kind = .leave, .exception = systick });
    load.finish(when + 10);
    try std.testing.expectEqual(rtos_load.limits.slots, load.rows(0).len);
    try std.testing.expect(load.cores[0].other > 0);
    try std.testing.expectEqual(when + 10, load.total(0));
}

const test_rtos_load_2 = test_self;

const test_blink_a_2: u32 = 0x2200_10F0;
const test_systick_2: u16 = 15;
const test_pendsv_2: u16 = test_rtos_load_2.pend_sv;
const test_idle_2: test_rtos_load_2.Owner = .{ .kind = .idle };

fn test_ticksOf_2(load: *const test_rtos_load_2.Load, core: u1, owner: test_rtos_load_2.Owner) u64 {
    for (load.rows(core)) |slot| {
        if (slot.owner.kind == owner.kind and slot.owner.id == owner.id) return slot.ticks;
    }
    return 0;
}

fn test_exception_2(number: u16) test_rtos_load_2.Owner {
    return .{ .kind = .exception, .id = number };
}

test "the wait inside PendSV after an idle store is charged to idle" {
    var load = test_rtos_load_2.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .switch_to, .thread = test_blink_a_2 });
    load.feed(.{ .when = 100, .core = 0, .kind = .enter, .exception = test_pendsv_2 });
    load.feed(.{ .when = 105, .core = 0, .kind = .idle });
    load.finish(1000);
    try std.testing.expectEqual(@as(u64, 5), test_ticksOf_2(&load, 0, test_exception_2(test_pendsv_2)));
    try std.testing.expectEqual(@as(u64, 895), test_ticksOf_2(&load, 0, test_idle_2));
}

test "a SysTick nested in the wait charges itself, then the wait resumes as idle" {
    var load = test_rtos_load_2.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .enter, .exception = test_pendsv_2 });
    load.feed(.{ .when = 5, .core = 0, .kind = .idle });
    load.feed(.{ .when = 500, .core = 0, .kind = .enter, .exception = test_systick_2 });
    load.feed(.{ .when = 540, .core = 0, .kind = .leave, .exception = test_systick_2 });
    load.finish(1000);
    try std.testing.expectEqual(@as(u64, 40), test_ticksOf_2(&load, 0, test_exception_2(test_systick_2)));
    try std.testing.expectEqual(@as(u64, 955), test_ticksOf_2(&load, 0, test_idle_2));
    try std.testing.expectEqual(@as(u64, 5), test_ticksOf_2(&load, 0, test_exception_2(test_pendsv_2)));
}

test "a switch inside the PendSV ends the wait and its tail is PendSV again" {
    var load = test_rtos_load_2.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .enter, .exception = test_pendsv_2 });
    load.feed(.{ .when = 5, .core = 0, .kind = .idle });
    load.feed(.{ .when = 18, .core = 0, .kind = .switch_to, .thread = test_blink_a_2 });
    load.feed(.{ .when = 35, .core = 0, .kind = .leave, .exception = test_pendsv_2 });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 22), test_ticksOf_2(&load, 0, test_exception_2(test_pendsv_2)));
    try std.testing.expectEqual(@as(u64, 13), test_ticksOf_2(&load, 0, test_idle_2));
    try std.testing.expectEqual(@as(u64, 65), test_ticksOf_2(&load, 0, .{ .kind = .thread, .id = test_blink_a_2 }));
}

test "an idle store under a SysTick does not turn the SysTick into idle" {
    var load = test_rtos_load_2.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .enter, .exception = test_systick_2 });
    load.feed(.{ .when = 10, .core = 0, .kind = .idle });
    load.feed(.{ .when = 40, .core = 0, .kind = .leave, .exception = test_systick_2 });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 40), test_ticksOf_2(&load, 0, test_exception_2(test_systick_2)));
    try std.testing.expectEqual(@as(u64, 60), test_ticksOf_2(&load, 0, test_idle_2));
}

test "a PendSV entered again after the wait returned is charged as PendSV" {
    var load = test_rtos_load_2.Load{};
    load.feed(.{ .when = 0, .core = 0, .kind = .enter, .exception = test_pendsv_2 });
    load.feed(.{ .when = 5, .core = 0, .kind = .idle });
    load.feed(.{ .when = 50, .core = 0, .kind = .leave, .exception = test_pendsv_2 });
    load.feed(.{ .when = 60, .core = 0, .kind = .enter, .exception = test_pendsv_2 });
    load.feed(.{ .when = 70, .core = 0, .kind = .leave, .exception = test_pendsv_2 });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 15), test_ticksOf_2(&load, 0, test_exception_2(test_pendsv_2)));
    try std.testing.expectEqual(@as(u64, 85), test_ticksOf_2(&load, 0, test_idle_2));
}

test "the wait is kept per core" {
    var load = test_rtos_load_2.Load{};
    load.feed(.{ .when = 0, .core = 1, .kind = .enter, .exception = test_pendsv_2 });
    load.feed(.{ .when = 5, .core = 1, .kind = .idle });
    load.feed(.{ .when = 0, .core = 0, .kind = .enter, .exception = test_pendsv_2 });
    load.finish(100);
    try std.testing.expectEqual(@as(u64, 95), test_ticksOf_2(&load, 1, test_idle_2));
    try std.testing.expectEqual(@as(u64, 100), test_ticksOf_2(&load, 0, test_exception_2(test_pendsv_2)));
}
