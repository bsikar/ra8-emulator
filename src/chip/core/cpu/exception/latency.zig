//! NVIC interrupt entry latency histogram and pending-cycle timestamp tracker.
//! Records the CPU cycle when an exception becomes pending and measures entry
//! latency across 8 power-of-2 cycle buckets on exception entry.
const std = @import("std");

pub const bucket_count: usize = 8;

pub const bucket_labels = [bucket_count][]const u8{
    "<8",
    "8..15",
    "16..31",
    "32..63",
    "64..127",
    "128..255",
    "256..511",
    ">=512",
};

/// Immutable snapshot of NVIC IRQ entry latency statistics.
pub const Snapshot = struct {
    buckets: [bucket_count]u64 = @splat(0),
    irq_count: u64 = 0,
    irq_max_latency_cycles: u64 = 0,
};

/// Bounded table of earliest pending cycle timestamps keyed by exception number.
pub const PendingStamps = struct {
    pub const capacity: usize = 64;

    const Slot = struct {
        number: u16 = 0,
        active: bool = false,
        cycle: u64 = 0,
    };

    slots: [capacity]Slot = @splat(.{}),

    /// Record `cycle` as the pending timestamp for `number` if not already pending,
    /// or keep the earlier timestamp if an older pend is already tracked.
    pub fn note(self: *PendingStamps, number: u9, cycle: u64) void {
        for (&self.slots) |*slot| {
            if (slot.active and slot.number == number) {
                if (cycle < slot.cycle) slot.cycle = cycle;
                return;
            }
        }
        const target = self.pickSlot();
        self.slots[target] = .{ .number = number, .active = true, .cycle = cycle };
    }

    fn pickSlot(self: *const PendingStamps) usize {
        var oldest_index: usize = 0;
        var oldest_cycle: u64 = std.math.maxInt(u64);
        for (&self.slots, 0..) |*slot, idx| {
            if (!slot.active) return idx;
            if (slot.cycle < oldest_cycle) {
                oldest_cycle = slot.cycle;
                oldest_index = idx;
            }
        }
        return oldest_index;
    }

    /// Clear any tracked pending timestamp for `number` (e.g. ICPR write).
    pub fn clear(self: *PendingStamps, number: u9) void {
        for (&self.slots) |*slot| {
            if (slot.active and slot.number == number) {
                slot.active = false;
                return;
            }
        }
    }

    /// Remove and return the pending cycle timestamp for `number`, if present.
    pub fn take(self: *PendingStamps, number: u9) ?u64 {
        for (&self.slots) |*slot| {
            if (slot.active and slot.number == number) {
                slot.active = false;
                return slot.cycle;
            }
        }
        return null;
    }

    /// Inspect the pending timestamp for `number` without removing it.
    pub fn peek(self: *const PendingStamps, number: u9) ?u64 {
        for (&self.slots) |*slot| {
            if (slot.active and slot.number == number) return slot.cycle;
        }
        return null;
    }
};

/// Map a cycle latency count to one of 8 power-of-2 buckets.
pub fn bucketIndex(latency: u64) u3 {
    if (latency < 8) return 0;
    if (latency < 16) return 1;
    if (latency < 32) return 2;
    if (latency < 64) return 3;
    if (latency < 128) return 4;
    if (latency < 256) return 5;
    if (latency < 512) return 6;
    return 7;
}

