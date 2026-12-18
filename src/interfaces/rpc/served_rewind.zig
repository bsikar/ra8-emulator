//! The served session's smooth-rewind sources: the frame cache and the
//! frame index the lookups read, the pinned checkpoint pictures read back
//! through the history bridge, the panel scan that decodes a segment, and
//! the restore of the nearest checkpoint a decode and a pause start from.
const std = @import("std");

const nav_handlers = @import("session/nav_handlers.zig");
const ra8_chip = @import("ra8_chip");
const rewind_feed = @import("session/rewind_feed.zig");
const session = @import("ra8_session");

const harness = session.harness;
const history_bridge = @import("history_bridge.zig");
const nav_hooks = @import("session/nav_hooks.zig");
const prefetch_pool = @import("prefetch_pool.zig");
const served_setup = @import("served_setup.zig");
const viewport_wire = @import("session/rewind_viewport_wire.zig");

const Position = session.history_position.Position;

pub fn attach(self: *served_setup.Served, rewind: *session.smooth_rewind.SmoothRewindEngine) void {
    if (self.frames) |frames| rewind.decoder.bindCache(&frames.cache);
    if (self.nav) |nav| rewind.decoder.bindNav(nav);
    self.context.nav.status = .{ .context = self, .readFn = &readStatus };
    self.context.nav.warm_coverage = .{
        .context = self,
        .spansFn = &readWarmSpans,
        .checkpointFlagsFn = &readCheckpointFlags,
    };
    rewind.attachRestoreHook(.{ .context = self, .restoreFn = &restoreNearest });
    const state_file: *harness.files.StateFile = @ptrCast(@alignCast(self.owner.stateFiles().context));
    rewind.attachSources(.{
        .context = self,
        .refreshFn = &refresh,
        .objectFn = &object,
    }, session.harness_picture.source(state_file.files));
}

/// The pipeline's byte accounting: what the cache holds in RAM and on disk,
/// what the compositor's queue holds, and how many frames it keeps.
fn readStatus(context: *anyopaque) nav_hooks.FrameStatus {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    const frames = self.frames orelse return .{};
    return .{
        .ram_bytes = frames.cache.ramBytes(),
        .disk_bytes = frames.cache.diskBytes(),
        .queue_bytes = frames.queue.bytesUsed(),
        .frames = frames.cache.count(),
    };
}

fn readWarmSpans(context: *anyopaque, branch: u32, out: []nav_hooks.WarmCoverage.Span) usize {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    var written: usize = 0;
    if (self.bridge) |*bridge| {
        var scrub_buf: [64]session.history_scrub_cache.WarmSpan = undefined;
        const n = bridge.warmSpans(branch, &scrub_buf);
        for (scrub_buf[0..n]) |s| {
            if (written >= out.len) break;
            out[written] = .{
                .kind = @backingInt(viewport_wire.WarmSpanKind.scrub_delta),
                .delta_count = s.delta_count,
                .checkpoint_id = s.checkpoint_id,
                .start_r = s.start_r,
                .end_r = s.end_r,
            };
            written += 1;
        }
    }
    if (self.frames) |frames| {
        var frame_buf: [128]session.history_frame_cache.WarmSpan = undefined;
        const n = frames.cache.warmSpans(branch, &frame_buf);
        for (frame_buf[0..n]) |s| {
            if (written >= out.len) break;
            const kind: viewport_wire.WarmSpanKind = if (s.hot) .frame_hot else .frame_disk;
            out[written] = .{
                .kind = @backingInt(kind),
                .delta_count = 0,
                .checkpoint_id = 0,
                .start_r = s.start_r,
                .end_r = s.end_r,
            };
            written += 1;
        }
    }
    return written;
}

fn readCheckpointFlags(context: *anyopaque, digest: [16]u8) u8 {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    var flags: u8 = 0;
    if (self.bridge) |*bridge| {
        if (bridge.hasCachedObject(digest)) flags |= viewport_wire.cp_flag_cached;
    }
    if (self.prefetch) |wired| {
        if (wired.pool.hasReady(prefetch_pool.ObjectId{ .bytes = digest })) {
            flags |= viewport_wire.cp_flag_prefetched;
        }
    }
    return flags;
}

