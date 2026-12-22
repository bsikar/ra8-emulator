//! How far a stretch may reach while the core sleeps (RA8EMU-185, slice 1).
//!
//! A core in WFI or WFE with nothing to wake it ends its stretch at once
//! (src/chip/core/cpu/exception/sleep.zig), and the board then charges the whole
//! stretch to the clocks. What it still pays is a boundary every
//! `cadence.instructions`: fifty microseconds at a gigahertz, so a firmware
//! that sleeps a millisecond between SysTick ticks crosses twenty boundaries
//! to get there, and one that sleeps a second on an RTC alarm crosses twenty
//! thousand. Nothing can wake it before the nearest scheduled event, so the
//! stretch may run straight to that event instead.
//!
//! This is the arithmetic only. Who reports the core asleep and which events
//! count is the caller's: the SysTick edge and the board's event queue are
//! the two known today. An edge of zero is no edge. With no edge known, or
//! the core awake, the width is left as it was. It only ever widens, so a
//! narrower pace chosen elsewhere still has the final say when it applies
//! after this. It widens by whole stretches (RA8EMU-185, slice 4), so a run
//! with the skip crosses the same boundary grid as one without and its
//! output is the same.
const std = @import("std");

const Cpu = @import("cpu/cpu.zig").Cpu;

const chip_root = @import("../root.zig");
const Fake_mod = @import("cpu/exception/test_fake_source.zig");
const fixture = @import("cpu/exception/test_ram.zig");

/// Whether the core sleeps with nothing that could wake it at the start of
/// the next stretch. Unlike `sleep.wakes` it changes nothing: a WFE's event
/// register is read, never taken. Anything pending, masked or not, counts
/// as a reason to keep the normal width.
pub fn still(cpu: *Cpu) bool {
    const why = cpu.waiting orelse return false;
    if (why == .event and cpu.event) return false;
    const from = cpu.source orelse return false;
    const pending = from.winner(cpu.bus) catch return false;
    return pending == null;
}

/// Whether the core spins on a loop whose trips change nothing
/// (src/chip/core/cpu/park.zig, fixed_trip.zig) with nothing pending, so
/// only an interrupt the board raises at a boundary can move it, just as
/// for a core asleep in WFI (RA8EMU-1120). A fetch guard turns the skip
/// off, so the note it left is stale under one.
pub fn parked(cpu: *Cpu) bool {
    if (!cpu.trip.parked or cpu.waiting != null or cpu.fetch_guard != null) return false;
    const from = cpu.source orelse return false;
    const pending = from.winner(cpu.bus) catch return false;
    return pending == null;
}

/// The width the next stretch gets. `normal` is what the run would use
/// otherwise; `edges` are cycles until each known next event.
pub fn width(normal: u32, asleep: bool, edges: []const u64) u32 {
    if (!asleep or normal == 0) return normal;
    var nearest: u64 = 0;
    for (edges) |edge| {
        if (edge == 0) continue;
        if (nearest == 0 or edge < nearest) nearest = edge;
    }
    if (nearest <= normal) return normal;
    // Whole stretches only: the boundary lands where an unskipped run's
    // would, the first one at or after the edge, so skipping changes speed
    // and nothing else.
    const step: u64 = normal;
    const most: u64 = std.math.maxInt(u32) / step;
    const stretches = @min((nearest - 1) / step + 1, most);
    return @intCast(stretches * step);
}

const sleep_pace = @This();

const Fake = Fake_mod.Fake;

const wfi: u16 = 0xBF30;

const wfe: u16 = 0xBF20;

const nop: u16 = 0xBF00;

/// A core that ran `first` and then NOPs, with a source the test sets.
fn test_asleep(ram: *fixture.Ram, fake: *Fake, first: u16) !chip_root.core.cpu.cpu.Cpu {
    var at = fixture.code + 2;
    while (at < fixture.code + 0x40) : (at += 2) {
        ram.putHalf(at, nop);
    }
    ram.putHalf(fixture.code, first);
    var cpu = try fixture.boot(ram);
    cpu.source = fake.source();
    _ = cpu.run(10);
    return cpu;
}

