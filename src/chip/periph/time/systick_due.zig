//! When each core's SysTick next wraps, in virtual nanoseconds
//! (RA8EMU-515, slice 3).
//!
//! A SysTick tick is a core clock cycle, and each core is clocked through
//! its own SCKDIVCR2 nibble, so the same CVR wraps at different times on
//! CPU0 and CPU1. A counter reaches zero on its CVR-th tick, or a full
//! period (RVR + 1 ticks) after it was left at zero (clocks.wrap,
//! RA8EMU-657), and that tick ends ticks * 1e9 / hz ns from now. The answer is rounded up to
//! the first whole nanosecond the wrap has happened by, the same instant
//! TimeBase.cyclesUntil counts to.
//!
//! The run already charges each core's SysTick its own instructions, and
//! CPU1's turn is sized by core_rate.turn, so this is a reading of where the
//! wrap falls, not a second clock: nothing here moves a counter or touches
//! the event queue.
const std = @import("std");

const clocks = @import("../clocks.zig");
const rate = @import("../sysclk/rate.zig");

const chip_root = @import("../../root.zig");

const ns_per_s: u64 = 1_000_000_000;

/// The three SysTick words that decide the next wrap.
pub const Counter = struct { csr: u32, rvr: u32, cvr: u32 };

/// The virtual ns of the next wrap of a counter on a core clocked at `hz`,
/// or null when it never wraps (disabled, a zero reload) or the rate is
/// unknown.
fn dueNs(counter: Counter, now_ns: u64, hz: u64) ?u64 {
    if (counter.csr & clocks.csr_enable == 0) return null;
    if (counter.rvr & clocks.counter_mask == 0) return null;
    if (hz == 0) return null;
    const cvr: u64 = counter.cvr & clocks.counter_mask;
    const ticks: u64 = if (cvr != 0) cvr else @as(u64, counter.rvr & clocks.counter_mask) + 1;
    return now_ns + divCeil(ticks * ns_per_s, hz);
}

/// The same, for `core` clocked from the tree `inputs` describes.
fn coreDueNs(inputs: rate.Inputs, core: rate.Core, counter: Counter, now_ns: u64) ?u64 {
    return dueNs(counter, now_ns, rate.coreHz(inputs, core) orelse return null);
}

fn divCeil(a: u64, b: u64) u64 {
    return a / b + @intFromBool(a % b != 0);
}

const due = @This();

const test_rate = chip_root.periph.sysclk.rate;

const TimeBase = chip_root.periph.clocks.timebase.TimeBase;

const Timer = chip_root.core.systick_bank.Timer;

const test_clocks = chip_root.periph.clocks;

const running = test_clocks.csr_enable | test_clocks.csr_tickint;

const quickstart_pll1 = test_rate.PllConfig{ .ccr = 0xFA02, .ccr2 = 0x451 };

fn tree(divcr2: u16) test_rate.Inputs {
    return .{ .source = .pll1, .divcr2 = divcr2, .pll1 = quickstart_pll1, .pll2 = .{} };
}

test "the bring-up dividers put the same counter's wrap four times later on CPU1" {
    // Armed as firmware arms it, CVR cleared: zero comes a full period in (RA8EMU-657).
    const counter = due.Counter{ .csr = running, .rvr = 999, .cvr = 0 };
    try std.testing.expectEqual(@as(?u64, 1_000), due.coreDueNs(tree(0x2020), .cpu0, counter, 0));
    try std.testing.expectEqual(@as(?u64, 4_000), due.coreDueNs(tree(0x2020), .cpu1, counter, 0));
}

test "different dividers on each core move each wrap with its own clock" {
    // CPU0 /2 at 500 MHz, CPU1 /4 at 250 MHz.
    const counter = due.Counter{ .csr = running, .rvr = 499, .cvr = 0 };
    try std.testing.expectEqual(@as(?u64, 5_000 + 1_000), due.coreDueNs(tree(0x0021), .cpu0, counter, 5_000));
    try std.testing.expectEqual(@as(?u64, 5_000 + 2_000), due.coreDueNs(tree(0x0021), .cpu1, counter, 5_000));
}

test "a disabled counter, a zero reload and an unpriced tree never wrap" {
    const off = due.Counter{ .csr = 0, .rvr = 99, .cvr = 99 };
    try std.testing.expectEqual(@as(?u64, null), due.dueNs(off, 0, 1_000_000_000));
    const empty = due.Counter{ .csr = running, .rvr = 0, .cvr = 0 };
    try std.testing.expectEqual(@as(?u64, null), due.dueNs(empty, 0, 1_000_000_000));
    const counter = due.Counter{ .csr = running, .rvr = 99, .cvr = 99 };
    const loco = test_rate.Inputs{ .source = .loco, .divcr2 = 0, .pll1 = .{}, .pll2 = .{} };
    try std.testing.expectEqual(@as(?u64, null), due.coreDueNs(loco, .cpu0, counter, 0));
}

/// Run a SysTick on a core clocked at `hz` up to its due time and check it
/// wraps exactly there: not one cycle sooner, and on the cycle it reaches it.
fn wrapsAtDue(hz: u64, start_ns: u64) !void {
    var timer = Timer{ .csr = running, .rvr = 2_499, .cvr = 1_234 };
    var base = TimeBase{};
    base.setRate(hz);
    base.base_ns = start_ns;
    const at = due.dueNs(.{ .csr = timer.csr, .rvr = timer.rvr, .cvr = timer.cvr }, base.now(), hz).?;
    const cycles = base.cyclesUntil(at);
    try std.testing.expectEqual(@as(u64, 0), timer.advance(@intCast(cycles - 1)));
    base.advance(cycles - 1);
    try std.testing.expect(base.now() < at);
    try std.testing.expectEqual(@as(u64, 1), timer.advance(1));
    base.advance(1);
    try std.testing.expectEqual(at, base.now());
    try std.testing.expect(timer.pending);
}

test "a core's SysTick wraps on the cycle that reaches its due time, both cores at the bring-up rates" {
    try wrapsAtDue(test_rate.coreHz(tree(0x2020), .cpu0).?, 0);
    try wrapsAtDue(test_rate.coreHz(tree(0x2020), .cpu1).?, 70_000);
    try wrapsAtDue(test_rate.coreHz(tree(0x0021), .cpu0).?, 12_345);
    try wrapsAtDue(test_rate.coreHz(tree(0x0021), .cpu1).?, 3);
}
