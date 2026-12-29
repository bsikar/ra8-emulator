//! WDT1 CPU1 window watchdog bus adapter at 0x4020_2700 (HUM Ch 27,
//! ra8_hal/regs/wdt.zig). Reuses the `Wdt` register and timing model at
//! WDT1's base address with dedicated EventQueue IDs (`0x0B03`, `0x0B04`)
//! so arming WDT1 never cancels WDT0's queued events.
const std = @import("std");

const event_queue = @import("../time/event_queue.zig");
const periph = @import("../registry.zig");
const wdt = @import("wdt.zig");

const chip_root = @import("../../root.zig");

pub const win_base: u32 = 0x4020_2700;
pub const win_span: u32 = wdt.win_span;

pub const queue_id = struct {
    pub const wdt1: u16 = 0x0B03;
    pub const wdt1_window: u16 = 0x0B04;
};

pub fn arm(unit: *const wdt.Wdt, queue: *event_queue.EventQueue, now_ns: u64) event_queue.Error!void {
    _ = queue.cancel(queue_id.wdt1);
    _ = queue.cancel(queue_id.wdt1_window);
    const at = unit.underflowDueAt(now_ns) orelse return;
    try queue.schedule(at, queue_id.wdt1);
    const edges = unit.windowEdgesAt(now_ns);
    if (edges.opens_at orelse edges.closes_at) |edge| {
        try queue.schedule(edge, queue_id.wdt1_window);
    }
}

pub fn read(unit: *wdt.Wdt, address: u32, width: u3) u32 {
    return unit.read(wdt.win_base +% (address -% win_base), width);
}

pub fn write(unit: *wdt.Wdt, address: u32, width: u3, value: u32) void {
    unit.write(wdt.win_base +% (address -% win_base), width, value);
}

pub fn block(unit: *wdt.Wdt) periph.Block {
    return .{
        .name = "WDT1",
        .base = win_base,
        .size = win_span,
        .context = unit,
        .readFn = readThunk,
        .writeFn = writeThunk,
    };
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const unit: *wdt.Wdt = @ptrCast(@alignCast(context));
    return read(unit, address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const unit: *wdt.Wdt = @ptrCast(@alignCast(context));
    write(unit, address, width, value);
}

const TestBus = chip_root.periph.registry.Bus;

test "WDT1 answers at 0x4020_2700 independently of WDT0 at 0x4020_2600" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var w0 = wdt.Wdt.init();
    var w1 = wdt.Wdt.init();
    try bus.add(w0.block());
    try bus.add(block(&w1));

    bus.write(win_base + wdt.off.wdtcr, 2, wdt.controlWord(0, 1, 3, 3));
    bus.write(win_base + wdt.off.wdtrcr, 1, wdt.reset_control.rstirqs);
    bus.write(win_base + wdt.off.wdtrr, 1, wdt.refresh.first);
    bus.write(win_base + wdt.off.wdtrr, 1, wdt.refresh.second);

    try std.testing.expect(!w0.armed);
    try std.testing.expect(w1.armed);
    try std.testing.expectEqual(@as(u32, 1023), bus.read(win_base + wdt.off.wdtsr, 2));
    try std.testing.expectEqual(@as(u32, 0), bus.read(wdt.win_base + wdt.off.wdtsr, 2));

    for (0..w1.reload() + 1) |_| {
        w1.count();
    }
    try std.testing.expect(w1.reset_requested);
    try std.testing.expect(bus.read(win_base + wdt.off.wdtsr, 2) & wdt.status.undff != 0);
}

test "WDT1 arm schedules distinct EventQueue IDs without cancelling WDT0" {
    var queue: event_queue.EventQueue = .{};
    var w0 = wdt.Wdt.init();
    var w1 = wdt.Wdt.init();
    w0.write(wdt.win_base + wdt.off.wdtcr, 2, wdt.controlWord(0, 1, 3, 3));
    w0.write(wdt.win_base + wdt.off.wdtrr, 1, wdt.refresh.first);
    w0.write(wdt.win_base + wdt.off.wdtrr, 1, wdt.refresh.second);
    try w0.arm(&queue, 0);
    const w0_due = queue.next();
    try std.testing.expect(w0_due != null);
    // Arming an unarmed WDT1 must leave WDT0's due event intact.
    try arm(&w1, &queue, 0);
    try std.testing.expectEqual(w0_due, queue.next());
}
