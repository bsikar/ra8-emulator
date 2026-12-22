//! Late-armed marker indexing and on-disk caching (Slice 22.4).
//! When a marker is armed late (after recording), it is indexed by replay
//! and cached in `<session_dir>/index/markers.idx` via the host storage interface.
//! Session code never opens files directly.
const std = @import("std");

const nav_index = @import("nav_index.zig");
const position_mod = @import("position.zig");
const ra8_chip = @import("ra8_chip");

pub const Position = position_mod.Position;
pub const NavIndex = nav_index.NavIndex;

pub const magic: [4]u8 = "MIDX".*;
pub const version: u32 = 2;

pub const File = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        read: *const fn (context: *anyopaque, offset: u64, buffer: []u8) anyerror!usize,
        write: *const fn (context: *anyopaque, offset: u64, bytes: []const u8) anyerror!void,
        close: *const fn (context: *anyopaque) void,
    };
};

pub const Storage = struct {
    context: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        open: *const fn (context: *anyopaque, name: []const u8) anyerror!File,
        create: *const fn (context: *anyopaque, name: []const u8) anyerror!File,
    };

    pub fn open(self: Storage, name: []const u8) anyerror!File {
        return self.vtable.open(self.context, name);
    }

    pub fn create(self: Storage, name: []const u8) anyerror!File {
        return self.vtable.create(self.context, name);
    }
};

/// One cached marker. `end` is the length of the committed log its arrivals
/// were indexed over: a log that has grown past it has arrivals the cache
/// does not hold, so the cache no longer answers.
const MarkerData = struct {
    name: []const u8,
    address: u32,
    end: u64,
    arrivals: []const Position,
};

fn saveDiskCache(
    allocator: std.mem.Allocator,
    storage: Storage,
    filename: []const u8,
    markers: []const MarkerData,
) !void {
    var file = try storage.create(filename);
    defer file.vtable.close(file.context);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, &magic);
    var v_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &v_bytes, version, .little);
    try buf.appendSlice(allocator, &v_bytes);

    var count_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_bytes, @intCast(markers.len), .little);
    try buf.appendSlice(allocator, &count_bytes);

    for (markers) |m| {
        var name_len: [4]u8 = undefined;
        std.mem.writeInt(u32, &name_len, @intCast(m.name.len), .little);
        try buf.appendSlice(allocator, &name_len);
        try buf.appendSlice(allocator, m.name);

        var addr_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &addr_bytes, m.address, .little);
        try buf.appendSlice(allocator, &addr_bytes);

        var end_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &end_bytes, m.end, .little);
        try buf.appendSlice(allocator, &end_bytes);

        var arr_count: [4]u8 = undefined;
        std.mem.writeInt(u32, &arr_count, @intCast(m.arrivals.len), .little);
        try buf.appendSlice(allocator, &arr_count);

        for (m.arrivals) |p| {
            var p_buf: [24]u8 = undefined;
            serializePosition(p, &p_buf);
            try buf.appendSlice(allocator, &p_buf);
        }
    }

    try file.vtable.write(file.context, 0, buf.items);
}

fn loadDiskCache(
    allocator: std.mem.Allocator,
    storage: Storage,
    filename: []const u8,
) ![]MarkerData {
    var file = storage.open(filename) catch return error.NotFound;
    defer file.vtable.close(file.context);

    var header: [12]u8 = undefined;
    const read_len = try file.vtable.read(file.context, 0, &header);
    if (read_len < 12) return error.BadFormat;
    if (!std.mem.eql(u8, header[0..4], &magic)) return error.BadFormat;
    const ver = std.mem.readInt(u32, header[4..8], .little);
    if (ver != version) return error.BadFormat;
    const count = std.mem.readInt(u32, header[8..12], .little);

    var list: std.ArrayListUnmanaged(MarkerData) = .empty;
    errdefer {
        for (list.items) |item| {
            allocator.free(item.name);
            allocator.free(item.arrivals);
        }
        list.deinit(allocator);
    }

    var offset: u64 = 12;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        try list.append(allocator, try readCachedMarker(allocator, file, &offset));
    }

    return list.toOwnedSlice(allocator);
}