fn bridgeOf(self: *served_setup.Served) !*history_bridge.Bridge {
    return if (self.bridge) |*b| b else error.NoHistory;
}

/// Puts the machine at the newest checkpoint at or before `target`.
fn restoreNearest(context: *anyopaque, target: Position) anyerror!void {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    const plane = self.owner.transport();
    const bridge = plane.history orelse return error.NoHistory;
    const facts = try bridge.facts(bridge.context);
    const live = self.owner.session();
    var best: ?@TypeOf(facts.checkpoints[0]) = null;
    for (facts.checkpoints) |c| {
        const behind = live.comparePositions(c.position, target) catch continue;
        if (behind == .gt) continue;
        if (best) |held| {
            const newer = live.comparePositions(c.position, held.position) catch continue;
            if (newer != .gt) continue;
        }
        best = c;
    }
    const chosen = best orelse return error.NoRestorePoint;
    try plane.restoreBase(
        .{ .checkpoint = .{ .id = chosen.id, .object = chosen.object, .position = chosen.position } },
    );
}

/// Reads the committed log's picture records into the index.
fn refresh(context: *anyopaque, index: *session.history_checkpoint_picture.Index) anyerror!void {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    const plane = self.owner.transport();
    const bridge = plane.history orelse return error.NoHistory;
    try index.addFromLog(try bridge.logBytes.?(bridge.context));
}

fn object(context: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]u8 {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    return history_bridge.Bridge.objectBytes(try bridgeOf(self), allocator, name);
}

const setup = served_setup;
const glcdc = ra8_chip.periph.glcdc;
const tcon = ra8_chip.periph.glcdc.tcon;
const glcdc_sys = ra8_chip.periph.glcdc.sys;
const pdctr = ra8_chip.periph.pdctr;
const prcr = ra8_chip.periph.prcr;
const display = session.display;
const transport = session.transport;

const image = "tests/fixtures/fpu/fp_basic.elf";

const FakeWall = struct {
    now_ns: u64 = 0,
    fn now(context: *anyopaque) u64 {
        const self: *FakeWall = @ptrCast(@alignCast(context));
        self.now_ns += 16_666_666;
        return self.now_ns;
    }
    fn wall(self: *FakeWall) transport.Wall {
        return .{ .context = self, .nowFn = now };
    }
};

fn showColor(board: anytype, color: u32) void {
    board.protection.write(prcr.win_base, 2, prcr.unlockWord(pdctr.guard));
    board.domains.graphics.write(pdctr.Domain.graphics.base(), 1, 0);
    board.display.write(glcdc.win_base + tcon.off.sthb1, 4, 2);
    board.display.write(glcdc.win_base + tcon.off.stvb1, 4, 1);
    board.display.write(glcdc.win_base + glcdc.off.bg_en, 4, glcdc.field.bg_en);
    board.display.write(glcdc.win_base + glcdc_sys.off.panel_clk, 4, glcdc_sys.clock.enable);
    board.display.write(glcdc.win_base + glcdc.off.bg_bgc, 4, color);
}

