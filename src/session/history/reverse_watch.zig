//! Reverse watch: the latest write to a watched range before the cursor,
//! found by replaying checkpoint intervals backward.
//!
//! The search is a pure session-layer engine over a narrow port. The port
//! knows how to restore a checkpoint and replay forward to a position with
//! a write observer armed on the range, reporting every write in execution
//! order, whoever drove it: either core, a board-phase initiator or an
//! untimed writer. The engine owns the interval order and the choice of
//! the latest hit.
//!
//! Watch semantics: every reported write is a hit, including one that
//! stores the bytes already there. Only a query that asks for value
//! changes drops unchanged writes, and only that query may skip an
//! interval in which none of the watched pages was written at all, as the
//! checkpoint engine recorded it (value_bisect.zig).
//!
//! The intervals run [C_k, end) newest first, where end is the cursor for
//! the newest and the next checkpoint for the others. A hit lies strictly
//! before its interval's end. With no hit anywhere the search ends at the
//! start of the line: the oldest checkpoint on the line is its base.
const std = @import("std");

const bisect = @import("value_bisect.zig");
const dirty_pages = @import("dirty_pages.zig");
const Initiator = @import("ra8_chip").core.cpu.memory.initiator.Initiator;
const position_mod = @import("position.zig");
const test_ra8_chip = @import("ra8_chip");
const touched_pages = @import("touched_pages.zig");
const trail = @import("trail.zig");

pub const Position = position_mod.Position;
pub const PageKey = bisect.PageKey;

pub const Error = error{ Cancelled, ReplayFailed, OutOfMemory };

/// The guest address range being watched.
pub const Range = struct {
    address: u32,
    size: u32,

    pub fn overlaps(self: Range, address: u32, len: u32) bool {
        if (self.size == 0 or len == 0) return false;
        const from: u64 = self.address;
        const to = from + self.size;
        const start: u64 = address;
        return start < to and start + len > from;
    }
};

/// One write the replay observed.
pub const Write = struct {
    /// Where the write lands: a core write sits in its slot's retire gap.
    position: Position,
    address: u32,
    len: u32,
    initiator: Initiator,
    source: trail.Source,
    /// Whether the bytes differ from what was there before.
    changed: bool,
};

/// The latest write, which is where reverse-continue stops.
pub const Hit = Write;

/// A checkpoint on some line. `touched` is the engine's record of the
/// pages written since the previous capture, that is, across the interval
/// that ends here. Without one that interval is replayed, never skipped.
pub const Checkpoint = struct {
    position: Position,
    id: u32,
    object: [16]u8 = @splat(0),
    touched: ?*const bisect.Touched = null,
};

/// What a replay reports into. The port calls `report` for each write it
/// sees on the armed range, in execution order.
pub const Sink = struct {
    range: Range,
    start: Position,
    until: Position,
    value_change_only: bool,
    best: ?Hit = null,
    /// Writes the port reported that were outside the range, the interval
    /// or the line.
    ignored: u32 = 0,
    port: ?Port = null,

    pub fn order(self: Sink, a: Position, b: Position) !std.math.Order {
        if (self.port) |p| return p.order(a, b);
        return position_mod.compare(a, b);
    }

    pub fn report(self: *Sink, write: Write) void {
        if (!self.range.overlaps(write.address, write.len)) return self.drop();
        if (self.value_change_only and !write.changed) return;
        const before_end = self.order(write.position, self.until) catch return self.drop();
        const after_start = self.order(write.position, self.start) catch return self.drop();
        if (before_end != .lt or after_start == .lt) return self.drop();
        // Execution order is position order; an equal position (two writes
        // in one slot) goes to the later one.
        if (self.best) |held| {
            const ord = self.order(write.position, held.position) catch return self.drop();
            if (ord == .lt) return;
        }
        self.best = write;
    }

    fn drop(self: *Sink) void {
        self.ignored += 1;
    }
};

/// The two things the engine needs from the machine, and nothing else.
pub const Port = struct {
    context: *anyopaque,
    /// Restores `base`, runs forward with a write observer armed on
    /// `range`, and stops before `until`, reporting into `sink`. Replay is
    /// silent: it drives no host output.
    replay: *const fn (context: *anyopaque, base: Checkpoint, until: Position, range: Range, sink: *Sink) Error!void,
    /// Polled between intervals; true cancels the search.
    cancelled: ?*const fn (context: *anyopaque) bool = null,
    /// Line-aware position comparator across fork lines.
    compare: ?*const fn (context: *anyopaque, a: Position, b: Position) anyerror!std.math.Order = null,
    compare_context: ?*anyopaque = null,

    pub fn order(self: Port, a: Position, b: Position) !std.math.Order {
        if (self.compare) |cmp| {
            return cmp(self.compare_context orelse self.context, a, b);
        }
        return position_mod.compare(a, b);
    }
};

