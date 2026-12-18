//! Exception entry and return for `--trace-rtos` (RA8EMU-224).
//!
//! The NVIC model counts every handler it enters (`taken`) and every return
//! (`returned`), and keeps the active exceptions as a stack. Both happen
//! between instructions, so reading those counters before each instruction
//! sees every one. A return that goes straight into another handler (a tail
//! chain) moves both counters at once; it is read as the return and then
//! the entry, which is the order they happened in. Two entries between the
//! same pair of instructions show as one, the innermost.
//!
//! This file reads the model's counters and nothing else, so the
//! watcher needs nothing from the core.
const std = @import("std");

const nvic = @import("ra8_chip").periph.nvic;
const rtos_trace = @import("trace.zig");
const test_hook = @import("hook.zig");

pub const Nvic = nvic.Nvic;

pub const Watcher = struct {
    controller: *const nvic.Nvic,
    taken: u64 = 0,
    returned: u64 = 0,
    /// Exceptions seen entered and not yet returned from, innermost last.
    open: [nvic.Nvic.max_nesting]u16 = undefined,
    depth: usize = 0,

    /// Start from where the controller is now, so nothing before is traced.
    pub fn start(controller: *const nvic.Nvic) Watcher {
        return .{ .controller = controller, .taken = controller.taken, .returned = controller.returned };
    }

    /// Record whatever the controller entered or returned from since the
    /// last look. A return this watcher never saw entered reads as 0.
    pub fn observe(self: *Watcher, trace: *rtos_trace.Trace, core: u1, when: u64) void {
        const now = self.controller;
        while (self.returned < now.returned) : (self.returned += 1) {
            var number: u16 = 0;
            if (self.depth > 0) {
                self.depth -= 1;
                number = self.open[self.depth];
            }
            trace.exception(core, when, .leave, number);
        }
        if (self.taken == now.taken) return;
        self.taken = now.taken;
        if (now.depth == 0) return;
        const number = now.active[now.depth - 1].number;
        if (self.depth < self.open.len) {
            self.open[self.depth] = number;
            self.depth += 1;
        }
        trace.exception(core, when, .enter, number);
    }
};

/// The architecture's name for an exception number, or null for an IRQ or
/// a reserved number, which are printed by number.
pub fn label(number: u16) ?[]const u8 {
    return switch (number) {
        1 => "Reset",
        2 => "NMI",
        3 => "HardFault",
        4 => "MemManage",
        5 => "BusFault",
        6 => "UsageFault",
        7 => "SecureFault",
        11 => "SVCall",
        12 => "DebugMonitor",
        14 => "PendSV",
        15 => "SysTick",
        else => null,
    };
}

const rtos_hook = test_hook;
const isr = rtos_hook.isr;

fn test_enter(controller: *isr.Nvic, number: u16) void {
    controller.active[controller.depth] = .{ .number = number, .priority = 0xFF };
    controller.depth += 1;
    controller.taken += 1;
}

fn test_leave(controller: *isr.Nvic) void {
    controller.depth -= 1;
    controller.returned += 1;
}

test "nothing entered before the watch started is traced" {
    var controller = isr.Nvic{};
    test_enter(&controller, 15);
    test_leave(&controller);
    var watcher = isr.Watcher.start(&controller);
    var trace = rtos_trace.Trace{};
    watcher.observe(&trace, 0, 1);
    try std.testing.expectEqual(@as(usize, 0), trace.list().len);
}

test "an entry and its return are two events with the exception number" {
    var controller = isr.Nvic{};
    var watcher = isr.Watcher.start(&controller);
    var trace = rtos_trace.Trace{};
    test_enter(&controller, 15);
    watcher.observe(&trace, 0, 4);
    watcher.observe(&trace, 0, 4);
    test_leave(&controller);
    watcher.observe(&trace, 0, 5);
    const got = trace.list();
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(rtos_trace.Kind.enter, got[0].kind);
    try std.testing.expectEqual(@as(u16, 15), got[0].exception);
    try std.testing.expectEqual(@as(u64, 4), got[0].when);
    try std.testing.expectEqual(rtos_trace.Kind.leave, got[1].kind);
    try std.testing.expectEqual(@as(u16, 15), got[1].exception);
}

test "a tail chain reads as the return, then the next entry" {
    var controller = isr.Nvic{};
    var watcher = isr.Watcher.start(&controller);
    var trace = rtos_trace.Trace{};
    test_enter(&controller, 15);
    watcher.observe(&trace, 0, 1);
    test_leave(&controller);
    test_enter(&controller, 14);
    watcher.observe(&trace, 0, 2);
    const got = trace.list();
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqual(rtos_trace.Kind.leave, got[1].kind);
    try std.testing.expectEqual(@as(u16, 15), got[1].exception);
    try std.testing.expectEqual(rtos_trace.Kind.enter, got[2].kind);
    try std.testing.expectEqual(@as(u16, 14), got[2].exception);
}

test "a nested entry returns innermost first" {
    var controller = isr.Nvic{};
    var watcher = isr.Watcher.start(&controller);
    var trace = rtos_trace.Trace{};
    test_enter(&controller, 14);
    watcher.observe(&trace, 0, 1);
    test_enter(&controller, 16 + 3);
    watcher.observe(&trace, 0, 2);
    test_leave(&controller);
    watcher.observe(&trace, 0, 3);
    test_leave(&controller);
    watcher.observe(&trace, 0, 4);
    const got = trace.list();
    try std.testing.expectEqual(@as(u16, 19), got[2].exception);
    try std.testing.expectEqual(@as(u16, 14), got[3].exception);
}

test "names: system exceptions by name, IRQs by number" {
    try std.testing.expectEqualStrings("PendSV", isr.label(14).?);
    try std.testing.expectEqualStrings("SysTick", isr.label(15).?);
    try std.testing.expect(isr.label(19) == null);
}
