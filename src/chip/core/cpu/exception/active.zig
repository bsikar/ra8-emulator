//! The exceptions the core is inside, innermost last, and the execution
//! priority they and the mask registers give it.
//!
//! Priorities are the raw 8-bit values, lower more urgent. AIRCR.PRIGROUP
//! splits each into a group priority, which decides preemption, and a
//! subpriority, which only orders pending exceptions of the same group.

const std = @import("std");

const latency = @import("latency.zig");
const stack_pointers = @import("../stack_pointers.zig");

/// One exception and the priority it runs at.
pub const Entry = struct {
    number: u9,
    priority: u8,
    /// SysTick or PendSV pended in the Non-secure copy (RA8EMU-438).
    non_secure: bool = false,
};

/// Execution priority with nothing active and no mask set: lower than any
/// configurable priority.
pub const lowest: i16 = 256;

pub const Active = struct {
    /// A guard, not an architectural limit: real nesting is bounded by stack.
    pub const max = 8;

    stack: [max]Entry = undefined,
    depth: usize = 0,
    /// NVIC interrupt entry latency histogram and pending-cycle timestamps.
    irq_latency: latency.Tracker = .{},
    /// MSP/PSP lowest observed SP and high-water mark tracker.
    stack_hwm: stack_pointers.HighWater = .{},

    pub fn full(self: *const Active) bool {
        return self.depth == max;
    }

    /// False when the guard is reached; the caller holds the exception.
    pub fn push(self: *Active, entry: Entry) bool {
        if (self.full()) return false;
        self.stack[self.depth] = entry;
        self.depth += 1;
        return true;
    }

    pub fn pop(self: *Active) ?Entry {
        if (self.depth == 0) return null;
        self.depth -= 1;
        return self.stack[self.depth];
    }

    pub fn running(self: *const Active) ?Entry {
        return if (self.depth == 0) null else self.stack[self.depth - 1];
    }

    /// The handler that will be running after the innermost one returns.
    pub fn returningTo(self: *const Active) ?Entry {
        return if (self.depth < 2) null else self.stack[self.depth - 2];
    }
};

/// The group-priority half of `priority` under PRIGROUP: bits [prigroup:0]
/// are subpriority and drop out (ExecutionPriority, Armv8-M ARM B3.9).
pub fn group(priority: u8, prigroup: u3) u8 {
    const sub: u9 = (@as(u9, 2) << prigroup) - 1;
    return priority & ~@as(u8, @truncate(sub));
}

/// Effective preemption priority of `entry` under `prigroup`: NMI (-2) and
/// HardFault (-1) carry fixed negative priorities below all configurable ones.
pub fn effectivePriority(entry: Entry, prigroup: u3) i16 {
    return switch (entry.number) {
        2 => -2,
        3 => -1,
        else => @as(i16, group(entry.priority, prigroup)),
    };
}

/// The priority a pending exception's group priority must beat (be strictly
/// lower than) to preempt: the innermost active handler, boosted by BASEPRI
/// when it is non-zero, to 0 by PRIMASK, and to -1 by FAULTMASK. The handler
/// and BASEPRI count by group priority only.
pub fn executionPriority(active: *const Active, primask: u32, basepri: u32, faultmask: u32, prigroup: u3) i16 {
    var priority = lowest;
    if (active.running()) |inner| priority = @min(priority, effectivePriority(inner, prigroup));
    if (basepri & 0xFF != 0) priority = @min(priority, @as(i16, group(@truncate(basepri), prigroup)));
    if (primask & 1 != 0) priority = @min(priority, 0);
    if (faultmask & 1 != 0) priority = @min(priority, -1);
    return priority;
}

test "the stack pushes and pops innermost last, up to its guard" {
    var stack: test_active.Active = .{};
    try std.testing.expectEqual(@as(?test_active.Entry, null), stack.running());
    try std.testing.expect(stack.push(.{ .number = 14, .priority = 0xF0 }));
    try std.testing.expect(stack.push(.{ .number = 15, .priority = 0x80 }));
    try std.testing.expectEqual(@as(u9, 15), stack.running().?.number);
    try std.testing.expectEqual(@as(u9, 15), stack.pop().?.number);
    try std.testing.expectEqual(@as(u9, 14), stack.pop().?.number);
    try std.testing.expectEqual(@as(?test_active.Entry, null), stack.pop());
    for (0..test_active.Active.max) |_| {
        try std.testing.expect(stack.push(.{ .number = 16, .priority = 0 }));
    }
    try std.testing.expect(stack.full());
    try std.testing.expect(!stack.push(.{ .number = 17, .priority = 0 }));
}

test "execution priority follows the running handler and the masks" {
    var stack: test_active.Active = .{};
    try std.testing.expectEqual(test_active.lowest, test_active.executionPriority(&stack, 0, 0, 0, 0));
    _ = stack.push(.{ .number = 15, .priority = 0x80 });
    try std.testing.expectEqual(@as(i16, 0x80), test_active.executionPriority(&stack, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i16, 0x40), test_active.executionPriority(&stack, 0, 0x40, 0, 0));
    try std.testing.expectEqual(
        @as(i16, 0x80),
        test_active.executionPriority(&stack, 0, 0xC0, 0, 0),
    ); // BASEPRI below it changes nothing
    try std.testing.expectEqual(@as(i16, 0), test_active.executionPriority(&stack, 1, 0x40, 0, 0));
    try std.testing.expectEqual(@as(i16, -1), test_active.executionPriority(&stack, 1, 0x40, 1, 0));
}

test "PRIGROUP drops the subpriority bits from the handler and BASEPRI" {
    var stack: test_active.Active = .{};
    try std.testing.expect(stack.push(.{ .number = 16, .priority = 0x60 }));
    // PRIGROUP 5: bits [5:0] are subpriority, so 0x60 is group 0x40.
    try std.testing.expectEqual(@as(i16, 0x40), test_active.executionPriority(&stack, 0, 0, 0, 5));
    try std.testing.expectEqual(@as(i16, 0x40), test_active.executionPriority(&stack, 0, 0x7F, 0, 5));
    try std.testing.expectEqual(@as(i16, 0x60), test_active.executionPriority(&stack, 0, 0, 0, 0));
}

test "group keeps only the bits above PRIGROUP" {
    try std.testing.expectEqual(@as(u8, 0xA4), test_active.group(0xA5, 0));
    try std.testing.expectEqual(@as(u8, 0x80), test_active.group(0xA5, 5));
    try std.testing.expectEqual(@as(u8, 0x00), test_active.group(0xFF, 7));
}

test "NMI and HardFault carry fixed negative priorities and FAULTMASK does not weaken NMI" {
    var stack: test_active.Active = .{};
    try std.testing.expectEqual(@as(i16, -2), test_active.effectivePriority(.{ .number = 2, .priority = 0 }, 7));
    try std.testing.expectEqual(@as(i16, -1), test_active.effectivePriority(.{ .number = 3, .priority = 0 }, 7));
    try std.testing.expect(stack.push(.{ .number = 3, .priority = 0 }));
    try std.testing.expectEqual(@as(i16, -1), test_active.executionPriority(&stack, 0, 0, 0, 0));
    try std.testing.expect(stack.push(.{ .number = 2, .priority = 0 }));
    try std.testing.expectEqual(@as(i16, -2), test_active.executionPriority(&stack, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i16, -2), test_active.executionPriority(&stack, 1, 0x40, 1, 0));
}

const test_active = @This();
