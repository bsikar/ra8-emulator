//! A sparse card's written blocks in a snapshot (RA8EMU-664) and copy-on-write
//! written-block rollback journal (RA8EMU-1505).
//!
//! Both SD models keep only the blocks something wrote, as a map from block
//! number to a heap block. The map holds pointers and an allocator, so it
//! goes as a count and then each block number with its 512 bytes, numbers
//! ascending so the same card always writes the same bytes.
const std = @import("std");

const fields = @import("fields.zig");

pub const block_bytes = 512;
pub const Block = [block_bytes]u8;
pub const Map = std.AutoHashMap(u32, *Block);

const entry_bytes = 4 + block_bytes;

pub fn write(writer: anytype, map: *const Map) !void {
    const keys = try map.allocator.alloc(u32, map.count());
    defer map.allocator.free(keys);
    var it = map.keyIterator();
    for (keys) |*key| {
        key.* = it.next().?.*;
    }
    std.mem.sort(u32, keys, {}, std.sort.asc(u32));
    try fields.write(writer, @as(u32, @intCast(keys.len)));
    for (keys) |key| {
        try fields.write(writer, key);
        try writer.writeAll(map.get(key).?);
    }
}

/// The blocks of one card as they sit in the payload, already checked:
/// every number below `capacity` and strictly ascending.
pub const List = struct {
    bytes: []const u8,
    count: u32,

    pub fn read(cursor: *fields.Cursor, capacity: u32) fields.Error!List {
        const count = try fields.read(u32, cursor);
        const len = std.math.mul(usize, @as(usize, count), entry_bytes) catch return error.Truncated;
        if (len > cursor.bytes.len - cursor.at) return error.Truncated;
        const list: List = .{ .bytes = cursor.bytes[cursor.at..][0..len], .count = count };
        cursor.at += len;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const index = list.number(i);
            if (index >= capacity or (i > 0 and index <= list.number(i - 1))) return error.BadValue;
        }
        return list;
    }

    fn number(self: List, i: u32) u32 {
        return std.mem.readInt(u32, self.bytes[@as(usize, i) * entry_bytes ..][0..4], .little);
    }

    /// A fresh map holding these blocks; on failure nothing is left allocated.
    pub fn build(self: List, allocator: std.mem.Allocator) error{OutOfMemory}!Map {
        var map = Map.init(allocator);
        errdefer free(&map);
        try map.ensureTotalCapacity(self.count);
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            const block = try allocator.create(Block);
            block.* = self.bytes[@as(usize, i) * entry_bytes + 4 ..][0..block_bytes].*;
            map.putAssumeCapacity(self.number(i), block);
        }
        return map;
    }
};

pub fn free(map: *Map) void {
    var it = map.valueIterator();
    while (it.next()) |block| {
        map.allocator.destroy(block.*);
    }
    map.deinit();
}

