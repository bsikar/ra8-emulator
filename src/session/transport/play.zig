//! The transport's play and continue queueing and slice execution.

const std = @import("std");

const api = @import("../api.zig");
const command_mod = @import("command.zig");
const debug_session = @import("../session.zig");
const line = @import("../line.zig");
const replay_feeder = @import("../history/replay_feeder.zig");
const session_speed = @import("../speed.zig");
const stop_machine = @import("../stop_machine.zig");
const transport_mod = @import("transport.zig");
const watch_table = @import("../watch/table.zig");
const window_trail = @import("../history/window_trail.zig");

const Transport = transport_mod.Transport;
const Job = transport_mod.Job;
const Error = command_mod.Error;
const Ticket = command_mod.Ticket;

pub const max_slice_budget: u64 = 25_000;

/// Validate, pace and queue a play or continue job.
pub fn queue(self: *Transport, speed: ?f64, kind: Job.Kind, dir: command_mod.Direction) !Ticket {
    if (dir == .back and self.session.smooth_rewind == null) return Error.NotReady;
    const change = session_speed.Change.of(speed, debug_session.limits.default_budget) catch return Error.InvalidSpeed;
    const core = self.session.currentCore();
    const prior = transport_mod.budgetOf(self.session, core);
    self.cancel();
    self.epoch += 1;
    const slice_budget = @min(change.budget, max_slice_budget);
    try self.session.setRunBudget(core, slice_budget);
    errdefer self.session.setRunBudget(core, prior) catch |err| {
        std.log.warn("transport: restore run budget failed: {s}", .{@errorName(err)});
    };
    if (dir == .back) {
        try self.session.smooth_rewind.?.start(speed orelse 1.0);
    } else if (self.session.speed) |hook| {
        try hook.setFn(hook.context, change.milli);
    }
    const ticket = self.issue();
    self.job = .{
        .ticket = ticket,
        .epoch = self.epoch,
        .core = core,
        .kind = kind,
        .prior_budget = prior,
        .budget = slice_budget,
        .dir = dir,
        .speed = speed,
    };
    return ticket;
}

/// Evaluates memory write watchpoints against byte swap records during redo.
/// Records targeting peripheral component parts (part != null) are skipped
/// before calculating guest addresses, and arithmetic is overflow-safe.
pub fn checkWatchHit(watches: *watch_table.Table, records: []const window_trail.ByteSwapRecord) ?watch_table.Hit {
    for (records) |rec| {
        if (rec.part != null or rec.data.len == 0) continue;
        const full_addr = std.math.add(u64, rec.base, rec.offset) catch continue;
        var off: usize = 0;
        while (off < rec.data.len) {
            const chunk_addr = std.math.add(u64, full_addr, off) catch break;
            const addr = std.math.cast(u32, chunk_addr) orelse break;
            const w_len: u8 = @intCast(@min(rec.data.len - off, 255));
            if (watches.hit(addr, w_len, .write)) |hit| return hit;
            off += w_len;
        }
    }
    return null;
}

const RedoOutcome = union(enum) { fallthrough, more, ended: api.Ended };
const SlotOutcome = union(enum) { next, abort, ended: api.Ended };

/// Drive one play or continue slice at the session's run budget. Inside
/// the recorded past the run replays (run_slice.zig) and re-applies the
/// line's interventions, which load once, due after the position the
/// machine already stands at.
pub fn slice(self: *Transport, job: *Job) !?api.Ended {
    if (job.dir == .back) return reverseSlice(self, job);
    switch (try redoWindow(self, job)) {
        .fallthrough => {},
        .more => return null,
        .ended => |ended| return ended,
    }
    if (self.session.replay_feeder == null and line.inPast(self.session)) {
        if (self.history) |br| if (br.logBytes) |read| {
            try replay_feeder.loadSessionInterventions(self.session, try read(br.context), .after);
        };
    }
    self.session.streaming_slice = true;
    defer self.session.streaming_slice = false;
    const ended = try self.session.run(job.core, .cont);
    if (ended == .count) return null;
    return ended;
}

fn reverseSlice(self: *Transport, job: *Job) !?api.Ended {
    const rewind = self.session.smooth_rewind orelse return Error.NotReady;
    // The reverse clock runs on the wall time between slices; the
    // first slice of a job has none yet and takes one display frame.
    const dt: u64 = if (job.last_ns == 0) 16_666_666 else self.wall_ns -| job.last_ns;
    job.last_ns = self.wall_ns;
    const res = try rewind.tick(dt);
    if (res.status == .history_start) return api.Ended{ .stop = .history_start };
    return null;
}

