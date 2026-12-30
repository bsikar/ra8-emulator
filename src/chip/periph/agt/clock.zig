//! The AGT count source: what the counter counts, and how fast.
//!
//! AGTMR1 carries two fields (ra8_hal/regs/agt.zig, HUM Ch 24.2.5 p 1168): TMOD in
//! the low three bits, and TCK[2:0] at bit 4 selecting the clock the counter
//! decrements on. The header names four encodings and no others:
//!
//!   000b  PCLKB                 the undivided peripheral clock
//!   001b  PCLKB / 8
//!   011b  PCLKB / 2
//!   101b  AGT0's underflow      AGT1 only, the cascade pair
//!
//! AGTMR1 was a shadow byte here. Firmware wrote it, read it back, and the
//! counter stepped at one rate whatever it said, so a channel a driver had
//! deliberately slowed down underflowed exactly as often as an undivided one
//! and a cascaded AGT1 counted on its own instead of on AGT0.
//!
//! There is no absolute time in this model, so a divider cannot be a real
//! frequency. It is ORDERED instead, the way ulpt.zig already treats
//! ULPTMR2: the counts one chunk boundary stands for are scaled down by the
//! selected divider, so divide-by-eight really is eight times slower than
//! undivided and a period that fits in one boundary at PCLKB takes eight at
//! PCLKB/8. That ordering is what an image comparing two channels can see.
//!
//! NOT MODELLED, AND NOT GUESSED: the TCK encodings the header does not
//! name (010b, 100b, 110b, 111b, which on the part reach the subclock and
//! LOCO). An unnamed encoding counts undivided rather than being given an
//! invented divisor, and `name()` says it is unknown so the run does not
//! claim to have recognised it. AGTMR2's own CKS divider is not modelled
//! either: the header gives the register its offset and no field table, and
//! the driver writes it zero everywhere.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// The AGTMR1 fields (ra8_hal/regs/agt.zig).
pub const field = struct {
    const tmod: u8 = 0x07;
    const tck: u8 = 0x70;
};

/// The cascade pair: AGT1's TCK = 101b counts AGT0's underflows
/// (ra8_hal/regs/agt.zig `ra8_agt_cascade_channels_t`, HUM Ch 24.2.5 p 1168 note 6).
pub const cascade = struct {
    pub const low: usize = 0;
    pub const high: usize = 1;
};

/// The TCK encodings the header names, already shifted into place.
/// AGTMR2 (+0x0A) CKS[2:0] divider = 2^CKS (1..128, HUM Ch 24.2.6).
pub const off_mr2: u32 = 0x0A;

pub fn mr2Divider(agtmr2: u8) u32 {
    return @as(u32, 1) << @as(u3, @truncate(agtmr2 & 0x7));
}

pub fn stepWithMr2(undivided: u16, src: Source, agtmr2: u8) u16 {
    const base = step(undivided, src);
    if (base == 0) return 0;
    const div = mr2Divider(agtmr2);
    return @intCast(@max(@as(u32, 1), @as(u32, base) / div));
}

pub const Source = enum(u8) {
    pclkb = 0x00,
    pclkb_div8 = 0x10,
    pclkb_div2 = 0x30,
    agt0_underflow = 0x50,
    _,

    /// How many source edges one modelled count stands for. An encoding
    /// nobody named counts undivided rather than by an invented number.
    pub fn divider(self: Source) u16 {
        return switch (self) {
            .pclkb_div2 => 2,
            .pclkb_div8 => 8,
            else => 1,
        };
    }

    /// Whether this channel counts another channel's underflow instead of a
    /// clock, which is the one source that does not step on its own.
    pub fn cascaded(self: Source) bool {
        return self == .agt0_underflow;
    }

    pub fn name(self: Source) []const u8 {
        return switch (self) {
            .pclkb => "PCLKB",
            .pclkb_div8 => "PCLKB/8",
            .pclkb_div2 => "PCLKB/2",
            .agt0_underflow => "AGT0 underflow",
            _ => "unknown count source",
        };
    }
};

/// The source AGTMR1 selects. Only channel 1 can cascade, so the encoding
/// reads as undivided PCLKB anywhere else rather than silently parking a
/// channel that would then never count at all.
pub fn sourceOf(mr1: u8, channel: usize) Source {
    const selected: Source = @fromBackingInt(@intCast(mr1 & field.tck));
    if (selected.cascaded() and channel != cascade.high) return .pclkb;
    return selected;
}

/// The counts one chunk boundary stands for at this source. A divider never
/// scales the step away to nothing: the slowest channel still moves.
pub fn step(per_boundary: u16, source: Source) u16 {
    if (source.cascaded()) return 0;
    const divided = per_boundary / source.divider();
    return @max(1, divided);
}