fn readExactCache(file: anytype, offset: *u64, buf: []u8) !void {
    if (try file.vtable.read(file.context, offset.*, buf) < buf.len) return error.BadFormat;
    offset.* += buf.len;
}

fn readCacheInt(comptime T: type, file: anytype, offset: *u64) !T {
    var buf: [@sizeOf(T)]u8 = undefined;
    try readExactCache(file, offset, &buf);
    return std.mem.readInt(T, &buf, .little);
}

fn readCachedMarker(allocator: std.mem.Allocator, file: anytype, offset: *u64) !MarkerData {
    const n_len = try readCacheInt(u32, file, offset);
    const name = try allocator.alloc(u8, n_len);
    errdefer allocator.free(name);
    try readExactCache(file, offset, name);

    const address = try readCacheInt(u32, file, offset);
    const end = try readCacheInt(u64, file, offset);
    const a_len = try readCacheInt(u32, file, offset);

    const arrivals = try allocator.alloc(Position, a_len);
    errdefer allocator.free(arrivals);
    for (arrivals) |*slot| {
        var p_buf: [24]u8 = undefined;
        try readExactCache(file, offset, &p_buf);
        slot.* = deserializePosition(&p_buf);
    }

    return .{
        .name = name,
        .address = address,
        .end = end,
        .arrivals = arrivals,
    };
}

fn freeDiskCache(allocator: std.mem.Allocator, data: []MarkerData) void {
    for (data) |item| {
        allocator.free(item.name);
        allocator.free(item.arrivals);
    }
    allocator.free(data);
}

/// The replay a late marker is indexed by, supplied by the application
/// layer that owns the machine: it appends the position of every arrival at
/// `address` over the recorded history, in order.
const Replay = struct {
    context: *anyopaque,
    runFn: *const fn (
        context: *anyopaque,
        allocator: std.mem.Allocator,
        address: u32,
        out: *std.ArrayListUnmanaged(Position),
    ) anyerror!void,
};

/// Arms a marker after recording. A cached answer for the same name and
/// address, indexed over a log of the same `end`, feeds the index without
/// replaying; a log grown past a cached end drops that cache entry. Otherwise `replay` walks the
/// recorded history once, its arrivals feed the index, and they are cached
/// through `storage` (a failed cache write never fails the arm). Answers the
/// number of arrivals the marker now has.
pub fn armLate(
    allocator: std.mem.Allocator,
    storage: ?Storage,
    index_file: []const u8,
    name: []const u8,
    address: u32,
    end: u64,
    replay: Replay,
    target_nav: *NavIndex,
) !usize {
    var existing_cached: ?[]MarkerData = null;
    defer if (existing_cached) |cached| freeDiskCache(allocator, cached);

    if (storage) |st| {
        if (try loadCachedArrivals(allocator, st, index_file, name, address, end, target_nav, &existing_cached)) |n| {
            return n;
        }
    }

    var arrivals: std.ArrayListUnmanaged(Position) = .empty;
    defer arrivals.deinit(allocator);
    try replay.runFn(replay.context, allocator, address, &arrivals);
    for (arrivals.items) |pos| {
        _ = try target_nav.addMarkerArrivalAt(name, address, pos, end);
    }

    if (storage) |st| {
        try persistMarkerCache(allocator, st, index_file, existing_cached, name, address, end, arrivals.items);
    }
    return arrivals.items.len;
}

fn loadCachedArrivals(
    allocator: std.mem.Allocator,
    st: Storage,
    index_file: []const u8,
    name: []const u8,
    address: u32,
    end: u64,
    target_nav: *NavIndex,
    existing_cached: *?[]MarkerData,
) !?usize {
    const cached = loadDiskCache(allocator, st, index_file) catch |err| {
        std.log.debug("late_marker: disk cache miss for {s}: {s}", .{ index_file, @errorName(err) });
        return null;
    };
    for (cached) |m| {
        if (!std.mem.eql(u8, m.name, name) or m.address != address or m.end != end) continue;
        defer freeDiskCache(allocator, cached);
        for (m.arrivals) |p| {
            _ = try target_nav.addMarkerArrivalAt(m.name, m.address, p, end);
        }
        return m.arrivals.len;
    }
    existing_cached.* = cached;
    return null;
}