fn redoWindow(self: *Transport, job: *const Job) !RedoOutcome {
    const w = self.session.window orelse return .fallthrough;
    if (w.cursor() >= w.count()) return .fallthrough;
    const budget = if (job.budget > 0) job.budget else 1000;
    const count = @min(w.count() - w.cursor(), budget);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const cur = w.cursor();
        if (!try w.redo()) break;
        switch (redoSlotHit(self, job.core, w, cur)) {
            .next => {},
            .abort => break,
            .ended => |ended| return .{ .ended = ended },
        }
    }
    return if (w.cursor() < w.count()) .more else .fallthrough;
}

fn redoSlotHit(self: *Transport, core: api.Core, w: anytype, cur: usize) SlotOutcome {
    const m = self.session.machine(core) catch return .abort;
    if (m.watches.len > 0) {
        const payload = w.trail.slotAt(cur);
        if (checkWatchHit(&m.watches, payload.byte_records)) |hit| {
            return .{ .ended = .{ .stop = .{ .watchpoint = hit } } };
        }
    }
    const pc = self.session.register(core, .pc) catch return .abort;
    if (m.breaks.hit(pc)) |hit| return .{ .ended = .{ .stop = .{ .breakpoint = hit } } };
    return .next;
}

pub fn clearForwardSpeed(self: *Transport, job: *const Job) void {
    if (job.kind != .play or job.dir != .fwd) return;
    const hook = self.session.speed orelse return;
    hook.setFn(hook.context, null) catch |err| {
        std.log.debug("transport: clear forward speed failed: {s}", .{@errorName(err)});
    };
}

const SpeedProbe = struct {
    calls: usize = 0,
    last: ?u64 = null,
    fail: bool = false,

    fn set(ctx: *anyopaque, milli: ?u64) anyerror!void {
        const self: *SpeedProbe = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.fail) return error.SpeedHookFailed;
        self.last = milli;
    }
};

test "play checkWatchHit skips parts/overflows and detects writes beyond 255 bytes" {
    var watches: watch_table.Table = .{};
    const wid = try watches.add(try watch_table.Watch.span(0x2200_0118, 4, .write));
    var big: [300]u8 = @splat(0xAA);
    const records = [_]window_trail.ByteSwapRecord{
        .{ .base = 0x2200_0118, .offset = 0, .data = big[0..4], .part = 1 },
        .{ .base = std.math.maxInt(u32) - 4, .offset = 8, .data = big[0..4], .part = null },
        .{ .base = 0x2200_0118, .offset = 0, .data = &.{}, .part = null },
        .{ .base = 0x2200_0000, .offset = 0, .data = &big, .part = null },
    };
    const hit = checkWatchHit(&watches, &records).?;
    try std.testing.expectEqual(wid, hit.id);
    try std.testing.expectEqual(@as(u32, 0x2200_00FF), hit.address);

    // Read-only watch must not fire on write swap records.
    try watches.remove(wid);
    _ = try watches.add(try watch_table.Watch.span(0x2200_0118, 4, .read));
    try std.testing.expect(checkWatchHit(&watches, &records) == null);
}

test "play queue validates speed/direction, rolls back budget on error, and clears speed" {
    var machine: stop_machine.Machine = .{};
    var probe: SpeedProbe = .{};
    var session: api.Session = .{
        .live = .{ .core = undefined, .machine = &machine, .budget = 1234 },
        .speed = .{ .context = @ptrCast(&probe), .setFn = SpeedProbe.set },
    };
    var transport: Transport = .{ .session = &session };

    try std.testing.expectError(Error.NotReady, queue(&transport, 1.0, .play, .back));
    try std.testing.expectError(Error.InvalidSpeed, queue(&transport, 0.0, .play, .fwd));
    try std.testing.expectEqual(@as(u64, 1234), session.live.budget);

    // Failing speed hook must roll back the session's prior run budget.
    probe.fail = true;
    try std.testing.expectError(error.SpeedHookFailed, queue(&transport, 1.0, .play, .fwd));
    try std.testing.expectEqual(@as(u64, 1234), session.live.budget);
    try std.testing.expect(transport.job == null);

    // Valid forward play caps slice_budget and clearForwardSpeed resets the hook.
    probe.fail = false;
    const ticket = try queue(&transport, 2.0, .play, .fwd);
    try std.testing.expectEqual(@as(Ticket, 1), ticket);
    try std.testing.expect(session.live.budget <= max_slice_budget);
    try std.testing.expectEqual(@as(?u64, 2000), probe.last);

    const job = transport.job.?;
    clearForwardSpeed(&transport, &job);
    try std.testing.expectEqual(@as(?u64, null), probe.last);
}
