//! The hot tier: the event log's recent records kept in RAM as whole
//! frames, a bounded queue whose capacity is fixed ahead.
//!
//! Frames go in at the back whole and leave from the front whole, so a
//! reader never meets a half-record. When a frame does not fit, the
//! oldest frames make room; a frame larger than the whole queue is
//! refused rather than half-kept. Forgetting is the hot tier's own
//! decision to make: the log on disk keeps everything, so what this
//! queue drops is never lost.
const std = @import("std");

const test_format = @import("format.zig");

const Allocator = std.mem.Allocator;
const format = @import("format.zig");

pub const Store = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    /// The held frames live contiguously in bytes[0..held].
    held: usize = 0,

    pub const Error = error{ FrameTooBig, OutOfMemory };

    pub fn init(allocator: std.mem.Allocator, cap: usize) Allocator.Error!Store {
        const bytes = try allocator.alloc(u8, cap);
        return .{ .allocator = allocator, .bytes = bytes };
    }

    pub fn deinit(self: *Store) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    pub fn capacity(self: *const Store) usize {
        return self.bytes.len;
    }

    /// How many whole frames the queue holds right now.
    pub fn count(self: *const Store) usize {
        var n: usize = 0;
        var at: usize = 0;
        while (at < self.held) : (n += 1) {
            at += self.frameLen(at);
        }
        return n;
    }

    /// The `index`th frame from the front, oldest first.
    pub fn frame(self: *const Store, index: usize) []const u8 {
        std.debug.assert(index < self.count());
        var at: usize = 0;
        var i: usize = 0;
        while (i < index) : (i += 1) {
            at += self.frameLen(at);
        }
        return self.bytes[at..][0..self.frameLen(at)];
    }

    fn frameLen(self: *const Store, at: usize) usize {
        const len = std.mem.readInt(u32, self.bytes[at..][0..4], .little);
        return format.header_len + len;
    }

    /// Appends one whole frame, evicting the oldest frames to make room.
    pub fn append(self: *Store, data: []const u8) Error!void {
        if (data.len > self.bytes.len) return Error.FrameTooBig;
        while (self.bytes.len - self.held < data.len) {
            const oldest = self.frameLen(0);
            std.mem.copyForwards(u8, self.bytes[0 .. self.held - oldest], self.bytes[oldest..self.held]);
            self.held -= oldest;
        }
        @memcpy(self.bytes[self.held..][0..data.len], data);
        self.held += data.len;
    }

    /// Keeps only the front `frames` frames. A rewind that forks drops
    /// the records the new line rewrites this way: they sit after the
    /// fork, which is to say at the back.
    pub fn keepFrames(self: *Store, frames: usize) void {
        var at: usize = 0;
        var i: usize = 0;
        while (i < frames and at < self.held) : (i += 1) {
            at += self.frameLen(at);
        }
        self.held = at;
    }

    pub fn clear(self: *Store) void {
        self.held = 0;
    }
};

const test_self = @This();

const store_mod = test_self;
const test_format_2 = test_format;

fn frameOf(tag: u8) [11]u8 {
    var raw: [11]u8 = undefined;
    std.mem.writeInt(u32, raw[0..4], 1, .little);
    std.mem.writeInt(u16, raw[4..6], 1, .little);
    std.mem.writeInt(u32, raw[6..10], test_format_2.crcOf(1, &.{tag}), .little);
    raw[10] = tag;
    return raw;
}

test "frames come back out in the order they went in" {
    var store = try store_mod.Store.init(std.testing.allocator, 64);
    defer store.deinit();
    const a = frameOf(1);
    const b = frameOf(2);
    try store.append(&a);
    try store.append(&b);
    try std.testing.expectEqual(@as(usize, 2), store.count());
    try std.testing.expectEqualSlices(u8, &a, store.frame(0));
    try std.testing.expectEqualSlices(u8, &b, store.frame(1));
    try std.testing.expectEqual(@as(usize, 42), store.capacity() - store.held);
}

test "the oldest whole frames make room, and the queue never splits one" {
    var store = try store_mod.Store.init(std.testing.allocator, 33);
    defer store.deinit();
    for (0..6) |i| {
        const raw = frameOf(@intCast(i));
        try store.append(&raw);
    }
    // Six 11-byte frames do not fit in 33 bytes; the three newest do.
    try std.testing.expectEqual(@as(usize, 3), store.count());
    for (0..3) |i| {
        const decoded = try test_format_2.decode(store.frame(i));
        try std.testing.expectEqual(@as(u8, @intCast(i + 3)), decoded.frame.payload[0]);
    }
}

test "a frame larger than the whole queue is refused, not half-kept" {
    var store = try store_mod.Store.init(std.testing.allocator, 32);
    defer store.deinit();
    const one = frameOf(1);
    try store.append(&one);
    var too_big: [33]u8 = undefined;
    @memset(&too_big, 0);
    std.mem.writeInt(u32, too_big[0..4], 23, .little);
    try std.testing.expectError(store_mod.Store.Error.FrameTooBig, store.append(&too_big));
    try std.testing.expectEqual(@as(usize, 1), store.count());
    try std.testing.expectEqualSlices(u8, &one, store.frame(0));
}

test "keeping the front frames is how a rewind drops what it rewrites" {
    var store = try store_mod.Store.init(std.testing.allocator, 64);
    defer store.deinit();
    for (0..3) |i| {
        const raw = frameOf(@intCast(10 + i));
        try store.append(&raw);
    }
    store.keepFrames(2);
    try std.testing.expectEqual(@as(usize, 2), store.count());
    const decoded = try test_format_2.decode(store.frame(1));
    try std.testing.expectEqual(@as(u8, 11), decoded.frame.payload[0]);
    store.clear();
    try std.testing.expectEqual(@as(usize, 0), store.count());
}
