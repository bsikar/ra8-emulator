//! Thread-safe byte-budgeted allocator wrapper for quota-bounded shadow pools
//! (RFC 0001 §6.4, RA8EMU-1505).
//!
//! Tracks live allocated bytes plus optional external reservations (e.g. mmap'd
//! store pages) atomically, returning `null` (`error.OutOfMemory`) strictly when
//! any allocation or growth would exceed `max_bytes`.
const std = @import("std");

pub const BudgetAllocator = struct {
    backing: std.mem.Allocator,
    max_bytes: usize,
    used_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    oom_rejections: std.atomic.Value(u64) = .init(0),

    pub fn init(backing: std.mem.Allocator, max_bytes: usize) BudgetAllocator {
        return .{
            .backing = backing,
            .max_bytes = max_bytes,
        };
    }

    pub fn allocator(self: *BudgetAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    pub fn used(self: *const BudgetAllocator) usize {
        return self.used_bytes.load(.acquire);
    }

    pub fn peak(self: *const BudgetAllocator) usize {
        return self.peak_bytes.load(.acquire);
    }

    pub fn remaining(self: *const BudgetAllocator) usize {
        const cur = self.used();
        return if (cur >= self.max_bytes) 0 else self.max_bytes - cur;
    }

    pub fn oomCount(self: *const BudgetAllocator) u64 {
        return self.oom_rejections.load(.acquire);
    }

    /// Atomically reserve `bytes` from the quota without allocating from `backing`.
    pub fn reserve(self: *BudgetAllocator, bytes: usize) error{OutOfMemory}!void {
        if (bytes == 0) return;
        var cur = self.used_bytes.load(.acquire);
        while (true) {
            const next = std.math.add(usize, cur, bytes) catch {
                _ = self.oom_rejections.fetchAdd(1, .monotonic);
                return error.OutOfMemory;
            };
            if (next > self.max_bytes) {
                _ = self.oom_rejections.fetchAdd(1, .monotonic);
                return error.OutOfMemory;
            }
            if (self.used_bytes.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |observed| {
                cur = observed;
                continue;
            }
            self.updatePeak(next);
            return;
        }
    }

    /// Release `bytes` previously reserved via `reserve` or allocated via `allocator()`.
    pub fn release(self: *BudgetAllocator, bytes: usize) void {
        if (bytes == 0) return;
        var cur = self.used_bytes.load(.acquire);
        while (true) {
            const next = cur -| bytes;
            if (self.used_bytes.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |observed| {
                cur = observed;
                continue;
            }
            return;
        }
    }

    fn updatePeak(self: *BudgetAllocator, candidate: usize) void {
        var prev = self.peak_bytes.load(.acquire);
        while (candidate > prev) {
            if (self.peak_bytes.cmpxchgWeak(prev, candidate, .acq_rel, .acquire)) |observed| {
                prev = observed;
                continue;
            }
            return;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        self.reserve(len) catch return null;
        const ptr = self.backing.vtable.alloc(self.backing.ptr, len, alignment, ret_addr) orelse {
            self.release(len);
            return null;
        };
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            self.reserve(delta) catch return false;
            if (!self.backing.vtable.resize(self.backing.ptr, memory, alignment, new_len, ret_addr)) {
                self.release(delta);
                return false;
            }
            return true;
        }
        if (!self.backing.vtable.resize(self.backing.ptr, memory, alignment, new_len, ret_addr)) {
            return false;
        }
        self.release(memory.len - new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            self.reserve(delta) catch return null;
            const ptr = self.backing.vtable.remap(self.backing.ptr, memory, alignment, new_len, ret_addr) orelse {
                self.release(delta);
                return null;
            };
            return ptr;
        }
        const ptr = self.backing.vtable.remap(self.backing.ptr, memory, alignment, new_len, ret_addr) orelse {
            return null;
        };
        self.release(memory.len - new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        self.backing.vtable.free(self.backing.ptr, memory, alignment, ret_addr);
        self.release(memory.len);
    }
};

test "BudgetAllocator enforces exact byte cap, tracks peak, and reclaims on free" {
    var budget = BudgetAllocator.init(std.testing.allocator, 1024);
    const alloc = budget.allocator();

    const a = try alloc.alloc(u8, 600);
    try std.testing.expectEqual(@as(usize, 600), budget.used());
    try std.testing.expectEqual(@as(usize, 600), budget.peak());
    try std.testing.expectEqual(@as(usize, 424), budget.remaining());

    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 425));
    try std.testing.expectEqual(@as(u64, 1), budget.oomCount());
    try std.testing.expectEqual(@as(usize, 600), budget.used());

    const b = try alloc.alloc(u8, 424);
    try std.testing.expectEqual(@as(usize, 1024), budget.used());
    try std.testing.expectEqual(@as(usize, 1024), budget.peak());
    try std.testing.expectEqual(@as(usize, 0), budget.remaining());

    alloc.free(a);
    try std.testing.expectEqual(@as(usize, 424), budget.used());
    try std.testing.expectEqual(@as(usize, 1024), budget.peak());

    const c = try alloc.alloc(u8, 600);
    alloc.free(c);
    alloc.free(b);
    try std.testing.expectEqual(@as(usize, 0), budget.used());
}

test "BudgetAllocator tracks resize, realloc, and explicit reserve/release" {
    var budget = BudgetAllocator.init(std.testing.allocator, 512);
    const alloc = budget.allocator();

    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(alloc);
    try list.appendNTimes(alloc, 0xAB, 200);
    try std.testing.expect(budget.used() >= 200);

    try budget.reserve(budget.remaining());
    try std.testing.expectError(error.OutOfMemory, budget.reserve(1));
    budget.release(128);
    try std.testing.expectEqual(@as(usize, 128), budget.remaining());
    budget.release(budget.used() - list.capacity);
}