/// Virtual ns until a counter at `count` underflows, with PCLKB at
/// `pclkb_hz` (RA8EMU-512). Reaching zero is not the underflow, the borrow
/// on the next count is, so it takes count + 1 counts, each `divider()`
/// PCLKB edges long. Rounded up, so the event never lands before the count
/// would have. A cascaded channel has no clock of its own and a stopped
/// PCLKB never counts: both answer null.
pub fn underflowInNs(count: u16, source: Source, pclkb_hz: u64) ?u64 {
    if (source.cascaded() or pclkb_hz == 0) return null;
    const edges: u128 = (@as(u128, count) + 1) * source.divider();
    const ns = (edges * ns_per_s + pclkb_hz - 1) / pclkb_hz;
    return @intCast(@min(ns, std.math.maxInt(u64)));
}

const ns_per_s: u64 = 1_000_000_000;

/// When a channel's next underflow is due on the virtual time base.
pub const sched = @import("sched.zig");

const clk = chip_root.periph.agt.clock;

const agt = chip_root.periph.agt;

const ch0 = agt.win_base;

const ch1 = agt.win_base + agt.stride;

const ch2 = agt.win_base + agt.stride * 2;

fn arm(unit: *agt.Agt, base: u32, mr1: u8, period: u16) void {
    unit.write(base + agt.off.mr1, 1, mr1);
    unit.write(base + agt.off.cnt, 2, period);
    unit.write(base + agt.off.cr, 1, agt.control.tstart);
}

test "the four named TCK encodings decode to their sources" {
    try std.testing.expectEqual(clk.Source.pclkb, clk.sourceOf(0x00, 0));
    try std.testing.expectEqual(clk.Source.pclkb_div8, clk.sourceOf(0x10, 0));
    try std.testing.expectEqual(clk.Source.pclkb_div2, clk.sourceOf(0x30, 0));
    try std.testing.expectEqual(clk.Source.agt0_underflow, clk.sourceOf(0x50, 1));
}

test "TMOD in the low bits does not disturb the source" {
    try std.testing.expectEqual(clk.Source.pclkb_div8, clk.sourceOf(0x10 | clk.field.tmod, 0));
}

test "an encoding nobody named counts undivided and says it is unknown" {
    const unnamed = clk.sourceOf(0x70, 0);
    try std.testing.expectEqual(@as(u16, 1), unnamed.divider());
    try std.testing.expectEqualStrings("unknown count source", unnamed.name());
}

test "cascade is channel 1's alone; anywhere else it reads as PCLKB" {
    try std.testing.expectEqual(clk.Source.pclkb, clk.sourceOf(0x50, 0));
    try std.testing.expectEqual(clk.Source.pclkb, clk.sourceOf(0x50, 4));
    try std.testing.expect(clk.sourceOf(0x50, clk.cascade.high).cascaded());
}

test "the dividers are the ones the header names" {
    try std.testing.expectEqual(@as(u16, 1), clk.Source.pclkb.divider());
    try std.testing.expectEqual(@as(u16, 2), clk.Source.pclkb_div2.divider());
    try std.testing.expectEqual(@as(u16, 8), clk.Source.pclkb_div8.divider());
}

test "a step is scaled down by the divider" {
    try std.testing.expectEqual(@as(u16, 0x0800), clk.step(0x0800, .pclkb));
    try std.testing.expectEqual(@as(u16, 0x0400), clk.step(0x0800, .pclkb_div2));
    try std.testing.expectEqual(@as(u16, 0x0100), clk.step(0x0800, .pclkb_div8));
}

test "a divider never scales the step away to nothing" {
    try std.testing.expectEqual(@as(u16, 1), clk.step(4, .pclkb_div8));
}

test "a cascaded channel has no step of its own" {
    try std.testing.expectEqual(@as(u16, 0), clk.step(0x0800, .agt0_underflow));
}

test "every source has a name" {
    try std.testing.expectEqualStrings("PCLKB", clk.Source.pclkb.name());
    try std.testing.expectEqualStrings("PCLKB/8", clk.Source.pclkb_div8.name());
    try std.testing.expectEqualStrings("PCLKB/2", clk.Source.pclkb_div2.name());
    try std.testing.expectEqualStrings("AGT0 underflow", clk.Source.agt0_underflow.name());
}

test "AGTMR1 reads back what was written, where dev answers zero" {
    var unit = agt.Agt.init();
    unit.write(ch2 + agt.off.mr1, 1, 0x13);
    try std.testing.expectEqual(@as(u32, 0x13), unit.read(ch2 + agt.off.mr1, 1));
}

