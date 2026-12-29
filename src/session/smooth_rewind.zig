//! Smooth rewind engine and Pause exactness coordinator (Slice 22.3).
//! Integrates reverse clock frame playback with exact machine position
//! materialization on Pause (via reverse window or checkpoint replay).
const std = @import("std");

const api = @import("api.zig");
const break_table = @import("breaks/table.zig");
const checkpoint_picture = @import("history/checkpoint_picture.zig");
const frame_decoder = @import("history/frame_decoder.zig");
const position_mod = @import("history/position.zig");
const rewind_segment = @import("rewind_segment.zig");
const run_slice = @import("run_slice.zig");
const stop_machine = @import("stop_machine.zig");
const watch_table = @import("watch/table.zig");
const window_engine = @import("history/window_engine.zig");

pub const Position = position_mod.Position;
pub const FrameDecoder = frame_decoder.FrameDecoder;
pub const DecodedFrame = frame_decoder.DecodedFrame;
const TickResult = frame_decoder.TickResult;
pub const Status = frame_decoder.Status;
pub const ReverseWindow = window_engine.ReverseWindow;
/// Where a scan of the panel as the machine stands comes from.
pub const ScanSource = checkpoint_picture.Source;

/// The history's pinned pictures, as the application serves them: a refresh
/// that reads the committed log's picture records into the index, and the
/// object space's bytes by name.
const PictureSources = struct {
    context: *anyopaque,
    refreshFn: *const fn (context: *anyopaque, index: *checkpoint_picture.Index) anyerror!void,
    objectFn: *const fn (context: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]u8,
};

pub const State = enum {
    stopped,
    playing_backward,
    paused,
};

/// Custom restore handler for checkpoint replay when outside reverse window.
const CheckpointRestoreHook = struct {
    context: *anyopaque,
    restoreFn: *const fn (context: *anyopaque, target: Position) anyerror!void,

    pub fn restore(self: CheckpointRestoreHook, target: Position) anyerror!void {
        return self.restoreFn(self.context, target);
    }
};

