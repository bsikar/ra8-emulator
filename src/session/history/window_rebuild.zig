//! Building a reverse window by one replay (section 2.5).
//!
//! The first reverse step in an interval with no window restores the
//! nearest checkpoint at or before the interval, replays to the window's
//! start without recording, plants the hot checkpoint there, and replays
//! on to the cursor while recording every slot. The replay is the
//! binding's: its restore readies the recorded interventions and its step
//! runs with the session replaying, so nothing new is recorded and the
//! interventions are re-applied where they were made.
//!
//! The job is sliced so the transport can surface "rebuilding" with its
//! progress and own its cancel; `run` drives it to the end synchronously,
//! the v1 behaviour. A cancel drops the half-built window; putting the
//! machine back at the origin is the caller's, as for any replay job.
const std = @import("std");

const chip = @import("ra8_chip");
const engine = @import("window_engine.zig");
const port_mod = @import("window_port.zig");
const record = @import("window_record.zig");
const trail_mod = @import("trail.zig");

const ReverseWindow = engine.ReverseWindow;
const Position = engine.Position;
const Core = engine.Core;

/// Where the replay starts.
pub const Base = union(enum) {
    /// The live state is the base.
    current,
    /// A whole save stream (a checkpoint's object); the job copies it.
    bytes: []const u8,
};

pub const Plan = struct {
    base: Base = .current,
    /// The core whose turn each recorded step runs on.
    core: Core = .cpu0,
    /// Where the window starts; null starts it at the base.
    start: ?Position = null,
    /// The window's end: the cursor the reverse step backs off from.
    end: Position,
};

pub const Phase = enum { restore, seek, record };

pub const Progress = struct {
    phase: Phase,
    reached: ?Position,
    target: Position,
    /// Slots replayed so far, recorded or not.
    slots: u64,
};

pub const Job = struct {
    base: ?[]u8,
    core: Core,
    start: ?Position,
    target: Position,
    phase: Phase = .restore,
    reached: ?Position = null,
    slots: u64 = 0,

    pub fn progress(self: *const Job) Progress {
        return .{ .phase = self.phase, .reached = self.reached, .target = self.target, .slots = self.slots };
    }
};

/// Drops any window and queues a rebuild by `plan`.
pub fn begin(w: *ReverseWindow, plan: Plan) !void {
    const copy: ?[]u8 = switch (plan.base) {
        .current => null,
        .bytes => |bytes| try w.allocator.dupe(u8, bytes),
    };
    w.drop();
    w.rebuild = .{ .base = copy, .core = plan.core, .start = plan.start, .target = plan.end };
}

/// Advances the rebuild by at most `max_slots` replayed slots. True once
/// the window is built; an error drops the half-built window.
pub fn slice(w: *ReverseWindow, max_slots: usize) !bool {
    const job = if (w.rebuild) |*held| held else return engine.Error.NoWindow;
    errdefer w.drop();
    switch (job.phase) {
        .restore => {
            if (job.base) |bytes| try w.port.restoreFull(bytes);
            job.phase = .seek;
            job.reached = w.port.position();
            return false;
        },
        .seek => return seek(w, job, max_slots),
        .record => {
            var n: usize = 0;
            while (n < max_slots) : (n += 1) {
                const at = w.port.position();
                job.reached = at;
                if (try order(at, job.target) != .lt) return finish(w);
                try record.recordSlot(w, slotCore(w, job, at));
                if (try order(w.port.position(), at) != .gt) return engine.Error.NoProgress;
                job.slots +|= 1;
            }
            return false;
        },
    }
}

/// Runs a rebuild to its end: the synchronous v1 rebuild.
pub fn run(w: *ReverseWindow, plan: Plan) !void {
    try begin(w, plan);
    while (!try slice(w, std.math.maxInt(usize))) {}
}

/// Abandons a rebuild and the half-built window.
pub fn cancel(w: *ReverseWindow) void {
    w.drop();
}

fn slotCore(w: *ReverseWindow, job: *const Job, at: Position) Core {
    return if (at.phase == .cpu1) .cpu1 else if (w.port.cpu(.cpu1) != null) .cpu0 else job.core;
}

fn seek(w: *ReverseWindow, job: *Job, max_slots: usize) !bool {
    var n: usize = 0;
    while (n < max_slots) : (n += 1) {
        const at = w.port.position();
        job.reached = at;
        const until = job.start orelse at;
        if (try order(at, until) != .lt or try order(at, job.target) != .lt) {
            try w.plant();
            job.phase = .record;
            return false;
        }
        const mark = w.recording.record_count;
        const was_armed = w.recording.attached;
        if (was_armed) w.recording.disarm();
        defer if (was_armed) w.recording.arm();
        try w.port.step(slotCore(w, job, at));
        record.discardFrom(w.recording, mark);
        if (try order(w.port.position(), at) != .gt) return engine.Error.NoProgress;
        job.slots +|= 1;
    }
    return false;
}

fn finish(w: *ReverseWindow) bool {
    const job = w.rebuild.?;
    if (job.base) |bytes| w.allocator.free(bytes);
    w.rebuild = null;
    return true;
}

