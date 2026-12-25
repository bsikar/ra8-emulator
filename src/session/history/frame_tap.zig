//! The passive, change-triggered frame tap (milestone M7).
//!
//! Captures frames once per boundary after the board tick, never a grid edge,
//! never arms vsync, and never mutates guest-visible state. Change-triggered
//! by write observer hits on active fetching layer spans or GLCDC register writes.
//! Rate-capped to at most one copy per 1/60 s host time via injected clock.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const board_tap = @import("ra8_board").frame_tap;
const frame_cache = @import("frame_cache.zig");
const frame_queue = @import("frame_queue.zig");
const frame_types = @import("frame_types.zig");
const glcdc_mod = @import("ra8_chip").periph.glcdc;
const nav_index = @import("nav_index.zig");
const observer = @import("ra8_chip").core.cpu.memory.observer;
const scheduler = @import("ra8_chip").core.scheduler;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

pub const Position = frame_types.Position;
pub const Glcdc = glcdc_mod.Glcdc;

pub const Clock = struct {
    context: ?*const anyopaque = null,
    nowNsFn: ?*const fn (context: *const anyopaque) i96 = null,

    /// The host's real clock through `io`, which outlives the clock.
    pub fn fromIo(io: *const std.Io) Clock {
        return custom(io, ioNowNs);
    }

    fn ioNowNs(context: *const anyopaque) i96 {
        const io: *const std.Io = @ptrCast(@alignCast(context));
        return std.Io.Timestamp.now(io.*, .real).toNanoseconds();
    }

    pub fn custom(context: *const anyopaque, nowNsFn: *const fn (context: *const anyopaque) i96) Clock {
        return .{ .context = context, .nowNsFn = nowNsFn };
    }

    pub fn nowNs(self: Clock) i96 {
        const f = self.nowNsFn orelse return 0;
        const ctx = self.context orelse return 0;
        return f(ctx);
    }
};

pub const Span = struct {
    base: u32,
    size: u32,

    pub fn contains(self: Span, addr: u64, len: usize) bool {
        if (self.size == 0 or len == 0) return false;
        const start = @as(u64, self.base);
        const end = start + self.size;
        const write_end = std.math.add(u64, addr, len) catch std.math.maxInt(u64);
        return addr < end and write_end > start;
    }
};