pub const SmoothRewindEngine = struct {
    allocator: std.mem.Allocator,
    session: *api.Session,
    decoder: FrameDecoder,
    reverse_window: ?*ReverseWindow = null,
    restore_hook: ?CheckpointRestoreHook = null,
    current_frame: ?DecodedFrame = null,
    status: State = .stopped,
    scan: ?ScanSource = null,
    picture_index: checkpoint_picture.Index,
    picture_sources: ?PictureSources = null,
    /// Segments decoded silently, and windows they filled, for the status.
    decoded_segments: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, session: *api.Session) SmoothRewindEngine {
        return .{
            .allocator = allocator,
            .session = session,
            .decoder = FrameDecoder.init(allocator),
            .picture_index = checkpoint_picture.Index.init(allocator),
        };
    }

    pub fn deinit(self: *SmoothRewindEngine) void {
        if (self.current_frame) |*f| f.deinit(self.allocator);
        self.current_frame = null;
        self.decoder.deinit();
        self.picture_index.deinit();
    }

    pub fn attachWindow(self: *SmoothRewindEngine, win: ?*ReverseWindow) void {
        self.reverse_window = win;
    }

    /// Binds the pictures the history pinned, the scan that decodes a
    /// segment's windows, and the frame cache and index the lookups read.
    pub fn attachSources(self: *SmoothRewindEngine, pictures: ?PictureSources, scan: ?ScanSource) void {
        self.picture_sources = pictures;
        self.scan = scan;
        if (pictures) |p| {
            self.decoder.bindPictures(&self.picture_index, .{ .context = p.context, .getFn = p.objectFn });
        } else self.decoder.bindPictures(null, null);
    }

    pub fn attachRestoreHook(self: *SmoothRewindEngine, hook: ?CheckpointRestoreHook) void {
        self.restore_hook = hook;
    }

    pub fn isBusy(self: *const SmoothRewindEngine) bool {
        return self.status == .playing_backward;
    }

    /// Starts backward playback at the requested speed factor.
    pub fn start(self: *SmoothRewindEngine, speed: f64) !void {
        const cur_ns = if (self.decoder.cursor_ns > 0)
            self.decoder.cursor_ns
        else if (self.session.now()) |now_val|
            now_val
        else |_|
            0;
        self.decoder.temp_checkpoints.clear();
        if (self.picture_sources) |p| p.refreshFn(p.context, &self.picture_index) catch |err| {
            std.log.warn("smooth_rewind: picture index refresh failed: {s}", .{@errorName(err)});
        };
        self.decoder.setCursorNs(cur_ns);
        self.decoder.setSpeed(speed);
        // Prime the current frame at the start cursor before transitioning to playing.
        if (try self.decoder.lookupFrame(cur_ns)) |frame| {
            if (self.current_frame) |*f| f.deinit(self.allocator);
            self.current_frame = frame;
        }
        self.status = .playing_backward;
    }

    pub fn setSpeed(self: *SmoothRewindEngine, speed: f64) void {
        self.decoder.setSpeed(speed);
    }

    pub fn setMaxSpeed(self: *SmoothRewindEngine) void {
        self.decoder.setMaxSpeed();
    }

    /// Advances the reverse clock and updates the displayed frame.
    pub fn tick(self: *SmoothRewindEngine, dt_wall_ns: u64) !TickResult {
        if (self.status != .playing_backward) {
            return .{
                .cursor_ns = self.decoder.cursor_ns,
                .frame = self.current_frame,
                .status = .ok,
                .mode = self.decoder.mode,
            };
        }

        const advance_res = self.decoder.advanceClock(dt_wall_ns);

        // Reuse current frame if still valid for the updated cursor
        if (self.current_frame) |cur| {
            const mode_match = (self.decoder.mode == .smooth) or (cur.source == .checkpoint_picture);
            if (self.decoder.cursor_ns >= cur.virtual_ns and advance_res == .ok and mode_match) {
                return .{
                    .cursor_ns = self.decoder.cursor_ns,
                    .frame = self.current_frame,
                    .status = .ok,
                    .mode = self.decoder.mode,
                };
            }
        }

        const maybe_frame = try self.present();
        if (maybe_frame) |frame| {
            if (self.current_frame) |*f| f.deinit(self.allocator);
            self.current_frame = frame;
        }

        if (advance_res == .history_start) {
            self.status = .paused;
        }

        return .{
            .cursor_ns = self.decoder.cursor_ns,
            .frame = self.current_frame,
            .status = advance_res,
            .mode = self.decoder.mode,
        };
    }

    /// The frame the cursor shows. In smooth mode a cursor the cache and the
    /// windows already decoded cannot answer within one window of the
    /// frame is decoded silently from the nearest restore point; the lag
    /// the shown frame has behind the cursor, past a window's width, feeds
    /// the hysteresis that moves between smooth and keyframes-only.
    fn present(self: *SmoothRewindEngine) !?DecodedFrame {
        const cursor = self.decoder.cursor_ns;
        const window: u64 = frame_decoder.bucketWidthNs(self.decoder.speed);
        var found = try self.decoder.lookupFrame(cursor);
        if (self.decoder.mode == .smooth and self.stale(found, cursor, window)) {
            const filled = rewind_segment.decode(self, cursor) catch 0;
            if (filled > 0) {
                self.decoded_segments +|= 1;
                if (found) |*old| old.deinit(self.allocator);
                found = try self.decoder.lookupFrame(cursor);
            }
        }
        const max_i64: u64 = std.math.maxInt(i64);
        const win_i64: i64 = @intCast(@min(window, max_i64));
        const age: i64 = if (found) |f| @intCast(@min(cursor -| f.virtual_ns, max_i64)) else win_i64;
        _ = self.decoder.updateHysteresis(age -| win_i64);
        return found;
    }

    fn stale(self: *const SmoothRewindEngine, found: ?DecodedFrame, cursor: u64, window: u64) bool {
        _ = self;
        const frame = found orelse return true;
        return frame.source == .checkpoint_picture and cursor -| frame.virtual_ns > window;
    }

    /// Exact position materialization on Pause.
    pub fn pause(self: *SmoothRewindEngine) !void {
        if (self.status != .playing_backward) {
            self.status = .paused;
            return;
        }

        const shown = self.current_frame orelse {
            self.status = .paused;
            return;
        };

        const target_pos = shown.position;
        try self.materialize(target_pos);
        self.status = .paused;
    }

    /// Materializes exact machine state at `target_pos`.
    /// 1. Uses ReverseWindow if it covers the position.
    /// 2. Otherwise restores nearest checkpoint and replays forward.
    fn materialize(self: *SmoothRewindEngine, target_pos: Position) !void {
        if (self.reverse_window) |win| {
            if (win.covers(target_pos)) {
                if (try self.walkWindowTo(win, target_pos)) {
                    return;
                }
            }
        }

        // Outside reverse window: checkpoint restore + silent forward replay.
        if (self.restore_hook) |hook| {
            try hook.restore(target_pos);
        }

        try self.replayForwardTo(target_pos);
    }

    fn walkWindowTo(self: *SmoothRewindEngine, win: *ReverseWindow, target_pos: Position) !bool {
        _ = self;
        if (win.end()) |end_pos| {
            if (std.meta.eql(end_pos, target_pos)) {
                try win.walkTo(win.count());
                return true;
            }
        }
        for (0..win.count()) |i| {
            const slot = win.slotAt(i);
            if (std.meta.eql(slot.pre, target_pos)) {
                try win.walkTo(i);
                return true;
            }
            if (std.meta.eql(slot.post, target_pos)) {
                try win.walkTo(i + 1);
                return true;
            }
        }
        return false;
    }

    fn replayForwardTo(self: *SmoothRewindEngine, target_pos: Position) !void {
        const was_replaying = self.session.replaying;
        self.session.setReplaying(true);
        defer self.session.setReplaying(was_replaying);

        const initial_ord = self.session.comparePositions(self.session.currentPosition(), target_pos) catch return;
        if (initial_ord != .lt) return;

        var disarmed = DisarmedPoints.disarm(self.session);
        defer disarmed.restore(self.session);

        var round_stop: RoundStop = .{ .session = self.session, .target_r = target_pos.r };
        const prev_cp_stop = if (self.session.live.checkpoints) |cp| cp.stop else null;
        defer if (self.session.live.checkpoints) |cp| {
            cp.stop = prev_cp_stop;
        };

        while (true) {
            const cur = self.session.currentPosition();
            const ord = self.session.comparePositions(cur, target_pos) catch break;
            if (ord != .lt) break;
            const ended = try self.stepToward(cur, target_pos, &round_stop);
            if (!replayMayContinue(ended)) break;
            if (std.meta.eql(self.session.currentPosition(), cur)) break;
        }
    }

    fn stepToward(self: *SmoothRewindEngine, cur: Position, target: Position, round_stop: *RoundStop) !api.Ended {
        const sess = self.session;
        if (cur.r < target.r) {
            if (sess.live.checkpoints) |cp| {
                cp.stop = .{ .context = round_stop, .roundFn = RoundStop.check };
                return sess.run(sess.currentCore(), .cont);
            }
            return run_slice.stepReplaySlot(sess);
        }
        if (cur.r != target.r or cur.phase != target.phase or target.o <= cur.o) {
            return run_slice.stepReplaySlot(sess);
        }
        if (target.phase == .cpu1) return run_slice.stepReplaySlot(sess);
        const dist = target.o - cur.o;
        if (target.gap == .polled and dist == 1) return sess.run(.cpu0, .step);
        const budget: u64 = if (target.gap == .polled) dist - 1 else dist;
        const prior_budget = sess.live.budget;
        try sess.setRunBudget(.cpu0, budget);
        defer sess.setRunBudget(.cpu0, prior_budget) catch {};
        return sess.run(.cpu0, .cont);
    }
};