fn settle(io: std.Io, served: *setup.Served, want: usize) !void {
    var tries: usize = 0;
    while (served.frameCache().?.count() < want and tries < 2000) : (tries += 1) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "held reverse play shows rewound frames and a pause lands on the shown one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var served: setup.Served = undefined;
    try served.open(gpa, io, image, null, .{ .root = root, .checkpoint_every = 1, .frame_hz = 0 });
    defer served.deinit();
    const live_session = served.owner.session();
    const board = served.owner.board();

    showColor(board, 0xFF11_2233);
    _ = try live_session.run(.cpu0, .run);
    try settle(io, &served, 1);
    board.display.write(glcdc.win_base + glcdc.off.bg_bgc, 4, 0xFFAA_BBCC);
    _ = try live_session.run(.cpu0, .cont);
    try settle(io, &served, 2);
    const end_ns = try live_session.now();
    try std.testing.expect(end_ns > 0);

    const rewind = live_session.smooth_rewind.?;
    const t = served.owner.transport();
    var wall = FakeWall{};
    _ = try t.command(.{ .play = .{ .dir = .back, .speed = 0.02 } });
    // The pinned pictures were read from the log when the rewind started.
    try std.testing.expect(rewind.picture_index.entries.items.len > 0);
    try std.testing.expect(t.busy() == null);

    var shades: std.ArrayList(u8) = .empty;
    defer shades.deinit(gpa);
    var last: ?u8 = null;
    for (0..400) |_| {
        const pumped = try t.pump(wall.wall(), wall.now_ns + 20_000_000);
        if (rewind.current_frame) |shown| {
            if (last == null or last.? != shown.pixels[0]) {
                last = shown.pixels[0];
                try shades.append(gpa, shown.pixels[0]);
            }
        }
        if (pumped.finished != null) break;
    }
    // The newest frame first, then an older one as the cursor went back.
    try std.testing.expect(shades.items.len >= 2);
    try std.testing.expectEqual(display.grayscale(0xFFAA_BBCC), shades.items[0]);
    try std.testing.expectEqual(display.grayscale(0xFF11_2233), shades.items[shades.items.len - 1]);

    // The accounting a status request reads.
    var status_ctx = served.context;
    const status = nav_handlers.frameStatus(&status_ctx, .{ .core = .cpu0 });
    try std.testing.expect(status.ok.frames >= 2);
    try std.testing.expect(status.ok.ram_bytes > 0);
}

test "a pause during reverse play puts the machine at the shown frame" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var served: setup.Served = undefined;
    try served.open(gpa, io, image, null, .{ .root = root, .checkpoint_every = 1, .frame_hz = 0 });
    defer served.deinit();
    const live_session = served.owner.session();
    showColor(served.owner.board(), 0xFF11_2233);
    _ = try live_session.run(.cpu0, .run);
    try settle(io, &served, 1);
    _ = try live_session.run(.cpu0, .cont);

    const rewind = live_session.smooth_rewind.?;
    const t = served.owner.transport();
    var wall = FakeWall{};
    _ = try t.command(.{ .play = .{ .dir = .back, .speed = 0.02 } });
    _ = try t.pump(wall.wall(), wall.now_ns + 20_000_000);
    const shown = rewind.current_frame orelse return error.NoFrameShown;
    _ = try t.command(.pause);
    const at = live_session.currentPosition();
    try std.testing.expect(!rewind.isBusy());
    try std.testing.expect((try live_session.comparePositions(at, shown.position)) != .lt);
}

const Capture = struct {
    rects: usize = 0,
    shade: ?u8 = null,

    pub fn emit(self: *Capture, comptime T: type, topic: u16, event: T, tx: []u8) !void {
        _ = topic;
        _ = tx;
        self.rects += 1;
        if (self.shade == null and event.pixels.len > 0) self.shade = event.pixels[0];
    }
};

test "the rewind frame reaches lcd_dirty subscribers and an emptied cache is decoded silently" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var served: setup.Served = undefined;
    try served.open(gpa, io, image, null, .{ .root = root, .checkpoint_every = 1, .frame_hz = 0 });
    defer served.deinit();
    const live_session = served.owner.session();
    showColor(served.owner.board(), 0xFF11_2233);
    _ = try live_session.run(.cpu0, .run);
    try settle(io, &served, 1);
    _ = try live_session.run(.cpu0, .cont);
    // Only the pinned pictures survive: every lookup misses the cache.
    _ = served.frameCache().?.relieve();

    const rewind = live_session.smooth_rewind.?;
    const t = served.owner.transport();
    var wall = FakeWall{};
    _ = try t.command(.{ .play = .{ .dir = .back, .speed = 0.001 } });
    for (0..40) |_| {
        _ = try t.pump(wall.wall(), wall.now_ns + 20_000_000);
    }
    try std.testing.expect(rewind.decoded_segments > 0);

    served.context.topics[0] |= 1 << 3; // lcd_dirty
    var capture = Capture{};
    var tx: [16]u8 = undefined;
    try rewind_feed.pump(&served.context, &capture, &tx);
    try std.testing.expect(capture.rects > 0);
    try std.testing.expectEqual(display.grayscale(0xFF11_2233), capture.shade.?);
}