pub const Query = struct {
    range: Range,
    /// The cursor. The result is strictly before it.
    from: Position,
    /// Only writes that change the bytes count, and an interval in which
    /// the watched pages were never written may be skipped.
    value_change_only: bool = false,
    /// The pages covering `range`, resolved by the caller. Empty means no
    /// interval can be skipped.
    pages: []const PageKey = &.{},
    /// The pages written from the newest checkpoint before the cursor up
    /// to the cursor, as the live write tracker holds them; its `since`
    /// must be that checkpoint's id. Null means that interval is replayed.
    cursor_touched: ?*const bisect.Touched = null,
};

pub const Outcome = union(enum) {
    hit: Hit,
    /// No write anywhere back to the start of the line.
    history_start,
    /// No checkpoint before the cursor on its line: there is no base to
    /// replay from yet (the reverse window's undo base is still to land).
    no_base,
};

pub const Result = struct {
    outcome: Outcome,
    replayed: u32 = 0,
    skipped: u32 = 0,
};

/// Searches backward from `query.from` over the line's checkpoints, any
/// order. Checkpoints on another line are not candidates.
pub fn search(
    allocator: std.mem.Allocator,
    port: Port,
    query: Query,
    checkpoints: []const Checkpoint,
) Error!Result {
    const line = try lineCheckpoints(allocator, query.from, checkpoints, port);
    defer allocator.free(line);
    if (line.len == 0) return .{ .outcome = .no_base };

    var result: Result = .{ .outcome = .history_start };
    for (line, 0..) |base, i| {
        if (port.cancelled) |poll| if (poll(port.context)) return Error.Cancelled;
        const end_cp: ?Checkpoint = if (i == 0) null else line[i - 1];
        const until = if (end_cp) |cp| cp.position else query.from;
        if (canSkip(query, base, end_cp)) {
            result.skipped += 1;
            continue;
        }
        var sink: Sink = .{
            .range = query.range,
            .start = base.position,
            .until = until,
            .value_change_only = query.value_change_only,
            .port = port,
        };
        try port.replay(port.context, base, until, query.range, &sink);
        result.replayed += 1;
        if (sink.best) |hit| {
            result.outcome = .{ .hit = hit };
            return result;
        }
    }
    return result;
}

const LineSorter = struct {
    port: Port,

    fn newer(self: @This(), a: Checkpoint, b: Checkpoint) bool {
        const order = self.port.order(a.position, b.position) catch return false;
        return order == .gt;
    }
};

/// The checkpoints strictly before the cursor on its line, newest first.
fn lineCheckpoints(allocator: std.mem.Allocator, from: Position, all: []const Checkpoint, port: Port) ![]Checkpoint {
    var list: std.ArrayList(Checkpoint) = .empty;
    errdefer list.deinit(allocator);
    for (all) |cp| {
        const order = port.order(cp.position, from) catch continue;
        if (order == .lt) try list.append(allocator, cp);
    }
    std.mem.sort(Checkpoint, list.items, LineSorter{ .port = port }, LineSorter.newer);
    return list.toOwnedSlice(allocator);
}

/// Whether the interval [base, end) wrote none of the watched pages.
/// `end_cp` null means the interval ends at the cursor.
fn canSkip(query: Query, base: Checkpoint, end_cp: ?Checkpoint) bool {
    if (!query.value_change_only) return false;
    const record = if (end_cp) |cp| cp.touched else query.cursor_touched;
    return bisect.untouched(record, base.id, query.pages);
}

const test_self = @This();

const rw = test_self;
const test_Position = test_ra8_chip.core.scheduler.Position;
const test_Initiator = test_ra8_chip.core.cpu.memory.initiator.Initiator;

fn test_at(r: u64, phase: test_ra8_chip.core.scheduler.position.Phase, o: u32) test_Position {
    return .{ .r = r, .phase = phase, .o = o, .gap = .retired };
}

const test_watched: rw.Range = .{ .address = 0x2000_0100, .size = 4 };

fn test_write(position: test_Position, initiator: test_Initiator, changed: bool) rw.Write {
    const source: trail.Source = switch (initiator) {
        .cpu0 => .{ .core = .{ .core = .cpu0, .slots = position.o } },
        .cpu1 => .{ .core = .{ .core = .cpu1, .slots = position.o } },
        else => .{ .board = initiator },
    };
    return .{
        .position = position,
        .address = test_watched.address,
        .len = 4,
        .initiator = initiator,
        .source = source,
        .changed = changed,
    };
}