const RoundStop = struct {
    session: *api.Session,
    target_r: u64,
    fn check(ctx: *anyopaque, pos: Position) void {
        const self: *const RoundStop = @ptrCast(@alignCast(ctx));
        if (pos.r >= self.target_r) self.session.live.machine.requestHalt();
    }
};

fn replayMayContinue(ended: api.Ended) bool {
    return switch (ended) {
        .count => true,
        .stop => |s| s == .stepped or s == .halt_requested,
        .core => false,
    };
}

const DisarmedPoints = struct {
    breaks: [2][break_table.limits.capacity]bool = @splat(@splat(false)),
    watches: [2][watch_table.limits.capacity]bool = @splat(@splat(false)),
    blen: [2]usize = .{ 0, 0 },
    wlen: [2]usize = .{ 0, 0 },

    fn disarm(sess: *api.Session) DisarmedPoints {
        var out: DisarmedPoints = .{};
        for ([_]api.Core{ .cpu0, .cpu1 }, 0..) |c, idx| {
            if (!sess.hasCore(c)) continue;
            const m = sess.machine(c) catch continue;
            out.blen[idx] = m.breaks.len;
            for (m.breaks.slots[0..m.breaks.len], 0..) |*slot, i| {
                out.breaks[idx][i] = slot.enabled;
                slot.enabled = false;
            }
            out.wlen[idx] = m.watches.len;
            for (m.watches.slots[0..m.watches.len], 0..) |*slot, i| {
                out.watches[idx][i] = slot.enabled;
                slot.enabled = false;
            }
        }
        return out;
    }

    fn restore(self: *const DisarmedPoints, sess: *api.Session) void {
        for ([_]api.Core{ .cpu0, .cpu1 }, 0..) |c, idx| {
            if (!sess.hasCore(c)) continue;
            const m = sess.machine(c) catch continue;
            for (m.breaks.slots[0..@min(self.blen[idx], m.breaks.len)], 0..) |*slot, i| slot.enabled = self.breaks[idx][i];
            for (m.watches.slots[0..@min(self.wlen[idx], m.watches.len)], 0..) |*slot, i| slot.enabled = self.watches[idx][i];
        }
    }
};