/// Copy-on-write written-block undo journal for sparse block devices (RA8EMU-1505).
///
/// Captures the set of block indices present at snapshot time, records the first
/// pre-write 512-byte image of every mutated block, and reverts only modified
/// blocks on rollback without rebuilding the entire block map.
pub const Journal = struct {
    pub const Error = error{
        NeedsFullRestore,
        OutOfMemory,
    };

    const Entry = struct {
        existed: bool,
        bytes: Block,
    };

    allocator: std.mem.Allocator,
    captured_keys: std.AutoHashMapUnmanaged(u32, void) = .empty,
    saved: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    needs_full_restore: bool = false,
    restoring: bool = false,

    pub fn init(allocator: std.mem.Allocator) Journal {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Journal) void {
        self.captured_keys.deinit(self.allocator);
        self.saved.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *Journal) void {
        self.captured_keys.clearRetainingCapacity();
        self.saved.clearRetainingCapacity();
        self.needs_full_restore = false;
    }

    /// Snapshot the exact set of block keys held in `map` at checkpoint time.
    pub fn capture(self: *Journal, map: *const Map) error{OutOfMemory}!void {
        self.saved.clearRetainingCapacity();
        self.captured_keys.clearRetainingCapacity();
        self.needs_full_restore = false;
        try self.captured_keys.ensureTotalCapacity(self.allocator, @intCast(map.count()));
        var it = map.keyIterator();
        while (it.next()) |key| {
            self.captured_keys.putAssumeCapacity(key.*, {});
        }
    }

    /// Record the pre-write 512-byte image of `index` on first touch since capture.
    pub fn record(self: *Journal, index: u32, pre: *const Block) error{OutOfMemory}!void {
        if (self.restoring or self.needs_full_restore) return;
        const gop = try self.saved.getOrPut(self.allocator, index);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .existed = self.captured_keys.contains(index),
                .bytes = pre.*,
            };
        }
    }

    /// Mark that a structural card operation (release, resize, loadBytes) occurred.
    pub fn markBarrier(self: *Journal) void {
        if (self.restoring) return;
        self.needs_full_restore = true;
    }

    pub fn dirtyCount(self: *const Journal) usize {
        return self.saved.count();
    }

    pub fn needsFullRestore(self: *const Journal) bool {
        return self.needs_full_restore;
    }

    /// Revert every journaled block in `map` back to its checkpoint image.
    /// Returns the number of blocks reverted.
    pub fn rollback(self: *Journal, map: *Map) Error!usize {
        if (self.needs_full_restore) return Error.NeedsFullRestore;
        self.restoring = true;
        defer self.restoring = false;

        const count = self.saved.count();
        var it = self.saved.iterator();
        while (it.next()) |kv| {
            try self.restoreOne(map, kv.key_ptr.*, kv.value_ptr.*);
        }
        self.saved.clearRetainingCapacity();
        return count;
    }

    fn restoreOne(self: *Journal, map: *Map, index: u32, entry: Entry) Error!void {
        if (!entry.existed) {
            if (map.fetchRemove(index)) |gone| map.allocator.destroy(gone.value);
            return;
        }
        if (map.get(index)) |existing| {
            existing.* = entry.bytes;
            return;
        }
        const fresh = map.allocator.create(Block) catch |err| {
            self.needs_full_restore = true;
            return err;
        };
        fresh.* = entry.bytes;
        map.put(index, fresh) catch |err| {
            map.allocator.destroy(fresh);
            self.needs_full_restore = true;
            return err;
        };
    }

    /// Acknowledge a full card restore and re-sync captured keys.
    pub fn finishFullRestore(self: *Journal, map: *const Map) error{OutOfMemory}!void {
        try self.capture(map);
    }
};

test "Journal reverts overwritten, newly added, and deleted blocks exactly" {
    const allocator = std.testing.allocator;
    var map = Map.init(allocator);
    defer free(&map);

    const b2 = try allocator.create(Block);
    b2.* = @splat(0x22);
    try map.put(2, b2);
    const b7 = try allocator.create(Block);
    b7.* = @splat(0x77);
    try map.put(7, b7);

    var journal = Journal.init(allocator);
    defer journal.deinit();
    try journal.capture(&map);

    // Overwrite block 2 twice (second write must not clobber golden pre-image).
    try journal.record(2, map.get(2).?);
    map.get(2).?.* = @splat(0xAA);
    try journal.record(2, map.get(2).?);
    map.get(2).?.* = @splat(0xBB);

    // Add brand-new block 10.
    const zero_block: Block = @splat(0);
    try journal.record(10, &zero_block);
    const b10 = try allocator.create(Block);
    b10.* = @splat(0xCC);
    try map.put(10, b10);

    // Remove existing block 7.
    if (map.fetchRemove(7)) |gone| {
        try journal.record(7, gone.value);
        allocator.destroy(gone.value);
    }

    try std.testing.expectEqual(@as(usize, 3), journal.dirtyCount());
    try std.testing.expectEqual(@as(usize, 3), try journal.rollback(&map));
    try std.testing.expectEqual(@as(usize, 0), journal.dirtyCount());
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqual(@as(u8, 0x22), map.get(2).?[0]);
    try std.testing.expectEqual(@as(u8, 0x77), map.get(7).?[511]);
    try std.testing.expect(map.get(10) == null);

    // Barrier forces NeedsFullRestore until finishFullRestore re-syncs.
    journal.markBarrier();
    try std.testing.expectError(Journal.Error.NeedsFullRestore, journal.rollback(&map));
    try journal.finishFullRestore(&map);
    try std.testing.expect(!journal.needsFullRestore());
    try std.testing.expectEqual(@as(usize, 0), try journal.rollback(&map));
}

test "List.read rejects overflowing or truncated block count" {
    const counts = [_]u32{ 8_323_624, std.math.maxInt(u32) };
    for (counts) |count| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, count, .little);
        var cursor: fields.Cursor = .{ .bytes = &bytes };
        try std.testing.expectError(error.Truncated, List.read(&cursor, std.math.maxInt(u32)));
        try std.testing.expectEqual(@as(usize, 4), cursor.at);
    }
}
