//! A list of at most `capacity` items kept inline (RA8EMU-843), the shape
//! std.BoundedArray had before Zig 0.17 removed it. It copies by value, so
//! a peripheral can hand back its due events without a pointer into a
//! buffer that moved with the copy.
const std = @import("std");

pub fn Bounded(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        buffer: [capacity]T = undefined,
        len: usize = 0,

        pub fn slice(self: anytype) switch (@TypeOf(&self.buffer)) {
            *[capacity]T => []T,
            *const [capacity]T => []const T,
            else => @compileError("Bounded.slice expects *Self or *const Self"),
        } {
            return self.buffer[0..self.len];
        }

        pub fn constSlice(self: *const Self) []const T {
            return self.buffer[0..self.len];
        }

        pub fn get(self: Self, index: usize) T {
            return self.constSlice()[index];
        }

        pub fn set(self: *Self, index: usize, item: T) void {
            self.slice()[index] = item;
        }

        pub fn resize(self: *Self, len: usize) error{Overflow}!void {
            if (len > capacity) return error.Overflow;
            self.len = len;
        }

        pub fn append(self: *Self, item: T) error{Overflow}!void {
            if (self.len == capacity) return error.Overflow;
            self.appendAssumeCapacity(item);
        }

        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            std.debug.assert(self.len < capacity);
            self.buffer[self.len] = item;
            self.len += 1;
        }

        pub fn appendSlice(self: *Self, items: []const T) error{Overflow}!void {
            if (capacity - self.len < items.len) return error.Overflow;
            @memcpy(self.buffer[self.len..][0..items.len], items);
            self.len += items.len;
        }

        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            self.len -= 1;
            return self.buffer[self.len];
        }

        pub fn orderedRemove(self: *Self, index: usize) T {
            std.debug.assert(index < self.len);
            const item = self.buffer[index];
            std.mem.copyForwards(T, self.buffer[index .. self.len - 1], self.buffer[index + 1 .. self.len]);
            self.len -= 1;
            return item;
        }

        pub fn swapRemove(self: *Self, index: usize) T {
            std.debug.assert(index < self.len);
            const item = self.buffer[index];
            self.buffer[index] = self.buffer[self.len - 1];
            self.len -= 1;
            return item;
        }
    };
}

test "core bounded append, appendSlice, resize, get/set, and Overflow guards" {
    var list: Bounded(u16, 4) = .{};
    try std.testing.expectEqual(@as(usize, 0), list.constSlice().len);
    try list.append(10);
    list.appendAssumeCapacity(20);
    try list.appendSlice(&.{ 30, 40 });
    try std.testing.expectError(error.Overflow, list.append(50));
    try std.testing.expectError(error.Overflow, list.appendSlice(&.{50}));
    try std.testing.expectEqualSlices(u16, &.{ 10, 20, 30, 40 }, list.constSlice());
    try std.testing.expectEqual(@as(u16, 30), list.get(2));
    list.set(2, 33);
    try std.testing.expectEqual(@as(u16, 33), list.slice()[2]);
    try std.testing.expectError(error.Overflow, list.resize(5));
    try list.resize(2);
    try std.testing.expectEqualSlices(u16, &.{ 10, 20 }, list.constSlice());
}

test "core bounded pop, orderedRemove, swapRemove, and value-copy independence" {
    var list: Bounded(u8, 4) = .{};
    try std.testing.expectEqual(@as(?u8, null), list.pop());
    try list.appendSlice(&.{ 1, 2, 3, 4 });
    var copy = list;
    try std.testing.expectEqual(@as(u8, 2), list.orderedRemove(1));
    try std.testing.expectEqualSlices(u8, &.{ 1, 3, 4 }, list.constSlice());
    try std.testing.expectEqual(@as(u8, 1), list.swapRemove(0));
    try std.testing.expectEqualSlices(u8, &.{ 4, 3 }, list.constSlice());
    try std.testing.expectEqual(@as(?u8, 3), list.pop());
    try std.testing.expectEqual(@as(?u8, 4), list.pop());
    try std.testing.expectEqual(@as(?u8, null), list.pop());
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, copy.constSlice());
}