pub fn attachSmoothRewind(session: *api.Session, engine: *SmoothRewindEngine) void {
    session.smooth_rewind = engine;
}

pub fn startSmoothRewind(session: *api.Session, speed: f64) anyerror!void {
    const engine = session.smooth_rewind orelse return error.NoRewindEngine;
    try engine.start(speed);
}

pub fn tickSmoothRewind(session: *api.Session, dt_wall_ns: u64) anyerror!TickResult {
    const engine = session.smooth_rewind orelse return error.NoRewindEngine;
    return engine.tick(dt_wall_ns);
}

pub fn pauseSmoothRewind(session: *api.Session) anyerror!void {
    const engine = session.smooth_rewind orelse return error.NoRewindEngine;
    try engine.pause();
}

pub fn currentRewindFrame(session: *const api.Session) ?DecodedFrame {
    const engine = session.smooth_rewind orelse return null;
    return engine.current_frame;
}

pub fn setRewindSpeed(session: *api.Session, speed: f64) anyerror!void {
    const engine = session.smooth_rewind orelse return error.NoRewindEngine;
    engine.setSpeed(speed);
}

test "session wrapper helpers reject detached sessions and delegate once attached" {
    const alloc = std.testing.allocator;
    var sess: api.Session = .{ .live = undefined };

    try std.testing.expectError(error.NoRewindEngine, startSmoothRewind(&sess, 1.0));
    try std.testing.expectError(error.NoRewindEngine, tickSmoothRewind(&sess, 100));
    try std.testing.expectError(error.NoRewindEngine, pauseSmoothRewind(&sess));
    try std.testing.expectError(error.NoRewindEngine, setRewindSpeed(&sess, 2.0));
    try std.testing.expectEqual(@as(?DecodedFrame, null), currentRewindFrame(&sess));

    var engine = SmoothRewindEngine.init(alloc, &sess);
    defer engine.deinit();
    attachSmoothRewind(&sess, &engine);

    try setRewindSpeed(&sess, 4.0);
    try std.testing.expectEqual(@as(f64, 4.0), engine.decoder.speed);
    const stopped_tick = try tickSmoothRewind(&sess, 100);
    try std.testing.expectEqual(Status.ok, stopped_tick.status);
    try pauseSmoothRewind(&sess);
    try std.testing.expectEqual(State.paused, engine.status);
}