/// A scripted machine: every write it will ever perform, in execution
/// order, and the page bytes the cursor state holds.
const Machine = struct {
    writes: []const rw.Write,
    replays: u32 = 0,
    cancel_after: ?u32 = null,

    fn port(self: *Machine) rw.Port {
        return .{ .context = self, .replay = replay, .cancelled = cancelled };
    }

    fn replay(
        ctx: *anyopaque,
        base: rw.Checkpoint,
        until: test_Position,
        range: rw.Range,
        sink: *rw.Sink,
    ) rw.Error!void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        self.replays += 1;
        _ = until;
        // A faithful port runs from the base; the scripted one reports
        // every write at or after the base, even past the interval's end,
        // and leaves the engine to bound them.
        for (self.writes) |w| {
            const order = test_Position.order(w.position, base.position) orelse continue;
            if (order == .lt) continue;
            if (range.overlaps(w.address, w.len)) sink.report(w);
        }
    }

    fn cancelled(ctx: *anyopaque) bool {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        return if (self.cancel_after) |n| self.replays >= n else false;
    }
};

fn cps(comptime rounds: []const u64) [rounds.len]rw.Checkpoint {
    var out: [rounds.len]rw.Checkpoint = undefined;
    for (rounds, 0..) |r, i| {
        out[i] = .{ .position = .{ .r = r }, .id = @intCast(i) };
    }
    return out;
}

test "finds the last write before the cursor, not a later one or the first" {
    const writes = [_]rw.Write{
        test_write(test_at(22, .cpu0, 3), .cpu0, true),
        test_write(test_at(23, .cpu0, 5), .cpu0, true),
        test_write(test_at(24, .cpu0, 9), .cpu0, true),
        // At and past the cursor: not before it.
        test_write(test_at(25, .cpu0, 0), .cpu0, true),
        test_write(test_at(26, .cpu0, 2), .cpu0, true),
    };
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 10, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expectEqual(@as(u64, 24), res.outcome.hit.position.r);
    try std.testing.expectEqual(@as(u32, 9), res.outcome.hit.position.o);
    try std.testing.expectEqual(@as(u32, 1), res.replayed);
}

test "a write exactly at the cursor is not a hit" {
    const writes = [_]rw.Write{test_write(test_at(25, .cpu0, 0), .cpu0, true)};
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expect(res.outcome == .history_start);
}

test "the other core's write later in a round wins over the first core's" {
    const writes = [_]rw.Write{
        test_write(test_at(24, .cpu0, 4), .cpu0, true),
        test_write(test_at(24, .cpu1, 2), .cpu1, true),
    };
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    const hit = res.outcome.hit;
    try std.testing.expectEqual(test_Initiator.cpu1, hit.initiator);
    try std.testing.expectEqual(trail.Core.cpu1, hit.source.core.core);
    try std.testing.expectEqual(@as(u32, 2), hit.position.o);
}

test "a board initiator's write lands after both cores in its round" {
    const writes = [_]rw.Write{
        test_write(test_at(24, .cpu0, 4), .cpu0, true),
        test_write(test_at(24, .cpu1, 6), .cpu1, true),
        test_write(test_at(24, .board, 1), .dmac, true),
    };
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    const hit = res.outcome.hit;
    try std.testing.expectEqual(test_Initiator.dmac, hit.initiator);
    try std.testing.expectEqual(test_Initiator.dmac, hit.source.board);
}

test "two writes in one slot report the later one" {
    const writes = [_]rw.Write{
        test_write(test_at(24, .cpu0, 4), .cpu0, true),
        test_write(test_at(24, .cpu0, 4), .cpu0, false),
    };
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{0});
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expect(!res.outcome.hit.changed);
}

test "no write at all runs every interval and ends at the start of the line" {
    var m: Machine = .{ .writes = &.{} };
    const list = cps(&.{ 0, 10, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expect(res.outcome == .history_start);
    try std.testing.expectEqual(@as(u32, 3), res.replayed);
    try std.testing.expectEqual(@as(u32, 0), res.skipped);
}

test "a write to a different range is never a hit" {
    var other = test_write(test_at(24, .cpu0, 4), .cpu0, true);
    other.address = test_watched.address + 0x100;
    const writes = [_]rw.Write{other};
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{0});
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expect(res.outcome == .history_start);
}

test "a write that straddles the range edge is a hit" {
    var edge = test_write(test_at(24, .cpu0, 4), .cpu0, true);
    edge.address = test_watched.address - 2;
    edge.len = 4;
    const writes = [_]rw.Write{edge};
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{0});
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expect(res.outcome == .hit);
}