pub const FrameTap = struct {
    allocator: std.mem.Allocator,
    board: *Board,
    queue: *frame_queue.Queue,
    clock: Clock,
    interval_ns: i96 = 16_666_667, // 1/60 s (60 Hz)
    last_host_ns: ?i96 = null,
    epoch: u64 = 0,

    last_glcdc_writes: u32 = 0,
    glcdc_dirty: bool = true,
    memory_dirty: bool = true,
    force_keyframe: bool = true,
    spans: [2]?Span = .{ null, null },

    grid: ?*const scheduler.State = null,
    branch: u32 = 0,

    attached_store: ?*Store = null,
    prev_observer: ?*const observer.Observer = null,
    tap_observer: observer.Observer = undefined,
    board_tap_hook: board_tap.Tap = undefined,
    armed: bool = false,
    captures_count: u64 = 0,
    keyframe_source: ?KeyframePredicate = null,
    nav: ?*nav_index.NavIndex = null,

    const KeyframePredicate = struct {
        context: *const anyopaque,
        checkFn: *const fn (context: *const anyopaque) bool,
    };

    const observer_vtable = observer.Observer.VTable{
        .bytes = onBytes,
        .barrier = onBarrier,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        board: *Board,
        queue: *frame_queue.Queue,
        clock: Clock,
    ) FrameTap {
        return .{
            .allocator = allocator,
            .board = board,
            .queue = queue,
            .clock = clock,
        };
    }

    pub fn deinit(self: *FrameTap) void {
        self.disarm();
    }

    pub fn bindCache(self: *FrameTap, cache: *const frame_cache.FrameCache) void {
        self.keyframe_source = .{
            .context = cache,
            .checkFn = checkCacheKeyframe,
        };
    }

    fn checkCacheKeyframe(context: *const anyopaque) bool {
        const cache: *const frame_cache.FrameCache = @ptrCast(@alignCast(context));
        return cache.wantsKeyframe();
    }

    pub fn bindNav(self: *FrameTap, nav: ?*nav_index.NavIndex) void {
        self.nav = nav;
    }

    pub fn arm(self: *FrameTap, io: std.Io, store: ?*Store) void {
        self.tap_observer = .{
            .ctx = self,
            .vtable = &observer_vtable,
        };
        if (store) |s| {
            self.attached_store = s;
            self.prev_observer = s.observer;
            s.observer = &self.tap_observer;
        }
        self.glcdc_dirty = true;
        self.memory_dirty = true;
        self.board_tap_hook = .{
            .io = io,
            .context = self,
            .captureFn = onBoundaryThunk,
            .interval_ns = 0,
        };
        self.board.addFrameTap(&self.board_tap_hook);
        self.armed = true;
    }

    pub fn disarm(self: *FrameTap) void {
        if (self.attached_store) |s| {
            if (s.observer == &self.tap_observer) {
                s.observer = self.prev_observer;
            }
            self.attached_store = null;
            self.prev_observer = null;
        }
        if (self.armed) {
            self.board.removeFrameTap(&self.board_tap_hook);
            self.armed = false;
        }
    }

    pub fn setPositionSource(self: *FrameTap, grid: ?*const scheduler.State, branch: u32) void {
        self.grid = grid;
        self.branch = branch;
    }

    fn forceKeyframe(self: *FrameTap) void {
        self.force_keyframe = true;
    }

    pub fn newSegment(self: *FrameTap) void {
        self.force_keyframe = true;
    }

    /// The active line changed: frames are stamped with the new line and
    /// start a new keyframe segment, since a delta never crosses lines.
    pub fn lineSwitched(context: *anyopaque, line: u32) void {
        const self: *FrameTap = @ptrCast(@alignCast(context));
        self.branch = line;
        self.newSegment();
    }

    fn onBoundaryThunk(context: *anyopaque, virtual_ns: u64) void {
        const self: *FrameTap = @ptrCast(@alignCast(context));
        self.onBoundary(virtual_ns);
    }

    pub fn onBoundary(self: *FrameTap, virtual_ns: u64) void {
        self.onBoundaryWithPosition(virtual_ns, null);
    }

    fn onBoundaryWithPosition(self: *FrameTap, virtual_ns: u64, maybe_pos: ?Position) void {
        const glcdc = &self.board.display;
        if (!self.isChanged(glcdc)) return;

        // Rate cap in host time
        const now_host = self.clock.nowNs();
        if (self.interval_ns > 0) {
            if (self.last_host_ns) |last| {
                if (now_host - last < self.interval_ns) return;
            }
        }

        if (self.keyframe_source) |pred| {
            if (pred.checkFn(pred.context)) self.forceKeyframe();
        }

        self.capture(virtual_ns, glcdc, maybe_pos) catch return;
        self.last_host_ns = self.clock.nowNs();
        self.captures_count += 1;
    }

    fn isChanged(self: *const FrameTap, glcdc: *const Glcdc) bool {
        if (self.glcdc_dirty) return true;
        if (glcdc.writes != self.last_glcdc_writes) return true;
        return self.memory_dirty;
    }

    fn updateSpans(self: *FrameTap, glcdc: *const Glcdc) void {
        for (1..3) |layer| {
            if (glcdc.decode(@intCast(layer))) |fb| {
                self.spans[layer - 1] = .{
                    .base = fb.base,
                    .size = fb.height *| fb.stride,
                };
            } else {
                self.spans[layer - 1] = null;
            }
        }
    }

    fn capture(self: *FrameTap, virtual_ns: u64, glcdc: *const Glcdc, explicit_pos: ?Position) !void {
        const source = glcdc.compositeInputs() orelse return;
        const memory = glcdc.memory orelse return;

        const width_u16 = std.math.cast(u16, source.width) orelse return error.FrameTooLarge;
        const height_u16 = std.math.cast(u16, source.height) orelse return error.FrameTooLarge;
        const plane_count = @min(source.count, source.planes.len);
        const total_bytes = try checkedPlaneBytes(source.planes[0..plane_count]);

        var layer_bytes: ?[]u8 = null;
        if (total_bytes > 0) {
            const buf = try self.allocator.alloc(u8, total_bytes);
            errdefer self.allocator.free(buf);
            var offset: usize = 0;
            for (source.planes[0..plane_count]) |plane| {
                const len = @as(usize, plane.shape.height) * plane.shape.stride;
                try memory.read(plane.shape.base, buf[offset .. offset + len]);
                offset += len;
            }
            layer_bytes = buf;
        }

        const pos = explicit_pos orelse if (self.grid) |g| blk: {
            var p = g.at;
            p.branch = self.branch;
            break :blk p;
        } else Position{
            .branch = self.branch,
            .r = 0,
            .phase = .board,
            .o = 0,
            .gap = .retired,
        };

        const is_key = self.force_keyframe or (self.captures_count == 0);
        const task = frame_queue.Task{
            .kind = if (is_key) .keyframe else .delta,
            .position = pos,
            .virtual_ns = virtual_ns,
            .width = width_u16,
            .height = height_u16,
            .epoch = self.epoch,
            .glcdc = glcdc.*,
            .source = source,
            .powered = self.board.display.domain.powered(),
            .layer_bytes = layer_bytes,
            .bytes_cost = total_bytes,
        };

        try self.queue.push(task);
        if (self.nav) |nav| tagCapturedFrame(nav, pos, virtual_ns);
        self.force_keyframe = false;
        self.glcdc_dirty = false;
        self.memory_dirty = false;
        self.last_glcdc_writes = glcdc.writes;
        self.updateSpans(glcdc);
    }

    fn tagCapturedFrame(nav: *nav_index.NavIndex, pos: Position, virtual_ns: u64) void {
        _ = nav.addFrameIfNotBehind(pos, virtual_ns) catch return;
        if (nav.getBookmark("first_frame") == null) {
            nav.setBookmark("first_frame", pos) catch return;
            _ = nav.addMarkerArrival("first_frame", null, pos) catch return;
        }
    }

    fn onBytes(ctx: *anyopaque, write: observer.Write) void {
        const self: *FrameTap = @ptrCast(@alignCast(ctx));
        if (self.prev_observer) |prev| prev.bytes(write);

        if (self.memory_dirty) return;
        const target = @as(u64, write.base) + write.offset;
        for (self.spans) |maybe_span| {
            if (maybe_span) |span| {
                if (span.contains(target, write.pre.len)) {
                    self.memory_dirty = true;
                    return;
                }
            }
        }
    }

    fn onBarrier(ctx: *anyopaque, event: observer.Barrier) void {
        const self: *FrameTap = @ptrCast(@alignCast(ctx));
        if (self.prev_observer) |prev| prev.barrier(event);
        self.memory_dirty = true;
    }
};