test "SmoothRewindEngine start, tick to history_start, stale predicate, and pause without frame" {
    const alloc = std.testing.allocator;
    var sess: api.Session = .{ .live = undefined };
    var engine = SmoothRewindEngine.init(alloc, &sess);
    defer engine.deinit();

    try std.testing.expect(!engine.isBusy());
    engine.decoder.setCursorNs(5_000);
    try engine.start(1.0);
    try std.testing.expect(engine.isBusy());
    try std.testing.expectEqual(@as(u64, 5_000), engine.decoder.cursor_ns);

    // Advancing past cursor 0 hits history_start and pauses automatically.
    const res = try engine.tick(10_000);
    try std.testing.expectEqual(Status.history_start, res.status);
    try std.testing.expectEqual(State.paused, engine.status);
    try std.testing.expect(!engine.isBusy());

    // stale() returns true for null and stale checkpoint pictures, false for fresh frames.
    try std.testing.expect(engine.stale(null, 1000, 100));
    const fresh_frame: DecodedFrame = .{
        .position = .{ .branch = 0, .r = 1, .phase = .cpu0, .o = 0, .gap = .retired },
        .virtual_ns = 950,
        .width = 0,
        .height = 0,
        .pixels = &.{},
        .source = .checkpoint_picture,
    };
    try std.testing.expect(!engine.stale(fresh_frame, 1000, 100));
    const old_frame: DecodedFrame = .{
        .position = fresh_frame.position,
        .virtual_ns = 500,
        .width = 0,
        .height = 0,
        .pixels = &.{},
        .source = .checkpoint_picture,
    };
    try std.testing.expect(engine.stale(old_frame, 1000, 100));

    engine.setMaxSpeed();
    try std.testing.expect(engine.decoder.is_max);
    try std.testing.expect(engine.decoder.mode == .keyframes_only);
}

const TestRestoreHook = struct {
    calls: u32 = 0,
    last_pos: Position = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },

    fn asHook(self: *TestRestoreHook) CheckpointRestoreHook {
        return .{ .context = self, .restoreFn = restoreFn };
    }

    fn restoreFn(ctx: *anyopaque, target: Position) anyerror!void {
        const self: *TestRestoreHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_pos = target;
    }
};

test "SmoothRewindEngine pause invokes restore hook and preserves prior session.replaying flag" {
    const alloc = std.testing.allocator;
    var sess: api.Session = .{ .live = undefined };
    sess.live.index = 0;
    sess.setReplaying(true);

    var engine = SmoothRewindEngine.init(alloc, &sess);
    defer engine.deinit();
    var hook: TestRestoreHook = .{};
    engine.attachRestoreHook(hook.asHook());

    const target: Position = .{ .branch = 1, .r = 7, .phase = .cpu0, .o = 0, .gap = .retired };
    engine.status = .playing_backward;
    engine.current_frame = .{
        .position = target,
        .virtual_ns = 500,
        .width = 0,
        .height = 0,
        .pixels = &.{},
        .source = .checkpoint_picture,
    };

    try engine.pause();
    try std.testing.expectEqual(State.paused, engine.status);
    try std.testing.expectEqual(@as(u32, 1), hook.calls);
    try std.testing.expectEqual(target, hook.last_pos);
    // Prior session.replaying state must be preserved rather than cleared.
    try std.testing.expect(sess.replaying);
}