/// Live per-core NVIC IRQ latency tracker embedded in `exception.active.Active`.
pub const Tracker = struct {
    buckets: [bucket_count]u64 = @splat(0),
    irq_count: u64 = 0,
    irq_max_latency_cycles: u64 = 0,
    pending: PendingStamps = .{},

    pub fn notePending(self: *Tracker, number: u9, cycle: u64) void {
        self.pending.note(number, cycle);
    }

    pub fn clearPending(self: *Tracker, number: u9) void {
        self.pending.clear(number);
    }

    pub fn recordLatency(self: *Tracker, latency: u64) void {
        self.buckets[bucketIndex(latency)] += 1;
        self.irq_count += 1;
        if (latency > self.irq_max_latency_cycles) {
            self.irq_max_latency_cycles = latency;
        }
    }

    /// Compute and record entry latency for `number` at `now_cycle`, combining
    /// internal pending stamps with an optional bus-level `external_stamp`.
    pub fn recordEntry(self: *Tracker, number: u9, now_cycle: u64, external_stamp: ?u64) u64 {
        const internal_stamp = self.pending.take(number);
        const start = earliest(internal_stamp, external_stamp) orelse now_cycle;
        const latency = now_cycle -| start;
        self.recordLatency(latency);
        return latency;
    }

    pub fn snapshot(self: *const Tracker) Snapshot {
        return .{
            .buckets = self.buckets,
            .irq_count = self.irq_count,
            .irq_max_latency_cycles = self.irq_max_latency_cycles,
        };
    }
};

fn earliest(a: ?u64, b: ?u64) ?u64 {
    if (a) |va| {
        if (b) |vb| return @min(va, vb);
        return va;
    }
    return b;
}

// --- tests ---

test "bucketIndex maps all 8 power-of-2 cycle ranges accurately" {
    try std.testing.expectEqual(@as(u3, 0), bucketIndex(0));
    try std.testing.expectEqual(@as(u3, 0), bucketIndex(7));
    try std.testing.expectEqual(@as(u3, 1), bucketIndex(8));
    try std.testing.expectEqual(@as(u3, 1), bucketIndex(15));
    try std.testing.expectEqual(@as(u3, 2), bucketIndex(16));
    try std.testing.expectEqual(@as(u3, 2), bucketIndex(31));
    try std.testing.expectEqual(@as(u3, 3), bucketIndex(32));
    try std.testing.expectEqual(@as(u3, 3), bucketIndex(63));
    try std.testing.expectEqual(@as(u3, 4), bucketIndex(64));
    try std.testing.expectEqual(@as(u3, 4), bucketIndex(127));
    try std.testing.expectEqual(@as(u3, 5), bucketIndex(128));
    try std.testing.expectEqual(@as(u3, 5), bucketIndex(255));
    try std.testing.expectEqual(@as(u3, 6), bucketIndex(256));
    try std.testing.expectEqual(@as(u3, 6), bucketIndex(511));
    try std.testing.expectEqual(@as(u3, 7), bucketIndex(512));
    try std.testing.expectEqual(@as(u3, 7), bucketIndex(100_000));
}

test "Tracker records pending timestamp, computes latency on entry, and tracks max" {
    var tracker: Tracker = .{};
    tracker.notePending(19, 100);
    // Later note for same IRQ preserves the original earlier timestamp.
    tracker.notePending(19, 115);
    const lat1 = tracker.recordEntry(19, 140, null);
    try std.testing.expectEqual(@as(u64, 40), lat1);

    // Clear removes pending timestamp before entry.
    tracker.notePending(20, 200);
    tracker.clearPending(20);
    const lat2 = tracker.recordEntry(20, 205, 199);
    try std.testing.expectEqual(@as(u64, 6), lat2);

    // External stamp older than internal stamp wins.
    tracker.notePending(21, 500);
    const lat3 = tracker.recordEntry(21, 1100, 400);
    try std.testing.expectEqual(@as(u64, 700), lat3);

    const snap = tracker.snapshot();
    try std.testing.expectEqual(@as(u64, 3), snap.irq_count);
    try std.testing.expectEqual(@as(u64, 700), snap.irq_max_latency_cycles);
    try std.testing.expectEqual(@as(u64, 1), snap.buckets[0]);
    try std.testing.expectEqual(@as(u64, 1), snap.buckets[3]);
    try std.testing.expectEqual(@as(u64, 1), snap.buckets[7]);
}