test "an awake core keeps the width it had" {
    try std.testing.expectEqual(@as(u32, 50_000), sleep_pace.width(50_000, false, &.{1_000_000}));
}

test "a sleeping core with no edge known keeps the width it had" {
    try std.testing.expectEqual(@as(u32, 50_000), sleep_pace.width(50_000, true, &.{}));
    try std.testing.expectEqual(@as(u32, 50_000), sleep_pace.width(50_000, true, &.{ 0, 0 }));
}

test "a sleeping core reaches straight to the nearest edge" {
    try std.testing.expectEqual(@as(u32, 250_000), sleep_pace.width(50_000, true, &.{ 1_000_000, 0, 250_000 }));
}

test "an edge inside the width never narrows it" {
    try std.testing.expectEqual(@as(u32, 50_000), sleep_pace.width(50_000, true, &.{ 2_000, 1_000_000 }));
}

test "an edge past the counter's reach stops at the largest stretch" {
    try std.testing.expectEqual(@as(u32, 4_294_950_000), sleep_pace.width(50_000, true, &.{1 << 40}));
}

test "an edge between boundaries rounds up to the next whole stretch" {
    try std.testing.expectEqual(@as(u32, 300_000), sleep_pace.width(50_000, true, &.{260_000}));
    try std.testing.expectEqual(@as(u32, 250_000), sleep_pace.width(50_000, true, &.{250_000}));
}

test "a zero normal width returns zero without dividing by zero" {
    try std.testing.expectEqual(@as(u32, 0), sleep_pace.width(0, true, &.{1_000_000}));
    try std.testing.expectEqual(@as(u32, 0), sleep_pace.width(0, false, &.{1_000_000}));
    try std.testing.expectEqual(@as(u32, 0), sleep_pace.width(0, true, &.{}));
}

test "a max u64 edge saturates to the largest whole stretch" {
    try std.testing.expectEqual(std.math.maxInt(u32), sleep_pace.width(1, true, &.{std.math.maxInt(u64)}));
    try std.testing.expectEqual(@as(u32, 4_294_950_000), sleep_pace.width(50_000, true, &.{std.math.maxInt(u64)}));
}

test "a core in wfi with nothing pending is still" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, wfi);
    try std.testing.expect(sleep_pace.still(&cpu));
}

test "a pending exception, even a masked one, is not still" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, wfi);
    cpu.regs.primask = 1;
    fake.pending = .{ .number = 14, .priority = 0x80 };
    try std.testing.expect(!sleep_pace.still(&cpu));
}

test "a set event register keeps wfe from being still and is not taken" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, wfe);
    cpu.waiting = .event;
    cpu.event = true;
    try std.testing.expect(!sleep_pace.still(&cpu));
    try std.testing.expect(cpu.event);
}

test "an awake core is not still" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, nop);
    try std.testing.expect(!sleep_pace.still(&cpu));
}

test "a core parked on a loop with nothing pending reaches like a sleeping one" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, nop);
    try std.testing.expect(!sleep_pace.parked(&cpu));
    cpu.trip.parked = true;
    try std.testing.expect(sleep_pace.parked(&cpu));
}

test "a parked core with an exception pending keeps the normal width" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, nop);
    cpu.trip.parked = true;
    cpu.regs.primask = 1;
    fake.pending = .{ .number = 15, .priority = 0x80 };
    try std.testing.expect(!sleep_pace.parked(&cpu));
}

test "a park note on a core in wfi is left to still" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try test_asleep(&ram, &fake, wfi);
    cpu.trip.parked = true;
    try std.testing.expect(!sleep_pace.parked(&cpu));
    try std.testing.expect(sleep_pace.still(&cpu));
}