test "SmoothRewindEngine replayForwardTo lands precisely across user breakpoint and watchpoint" {
    const alloc = std.testing.allocator;
    const chip = @import("ra8_chip");
    const Cpu = chip.core.cpu.cpu.Cpu;
    const bus = chip.core.cpu.bus;
    const scheduler = chip.core.scheduler;
    const zig_session = @import("zig/session.zig");

    const MiniRam = struct {
        bytes: [64]u8 = @splat(0),
        fn init() @This() {
            var r: @This() = .{};
            // SP = 0x3C, Reset = 0x09; 0x08..0x18: 8x NOP (0xBF00)
            const vecs = [_]u8{ 0x3C, 0, 0, 0, 0x09, 0, 0, 0 };
            @memcpy(r.bytes[0..vecs.len], &vecs);
            var off: usize = 8;
            while (off < 40) : (off += 2) {
                r.bytes[off] = 0x00;
                r.bytes[off + 1] = 0xBF;
            }
            return r;
        }
        fn view(self: *@This()) bus.Bus {
            return .{ .ctx = self, .vtable = &.{ .read = readFn, .write = writeFn } };
        }
        fn readFn(ctx: *anyopaque, addr: u32, into: []u8) bus.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr + into.len > self.bytes.len) return error.Unmapped;
            @memcpy(into, self.bytes[addr..][0..into.len]);
        }
        fn writeFn(ctx: *anyopaque, addr: u32, bytes: []const u8) bus.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (addr + bytes.len > self.bytes.len) return error.Unmapped;
            @memcpy(self.bytes[addr..][0..bytes.len], bytes);
        }
    };

    var ram = MiniRam.init();
    var cpu: Cpu = .{ .bus = ram.view() };
    try cpu.reset(0);
    var machine: stop_machine.Machine = .{};
    var grid: scheduler.State = .{ .at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired } };
    const live: zig_session.ZigSession = .{
        .core = .{ .cpu = &cpu },
        .machine = &machine,
        .budget = 1000,
    };
    var sess: api.Session = .{ .live = live, .grid = &grid };
    // Arm a user breakpoint at 0x0C (after 2 NOPs) and a watchpoint; replay target is 5 NOPs (0x12).
    const bp_id = try sess.setBreakpoint(.cpu0, .{ .address = 0x0C });
    const wp_id = try sess.setWatchpoint(.cpu0, .{ .first = 0x20, .last = 0x23, .kind = .write });
    _ = bp_id;
    _ = wp_id;

    // Without grid boundary advancing `grid.at`, advance `grid.at.o` with a custom boundary or test
    // directly with a boundary-less session where retired tracks cpu.retired.
    // Use a minimal boundary so `grid.at.o` tracks retired instructions inside round 0.
    const StepBoundary = struct {
        grid_ptr: *scheduler.State,
        fn tick(ctx: *anyopaque, _: chip.core.cpu.memory.guest.Guest, insns: u32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.grid_ptr.at.o += insns;
        }
    };
    var sb: StepBoundary = .{ .grid_ptr = &grid };
    var dummy_store = try chip.core.cpu.memory.store.Store.init(null);
    defer dummy_store.deinit();
    sess.attachBoard(.cpu0, .{ .context = &sb, .tickFn = StepBoundary.tick }, .{ .store = &dummy_store });

    var engine = SmoothRewindEngine.init(alloc, &sess);
    defer engine.deinit();

    const target: Position = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 5, .gap = .retired };
    try engine.replayForwardTo(target);

    // Must land precisely at o = 5 (PC = 0x08 + 5*2 = 0x12), NOT stopped at 0x0C and NOT overshot to 1000.
    try std.testing.expectEqual(@as(u32, 5), grid.at.o);
    try std.testing.expectEqual(@as(u32, 0x12), try sess.register(.cpu0, .pc));
    try std.testing.expectEqual(@as(u64, 1000), sess.live.budget);
    // User breakpoint & watchpoint must be re-enabled and untouched.
    try std.testing.expect(machine.breaks.slots[0].enabled);
    try std.testing.expectEqual(@as(u32, 0), machine.breaks.slots[0].point.seen);
    try std.testing.expect(machine.watches.slots[0].enabled);
}