fn persistMarkerCache(
    allocator: std.mem.Allocator,
    st: Storage,
    index_file: []const u8,
    existing_cached: ?[]MarkerData,
    name: []const u8,
    address: u32,
    end: u64,
    arrivals: []const Position,
) !void {
    var to_save: std.ArrayListUnmanaged(MarkerData) = .empty;
    defer to_save.deinit(allocator);
    if (existing_cached) |prev| {
        for (prev) |m| {
            if (!std.mem.eql(u8, m.name, name) and m.end == end) try to_save.append(allocator, m);
        }
    }
    try to_save.append(allocator, .{ .name = name, .address = address, .end = end, .arrivals = arrivals });
    saveDiskCache(allocator, st, index_file, to_save.items) catch |err| {
        std.log.warn("late_marker: failed to save disk cache {s}: {s}", .{ index_file, @errorName(err) });
    };
}

/// Feeds every cached marker into `target_nav`, as a reopened history does
/// so `seek marker` needs no replay. A missing cache is not an error, and a
/// marker cached over a shorter log than `end` is left out.
pub fn loadInto(
    allocator: std.mem.Allocator,
    storage: Storage,
    index_file: []const u8,
    end: u64,
    target_nav: *NavIndex,
) !void {
    const cached = loadDiskCache(allocator, storage, index_file) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
    defer freeDiskCache(allocator, cached);
    for (cached) |m| {
        if (m.end != end) continue;
        for (m.arrivals) |p| {
            _ = try target_nav.addMarkerArrivalAt(m.name, m.address, p, end);
        }
    }
}

fn serializePosition(p: Position, out: *[24]u8) void {
    std.mem.writeInt(u32, out[0..4], p.branch, .little);
    std.mem.writeInt(u64, out[4..12], p.r, .little);
    out[12] = @backingInt(p.phase);
    std.mem.writeInt(u32, out[13..17], p.o, .little);
    out[17] = @backingInt(p.gap);
    @memset(out[18..24], 0);
}

fn deserializePosition(buf: *const [24]u8) Position {
    return .{
        .branch = std.mem.readInt(u32, buf[0..4], .little),
        .r = std.mem.readInt(u64, buf[4..12], .little),
        .phase = @fromBackingInt(@intCast(buf[12])),
        .o = std.mem.readInt(u32, buf[13..17], .little),
        .gap = @fromBackingInt(@intCast(buf[17])),
    };
}

test "late marker indexing matches on-time armed marker counts and positions" {
    const allocator = std.testing.allocator;
    var mem_storage = MemStorage{ .allocator = allocator };
    defer mem_storage.deinit();

    const expected_hits = [_]Pos{
        test_pos(0, 10),
        test_pos(0, 25),
        test_pos(0, 42),
    };

    // On-time armed marker simulation:
    var on_time_nav = nav_index.NavIndex.init(allocator);
    defer on_time_nav.deinit();
    for (expected_hits) |p| {
        _ = try on_time_nav.addMarkerArrival("loop_head", 0x0800_2000, p);
    }

    // Late marker indexed by simulated replay and cached:
    var late_nav = nav_index.NavIndex.init(allocator);
    defer late_nav.deinit();

    try arming.indexLateMarker(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "loop_head",
        0x0800_2000,
        &expected_hits,
        &late_nav,
    );

    // Verify identical count and position invariance
    for (1..4) |nth| {
        const on_time_pos = on_time_nav.getMarkerArrival("loop_head", nth).?;
        const late_pos = late_nav.getMarkerArrival("loop_head", nth).?;
        try std.testing.expectEqual(on_time_pos, late_pos);
    }

    // Second index lookup should read directly from disk cache:
    var cached_nav = nav_index.NavIndex.init(allocator);
    defer cached_nav.deinit();

    try arming.indexLateMarker(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "loop_head",
        0x0800_2000,
        &.{}, // empty hits list to prove cache was loaded
        &cached_nav,
    );

    for (1..4) |nth| {
        const cached_pos = cached_nav.getMarkerArrival("loop_head", nth).?;
        try std.testing.expectEqual(expected_hits[nth - 1], cached_pos);
    }
}