test "a search crosses checkpoint boundaries back to the interval that wrote" {
    const writes = [_]rw.Write{
        test_write(test_at(3, .cpu0, 7), .cpu0, true),
        test_write(test_at(12, .cpu1, 1), .cpu1, true),
    };
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 10, 20, 30 });
    // From round 35: intervals [30,35) [20,30) [10,20) each replay empty,
    // then [10,20) holds the round-12 write.
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 35 } }, &list);
    try std.testing.expectEqual(@as(u64, 12), res.outcome.hit.position.r);
    try std.testing.expectEqual(@as(u32, 3), res.replayed);
    // The older write is reachable once the newer one is behind the cursor.
    const res2 = try rw.search(
        std.testing.allocator,
        m.port(),
        .{ .range = test_watched, .from = .{ .r = 12 } },
        &list,
    );
    try std.testing.expectEqual(@as(u64, 3), res2.outcome.hit.position.r);
}

test "an interval's write after its end belongs to the next interval" {
    // The write at round 21 is after checkpoint 20 but the cursor is 25:
    // the newest interval [20,25) owns it, and [10,20) never sees it.
    const writes = [_]rw.Write{test_write(test_at(21, .cpu0, 1), .cpu0, true)};
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 10, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expectEqual(@as(u32, 1), res.replayed);
    try std.testing.expectEqual(@as(u64, 21), res.outcome.hit.position.r);
}

test "an unchanged write is a watch hit, and not a value change" {
    const writes = [_]rw.Write{
        test_write(test_at(5, .cpu0, 2), .cpu0, true),
        test_write(test_at(24, .cpu0, 4), .cpu0, false),
    };
    var m: Machine = .{ .writes = &writes };
    const list = cps(&.{ 0, 10, 20 });
    const watch = try rw.search(
        std.testing.allocator,
        m.port(),
        .{ .range = test_watched, .from = .{ .r = 25 } },
        &list,
    );
    try std.testing.expectEqual(@as(u64, 24), watch.outcome.hit.position.r);
    try std.testing.expect(!watch.outcome.hit.changed);

    m.replays = 0;
    const change = try rw.search(std.testing.allocator, m.port(), .{
        .range = test_watched,
        .from = .{ .r = 25 },
        .value_change_only = true,
    }, &list);
    try std.testing.expectEqual(@as(u64, 5), change.outcome.hit.position.r);
}

const key: rw.PageKey = .{ .space = .cpu0_sram, .page_index = 0 };
const test_Touched = touched_pages.Touched;

/// A record of the pages written across one interval: the watched page
/// when `wrote`, some other page otherwise.
fn test_record(since: u32, wrote: bool) !test_Touched {
    var dirty = try dirty_pages.DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();
    dirty.markDirty(.cpu0_sram, if (wrote) 0 else 7);
    return test_Touched.fromDirty(std.testing.allocator, since, &dirty);
}

test "value bisection skips untouched intervals and replays the one written" {
    // Checkpoints 0,10,20,30 are ids 0..3. The page is written only in
    // [10,20), recorded on checkpoint 2 (since 1).
    var t1 = try test_record(0, false);
    defer t1.deinit();
    var t2 = try test_record(1, true);
    defer t2.deinit();
    var t3 = try test_record(2, false);
    defer t3.deinit();
    var cursor = try test_record(3, false);
    defer cursor.deinit();
    var list = cps(&.{ 0, 10, 20, 30 });
    list[1].touched = &t1;
    list[2].touched = &t2;
    list[3].touched = &t3;

    const writes = [_]rw.Write{test_write(test_at(14, .cpu0, 3), .cpu0, true)};
    var m: Machine = .{ .writes = &writes };
    const res = try rw.search(std.testing.allocator, m.port(), .{
        .range = test_watched,
        .from = .{ .r = 35 },
        .value_change_only = true,
        .pages = &.{key},
        .cursor_touched = &cursor,
    }, &list);
    try std.testing.expectEqual(@as(u64, 14), res.outcome.hit.position.r);
    // [30,35) and [20,30) were never written: skipped, not replayed.
    try std.testing.expectEqual(@as(u32, 2), res.skipped);
    try std.testing.expectEqual(@as(u32, 1), m.replays);
}