fn order(a: Position, b: Position) !std.math.Order {
    return Position.order(a, b) orelse engine.Error.OtherLine;
}

const FakePort = struct {
    pos: Position = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
    cpu0: chip.core.cpu.cpu.Cpu = .{ .bus = undefined },
    stall: bool = false,
    fail_restore: bool = false,
    restored: usize = 0,

    const vtable: port_mod.Port.VTable = .{
        .position = position,
        .line = getLine,
        .cpu = cpu,
        .step = step,
        .saveFull = saveFull,
        .restoreFull = restoreFull,
        .saveSide = saveSide,
        .loadSide = loadSide,
    };

    fn port(self: *FakePort) port_mod.Port {
        return .{ .context = @ptrCast(self), .vtable = &vtable };
    }
    fn position(ctx: *anyopaque) Position {
        return @as(*FakePort, @ptrCast(@alignCast(ctx))).pos;
    }
    fn getLine(ctx: *anyopaque) u32 {
        return @as(*FakePort, @ptrCast(@alignCast(ctx))).pos.branch;
    }
    fn cpu(ctx: *anyopaque, core: Core) ?*chip.core.cpu.cpu.Cpu {
        const self: *FakePort = @ptrCast(@alignCast(ctx));
        return if (core == .cpu0) &self.cpu0 else null;
    }
    fn step(ctx: *anyopaque, _: Core) anyerror!void {
        const self: *FakePort = @ptrCast(@alignCast(ctx));
        if (!self.stall) self.pos.r += 1;
    }
    fn saveFull(_: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        try writer.writeAll("full");
    }
    fn restoreFull(ctx: *anyopaque, _: []const u8) anyerror!void {
        const self: *FakePort = @ptrCast(@alignCast(ctx));
        if (self.fail_restore) return error.RestoreFailed;
        self.restored += 1;
        self.pos.r = 0;
    }
    fn saveSide(_: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        try writer.writeAll("side");
    }
    fn loadSide(_: *anyopaque, _: []const u8, _: bool) anyerror!void {}
};

fn posAt(branch: u32, r: u64) Position {
    return .{ .branch = branch, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

test "window_rebuild runs restore, seek, and record slices to completion with progress" {
    var store: chip.core.cpu.memory.store.Store = .{};
    var slot_zero: u64 = 0;
    var rec: trail_mod.Recording = .{
        .allocator = std.testing.allocator,
        .store = &store,
        .slots = .{ &slot_zero, &slot_zero },
    };
    rec.arm();
    defer rec.disarm();
    var fp: FakePort = .{ .pos = posAt(0, 9) };
    var w = ReverseWindow.init(std.testing.allocator, fp.port(), &rec, &store, 4096);
    defer w.deinit();

    try std.testing.expectError(engine.Error.NoWindow, slice(&w, 4));
    try begin(&w, .{ .base = .{ .bytes = "snap" }, .start = posAt(0, 2), .end = posAt(0, 5) });
    try std.testing.expectEqual(Phase.restore, w.rebuild.?.progress().phase);
    try std.testing.expect(!try slice(&w, 1));
    try std.testing.expectEqual(@as(usize, 1), fp.restored);
    try std.testing.expectEqual(Phase.seek, w.rebuild.?.progress().phase);

    // Seek to round 2 and plant.
    while (w.rebuild.?.phase == .seek) {
        try std.testing.expect(!try slice(&w, 2));
    }
    try std.testing.expectEqual(@as(u64, 2), w.planted_at.?.r);

    // Record rounds 2..5 and finish cleanly.
    var done = false;
    while (!done) {
        done = try slice(&w, 2);
    }
    try std.testing.expect(w.rebuild == null);
    try std.testing.expectEqual(@as(usize, 3), w.count());
}

test "window_rebuild drops cleanly on cancel, stall, cross-line target, and restore error" {
    var store: chip.core.cpu.memory.store.Store = .{};
    var slot_zero: u64 = 0;
    var rec: trail_mod.Recording = .{
        .allocator = std.testing.allocator,
        .store = &store,
        .slots = .{ &slot_zero, &slot_zero },
    };
    var fp: FakePort = .{};
    var w = ReverseWindow.init(std.testing.allocator, fp.port(), &rec, &store, 4096);
    defer w.deinit();

    try begin(&w, .{ .base = .{ .bytes = "drop-me" }, .end = posAt(0, 3) });
    cancel(&w);
    try std.testing.expect(w.rebuild == null);

    fp.fail_restore = true;
    try std.testing.expectError(error.RestoreFailed, run(&w, .{ .base = .{ .bytes = "bad" }, .end = posAt(0, 2) }));
    try std.testing.expect(w.rebuild == null);

    fp.fail_restore = false;
    fp.stall = true;
    try std.testing.expectError(
        engine.Error.NoProgress,
        run(&w, .{ .base = .current, .start = posAt(0, 2), .end = posAt(0, 4) }),
    );
    try std.testing.expect(w.rebuild == null);

    fp.stall = false;
    try std.testing.expectError(engine.Error.OtherLine, run(&w, .{ .base = .current, .end = posAt(1, 2) }));
    try std.testing.expect(w.rebuild == null);
}