test "indexing a new late marker must not truncate previously cached markers on disk" {
    const allocator = std.testing.allocator;
    var mem_storage = MemStorage{ .allocator = allocator };
    defer mem_storage.deinit();

    const head_hits = [_]Pos{ test_pos(0, 100), test_pos(0, 200) };
    const tail_hits = [_]Pos{ test_pos(0, 150), test_pos(0, 250), test_pos(0, 350) };

    var nav1 = nav_index.NavIndex.init(allocator);
    defer nav1.deinit();

    // 1. Index first marker "mark_head"
    try arming.indexLateMarker(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "mark_head",
        0x0800_1000,
        &head_hits,
        &nav1,
    );

    // 2. Index second marker "mark_tail"
    try arming.indexLateMarker(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "mark_tail",
        0x0800_2000,
        &tail_hits,
        &nav1,
    );

    // 3. In a fresh NavIndex with empty replay hits, query "mark_head" from disk cache
    var nav_head = nav_index.NavIndex.init(allocator);
    defer nav_head.deinit();

    try arming.indexLateMarker(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "mark_head",
        0x0800_1000,
        &.{},
        &nav_head,
    );
    try std.testing.expectEqual(head_hits[0], nav_head.getMarkerArrival("mark_head", 1).?);
    try std.testing.expectEqual(head_hits[1], nav_head.getMarkerArrival("mark_head", 2).?);

    // 4. In another fresh NavIndex with empty replay hits, query "mark_tail" from disk cache
    var nav_tail = nav_index.NavIndex.init(allocator);
    defer nav_tail.deinit();

    try arming.indexLateMarker(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "mark_tail",
        0x0800_2000,
        &.{},
        &nav_tail,
    );
    try std.testing.expectEqual(tail_hits[0], nav_tail.getMarkerArrival("mark_tail", 1).?);
    try std.testing.expectEqual(tail_hits[1], nav_tail.getMarkerArrival("mark_tail", 2).?);
    try std.testing.expectEqual(tail_hits[2], nav_tail.getMarkerArrival("mark_tail", 3).?);
}

const CountingReplay = struct {
    runs: u32 = 0,
    hits: []const Pos,

    fn run(ctx: *anyopaque, allocator: std.mem.Allocator, _: u32, out: *std.ArrayListUnmanaged(Pos)) anyerror!void {
        const self: *CountingReplay = @ptrCast(@alignCast(ctx));
        self.runs += 1;
        try out.appendSlice(allocator, self.hits);
    }
};

test "armLate replays once and a cached marker is fed back without a replay" {
    const allocator = std.testing.allocator;
    var mem_storage = MemStorage{ .allocator = allocator };
    defer mem_storage.deinit();
    var replay = CountingReplay{ .hits = &.{ test_pos(0, 10), test_pos(0, 20) } };

    var first = nav_index.NavIndex.init(allocator);
    defer first.deinit();
    const count = try late_marker.armLate(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "m",
        0x100,
        7,
        .{ .context = &replay, .runFn = &CountingReplay.run },
        &first,
    );
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, 1), replay.runs);
    try std.testing.expectEqual(@as(usize, 2), first.markerArrivalCount("m"));

    var second = nav_index.NavIndex.init(allocator);
    defer second.deinit();
    try late_marker.loadInto(allocator, mem_storage.asStorage(), "markers.idx", 7, &second);
    try std.testing.expectEqual(test_pos(0, 20), second.getMarkerArrival("m", 2).?);

    var third = nav_index.NavIndex.init(allocator);
    defer third.deinit();
    _ = try late_marker.armLate(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "m",
        0x100,
        7,
        .{ .context = &replay, .runFn = &CountingReplay.run },
        &third,
    );
    try std.testing.expectEqual(@as(u32, 1), replay.runs);
    try std.testing.expectEqual(@as(usize, 2), third.markerArrivalCount("m"));

    // The log grew: the cache no longer answers, the replay runs again and
    // the cache is rewritten over the new end.
    var grown = nav_index.NavIndex.init(allocator);
    defer grown.deinit();
    try late_marker.loadInto(allocator, mem_storage.asStorage(), "markers.idx", 9, &grown);
    try std.testing.expectEqual(@as(usize, 0), grown.markerArrivalCount("m"));
    _ = try late_marker.armLate(
        allocator,
        mem_storage.asStorage(),
        "markers.idx",
        "m",
        0x100,
        9,
        .{ .context = &replay, .runFn = &CountingReplay.run },
        &grown,
    );
    try std.testing.expectEqual(@as(u32, 2), replay.runs);
    try std.testing.expectEqual(@as(usize, 2), grown.markerArrivalCount("m"));

    // Markers held in memory over the shorter log go the same way.
    _ = try third.addMarkerArrival("boot", 0, test_pos(0, 1));
    third.dropStaleMarkers(9);
    try std.testing.expectEqual(@as(usize, 0), third.markerArrivalCount("m"));
    try std.testing.expectEqual(@as(usize, 1), third.markerArrivalCount("boot"));
}