fn checkedPlaneBytes(planes: anytype) error{FrameTooLarge}!usize {
    var total: usize = 0;
    for (planes) |plane| {
        const len = std.math.mul(usize, @as(usize, plane.shape.height), plane.shape.stride) catch
            return error.FrameTooLarge;
        total = std.math.add(usize, total, len) catch return error.FrameTooLarge;
    }
    return total;
}

const TestClock = struct {
    now: i96 = 0,

    fn clock(self: *const TestClock) Clock {
        return Clock.custom(self, readNow);
    }

    fn readNow(ctx: *const anyopaque) i96 {
        const self: *const TestClock = @ptrCast(@alignCast(ctx));
        return self.now;
    }
};

const TestPrevObserver = struct {
    bytes_seen: u32 = 0,
    barriers_seen: u32 = 0,

    const vt: observer.Observer.VTable = .{
        .bytes = onBytes,
        .barrier = onBarrier,
    };

    fn asObserver(self: *TestPrevObserver) observer.Observer {
        return .{ .ctx = self, .vtable = &vt };
    }

    fn onBytes(ctx: *anyopaque, _: observer.Write) void {
        const self: *TestPrevObserver = @ptrCast(@alignCast(ctx));
        self.bytes_seen += 1;
    }

    fn onBarrier(ctx: *anyopaque, _: observer.Barrier) void {
        const self: *TestPrevObserver = @ptrCast(@alignCast(ctx));
        self.barriers_seen += 1;
    }
};

test "Clock handles null context safely and Span.contains avoids u64 overflow" {
    const empty_clk: Clock = .{};
    try std.testing.expectEqual(@as(i96, 0), empty_clk.nowNs());

    const null_ctx_clk: Clock = .{ .context = null, .nowNsFn = TestClock.readNow };
    try std.testing.expectEqual(@as(i96, 0), null_ctx_clk.nowNs());

    var tc: TestClock = .{ .now = 123_456 };
    try std.testing.expectEqual(@as(i96, 123_456), tc.clock().nowNs());

    const span: Span = .{ .base = 0x2000_0000, .size = 0x100 };
    try std.testing.expect(!span.contains(0x2000_0000, 0));
    try std.testing.expect(!((Span{ .base = 0x2000_0000, .size = 0 }).contains(0x2000_0000, 4)));
    try std.testing.expect(span.contains(0x1FFF_FFFC, 8));
    try std.testing.expect(!span.contains(0x1FFF_FFFC, 4));
    try std.testing.expect(span.contains(0x2000_00FC, 4));
    try std.testing.expect(!span.contains(0x2000_0100, 4));
    try std.testing.expect(!span.contains(std.math.maxInt(u64), 16));
}