test "a divided channel underflows less often than an undivided one" {
    var unit = agt.Agt.init();
    arm(&unit, ch0, 0x00, agt.step_per_tick * 8 - 1);
    arm(&unit, ch2, 0x10, agt.step_per_tick * 8 - 1);
    for (0..8) |_| {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].underflows);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[2].underflows);
}

test "the slower channel still moves" {
    var unit = agt.Agt.init();
    arm(&unit, ch2, 0x10, 0xFFFF);
    unit.tick();
    try std.testing.expect(unit.channels[2].counter < 0xFFFF);
}

test "divide by two is exactly half the step" {
    var unit = agt.Agt.init();
    arm(&unit, ch2, 0x30, 0xFFFF);
    unit.tick();
    try std.testing.expectEqual(@as(u16, 0xFFFF - agt.step_per_tick / 2), unit.channels[2].counter);
}

test "a cascaded AGT1 holds still while AGT0 has not underflowed" {
    var unit = agt.Agt.init();
    arm(&unit, ch0, 0x00, 0xFFFF);
    arm(&unit, ch1, 0x50, 4);
    unit.tick();
    try std.testing.expectEqual(@as(u16, 4), unit.channels[1].counter);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].cascaded_steps);
}

test "a cascaded AGT1 counts one for each AGT0 underflow" {
    var unit = agt.Agt.init();
    arm(&unit, ch0, 0x00, 0);
    arm(&unit, ch1, 0x50, 4);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].underflows);
    try std.testing.expectEqual(@as(u16, 3), unit.channels[1].counter);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[1].cascaded_steps);
}

test "a stopped cascade channel takes no underflow, and says so" {
    var unit = agt.Agt.init();
    arm(&unit, ch0, 0x00, 0);
    unit.write(ch1 + agt.off.mr1, 1, 0x50);
    unit.write(ch1 + agt.off.cnt, 2, 4);
    unit.tick();
    try std.testing.expectEqual(@as(u16, 4), unit.channels[1].counter);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].cascaded_steps);
    // The count does not move, but the underflow it missed is not silent:
    // the pair was started backwards and the 32-bit value is short by one.
    try std.testing.expectEqual(@as(u32, 1), unit.channels[1].dropped_cascade);
    try std.testing.expect(!unit.channels[1].quiet());
}

test "cascading is what the channel reports as its source" {
    var unit = agt.Agt.init();
    unit.write(ch1 + agt.off.mr1, 1, 0x50);
    try std.testing.expectEqual(clk.Source.agt0_underflow, unit.channels[1].source(1));
    try std.testing.expectEqual(clk.Source.pclkb, unit.channels[0].source(0));
}

test "an underflow is count + 1 counts away, each one divider of PCLKB edges" {
    // 100 MHz PCLKB is 10 ns an edge; a count of 9 underflows on the 10th.
    try std.testing.expectEqual(@as(?u64, 100), clk.underflowInNs(9, .pclkb, 100_000_000));
    try std.testing.expectEqual(@as(?u64, 200), clk.underflowInNs(9, .pclkb_div2, 100_000_000));
    try std.testing.expectEqual(@as(?u64, 800), clk.underflowInNs(9, .pclkb_div8, 100_000_000));
    // At zero the next count is the borrow.
    try std.testing.expectEqual(@as(?u64, 10), clk.underflowInNs(0, .pclkb, 100_000_000));
}

test "an underflow time rounds up, and a channel with no clock has none" {
    // 3 edges at 120 MHz is 25 ns exactly; 1 edge is 8.33 ns, rounded to 9.
    try std.testing.expectEqual(@as(?u64, 25), clk.underflowInNs(2, .pclkb, 120_000_000));
    try std.testing.expectEqual(@as(?u64, 9), clk.underflowInNs(0, .pclkb, 120_000_000));
    try std.testing.expectEqual(@as(?u64, null), clk.underflowInNs(5, .agt0_underflow, 120_000_000));
    try std.testing.expectEqual(@as(?u64, null), clk.underflowInNs(5, .pclkb, 0));
    // The full 16-bit span at PCLKB/8 does not overflow the arithmetic.
    try std.testing.expectEqual(@as(?u64, 65536 * 8 * 10), clk.underflowInNs(0xFFFF, .pclkb_div8, 100_000_000));
}

test "underflowInNs handles maxInt(u64) pclkb_hz without u64 overflow" {
    try std.testing.expectEqual(@as(?u64, 1), clk.underflowInNs(0xFFFF, .pclkb_div8, std.math.maxInt(u64)));
}