const test_self = @This();

const late_marker = test_self;
const scheduler = ra8_chip.core.scheduler;

const Pos = scheduler.Position;

const test_Position = late_marker.Position;

/// Replays hits the caller already holds, so a late marker is armed with
/// no machine behind it.
const SliceReplay = struct {
    hits: []const test_Position,

    fn run(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        _: u32,
        out: *std.ArrayListUnmanaged(test_Position),
    ) anyerror!void {
        const self: *SliceReplay = @ptrCast(@alignCast(context));
        try out.appendSlice(allocator, self.hits);
    }
};

const arming = struct {
    fn indexLateMarker(
        allocator: std.mem.Allocator,
        storage: ?late_marker.Storage,
        index_file: []const u8,
        name: []const u8,
        address: u32,
        simulated_replay_hits: []const test_Position,
        target_nav: *nav_index.NavIndex,
    ) !void {
        var slice: SliceReplay = .{ .hits = simulated_replay_hits };
        _ = try late_marker.armLate(allocator, storage, index_file, name, address, 0, .{
            .context = &slice,
            .runFn = &SliceReplay.run,
        }, target_nav);
    }
};

fn test_pos(branch: u32, r: u64) Pos {
    return .{ .branch = branch, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

const MemFile = struct {
    allocator: std.mem.Allocator,
    data: std.ArrayListUnmanaged(u8) = .empty,

    fn read(ctx: *anyopaque, offset: u64, buffer: []u8) anyerror!usize {
        const self: *MemFile = @ptrCast(@alignCast(ctx));
        if (offset >= self.data.items.len) return 0;
        const available = self.data.items.len - @as(usize, @intCast(offset));
        const to_read = @min(buffer.len, available);
        @memcpy(buffer[0..to_read], self.data.items[@intCast(offset)..][0..to_read]);
        return to_read;
    }

    fn write(ctx: *anyopaque, offset: u64, bytes: []const u8) anyerror!void {
        const self: *MemFile = @ptrCast(@alignCast(ctx));
        const needed = @as(usize, @intCast(offset)) + bytes.len;
        if (needed > self.data.items.len) {
            try self.data.resize(self.allocator, needed);
        }
        @memcpy(self.data.items[@intCast(offset)..][0..bytes.len], bytes);
    }

    fn close(_: *anyopaque) void {}

    const vtable = late_marker.File.Vtable{
        .read = read,
        .write = write,
        .close = close,
    };

    fn asFile(self: *MemFile) late_marker.File {
        return .{ .context = self, .vtable = &vtable };
    }
};

const MemStorage = struct {
    allocator: std.mem.Allocator,
    file: ?*MemFile = null,

    fn open(ctx: *anyopaque, _: []const u8) anyerror!late_marker.File {
        const self: *MemStorage = @ptrCast(@alignCast(ctx));
        const f = self.file orelse return error.NotFound;
        return f.asFile();
    }

    fn create(ctx: *anyopaque, _: []const u8) anyerror!late_marker.File {
        const self: *MemStorage = @ptrCast(@alignCast(ctx));
        if (self.file == null) {
            self.file = try self.allocator.create(MemFile);
            self.file.?.* = .{ .allocator = self.allocator };
        } else {
            self.file.?.data.clearRetainingCapacity();
        }
        return self.file.?.asFile();
    }

    const vtable = late_marker.Storage.Vtable{
        .open = open,
        .create = create,
    };

    fn asStorage(self: *MemStorage) late_marker.Storage {
        return .{ .context = self, .vtable = &vtable };
    }

    fn deinit(self: *MemStorage) void {
        if (self.file) |f| {
            f.data.deinit(self.allocator);
            self.allocator.destroy(f);
        }
    }
};