test "a change and change-back inside one interval is found" {
    // The page holds the same bytes at both ends of [10,20) (A to B to A),
    // so equal contents would skip it; the write record marks it touched,
    // and the change-back write is the last change.
    var t2 = try test_record(1, true);
    defer t2.deinit();
    var list = cps(&.{ 0, 10, 20 });
    list[2].touched = &t2;
    const writes = [_]rw.Write{
        test_write(test_at(12, .cpu0, 2), .cpu0, true), // A to B
        test_write(test_at(16, .cpu0, 5), .cpu0, true), // B back to A
    };
    var m: Machine = .{ .writes = &writes };
    var cursor = try test_record(2, false);
    defer cursor.deinit();
    const res = try rw.search(std.testing.allocator, m.port(), .{
        .range = test_watched,
        .from = .{ .r = 25 },
        .value_change_only = true,
        .pages = &.{key},
        .cursor_touched = &cursor,
    }, &list);
    try std.testing.expectEqual(@as(u64, 16), res.outcome.hit.position.r);
    try std.testing.expectEqual(@as(u32, 1), res.skipped);
}

test "a plain watch never skips an interval, whatever the record says" {
    var t1 = try test_record(0, false);
    defer t1.deinit();
    var cursor = try test_record(1, false);
    defer cursor.deinit();
    var list = cps(&.{ 0, 20 });
    list[1].touched = &t1;
    // An unchanged write inside an interval the record calls untouched.
    const writes = [_]rw.Write{test_write(test_at(5, .cpu0, 2), .cpu0, false)};
    var m: Machine = .{ .writes = &writes };
    const res = try rw.search(std.testing.allocator, m.port(), .{
        .range = test_watched,
        .from = .{ .r = 25 },
        .pages = &.{key},
        .cursor_touched = &cursor,
    }, &list);
    try std.testing.expectEqual(@as(u32, 0), res.skipped);
    try std.testing.expectEqual(@as(u64, 5), res.outcome.hit.position.r);
}

test "a missing dirty record replays the interval" {
    var m: Machine = .{ .writes = &.{} };
    const list = cps(&.{ 0, 20 });
    const res = try rw.search(std.testing.allocator, m.port(), .{
        .range = test_watched,
        .from = .{ .r = 25 },
        .value_change_only = true,
        .pages = &.{key},
    }, &list);
    try std.testing.expectEqual(@as(u32, 0), res.skipped);
    try std.testing.expectEqual(@as(u32, 2), res.replayed);
}

test "a record that starts at another checkpoint replays the interval" {
    // A checkpoint between was thinned: the record on the round-20
    // checkpoint says since 1, but its base is checkpoint 0.
    var t = try test_record(1, false);
    defer t.deinit();
    var list = cps(&.{ 0, 20 });
    list[1].id = 2;
    list[1].touched = &t;
    var m: Machine = .{ .writes = &.{} };
    const res = try rw.search(std.testing.allocator, m.port(), .{
        .range = test_watched,
        .from = .{ .r = 25 },
        .value_change_only = true,
        .pages = &.{key},
    }, &list);
    try std.testing.expectEqual(@as(u32, 0), res.skipped);
}

test "no checkpoint before the cursor is no base" {
    var m: Machine = .{ .writes = &.{} };
    const list = cps(&.{ 30, 40 });
    const res = try rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list);
    try std.testing.expect(res.outcome == .no_base);
    try std.testing.expectEqual(@as(u32, 0), m.replays);
}

test "checkpoints on another line are not candidates" {
    var other: [1]rw.Checkpoint = .{.{ .position = .{ .branch = 7, .r = 10 }, .id = 9 }};
    var m: Machine = .{ .writes = &.{} };
    const res = try rw.search(
        std.testing.allocator,
        m.port(),
        .{ .range = test_watched, .from = .{ .r = 25 } },
        &other,
    );
    try std.testing.expect(res.outcome == .no_base);
}

test "cancel between intervals stops the search" {
    var m: Machine = .{ .writes = &.{}, .cancel_after = 1 };
    const list = cps(&.{ 0, 10, 20 });
    try std.testing.expectError(
        rw.Error.Cancelled,
        rw.search(std.testing.allocator, m.port(), .{ .range = test_watched, .from = .{ .r = 25 } }, &list),
    );
    try std.testing.expectEqual(@as(u32, 1), m.replays);
}

test "Range.overlaps rejects zero-length writes and empty ranges" {
    try std.testing.expect(!test_watched.overlaps(test_watched.address + 2, 0));
    const empty: rw.Range = .{ .address = test_watched.address + 2, .size = 0 };
    try std.testing.expect(!empty.overlaps(test_watched.address, 4));
}