test "FrameTap disarms safely when never armed, chains observers, and tracks dirty writes" {
    const alloc = std.testing.allocator;
    var board = Board.init(alloc);
    defer board.deinit();
    var queue = frame_queue.Queue.init(std.testing.io, alloc, 64 * 1024);
    defer queue.deinit();
    var tc: TestClock = .{};

    // Disarm/deinit without ever arming must not touch uninitialized board_tap_hook.
    var unarmed = FrameTap.init(alloc, &board, &queue, tc.clock());
    unarmed.deinit();

    var store: Store = .{};
    var prev_state: TestPrevObserver = .{};
    const prev_obs = prev_state.asObserver();
    store.observer = &prev_obs;

    var tap = FrameTap.init(alloc, &board, &queue, tc.clock());
    tap.arm(std.testing.io, &store);
    try std.testing.expect(tap.armed);
    try std.testing.expect(store.observer == &tap.tap_observer);

    tap.memory_dirty = false;
    tap.spans[0] = .{ .base = 0x2200_0000, .size = 0x40 };
    const pre_buf = [_]u8{ 1, 2, 3, 4 };
    // Write outside span leaves memory_dirty false and forwards to prev_observer.
    tap.tap_observer.bytes(.{ .base = 0x2200_1000, .offset = 0, .initiator = .cpu0, .pre = &pre_buf });
    try std.testing.expect(!tap.memory_dirty);
    try std.testing.expectEqual(@as(u32, 1), prev_state.bytes_seen);

    // Write inside span marks memory_dirty true.
    tap.tap_observer.bytes(.{ .base = 0x2200_0000, .offset = 8, .initiator = .cpu0, .pre = &pre_buf });
    try std.testing.expect(tap.memory_dirty);
    try std.testing.expectEqual(@as(u32, 2), prev_state.bytes_seen);

    tap.memory_dirty = false;
    tap.tap_observer.barrier(.wipe);
    try std.testing.expect(tap.memory_dirty);
    try std.testing.expectEqual(@as(u32, 1), prev_state.barriers_seen);

    tap.force_keyframe = false;
    FrameTap.lineSwitched(&tap, 7);
    try std.testing.expectEqual(@as(u32, 7), tap.branch);
    try std.testing.expect(tap.force_keyframe);

    tap.disarm();
    try std.testing.expect(!tap.armed);
    try std.testing.expect(store.observer == &prev_obs);
    tap.deinit();
}

test "FrameTap rate-limits boundaries and detects GLCDC write counter changes" {
    const alloc = std.testing.allocator;
    var board = Board.init(alloc);
    defer board.deinit();
    board.domains = .init(&board.protection);
    board.display = Glcdc.init(&board.domains.graphics);
    var queue = frame_queue.Queue.init(std.testing.io, alloc, 64 * 1024);
    defer queue.deinit();
    var tc: TestClock = .{ .now = 100_000_000 };

    var tap = FrameTap.init(alloc, &board, &queue, tc.clock());
    defer tap.deinit();
    tap.interval_ns = 16_666_667;
    tap.glcdc_dirty = false;
    tap.memory_dirty = false;
    tap.last_glcdc_writes = board.display.writes;
    try std.testing.expect(!tap.isChanged(&board.display));

    // Bumping GLCDC write counter marks tap changed.
    board.display.writes += 1;
    try std.testing.expect(tap.isChanged(&board.display));

    // Boundary within interval_ns is rate-limited (no capture attempted).
    tap.last_host_ns = 95_000_000;
    tap.onBoundary(1_000);
    try std.testing.expectEqual(@as(u64, 0), tap.captures_count);

    // Past interval_ns, onBoundary runs capture (returns early cleanly with no composite inputs).
    tc.now = 120_000_000;
    tap.onBoundary(2_000);
    try std.testing.expectEqual(@as(u64, 1), tap.captures_count);
    try std.testing.expectEqual(@as(?i96, 120_000_000), tap.last_host_ns);
}
