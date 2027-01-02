//! The AGT count source: what the counter counts, and how fast.
//!
//! AGTMR1 carries TMOD[2:0] and TCK[2:0] at bit 4 selecting the clock the
//! counter decrements on (HUM Ch 24.2.5):
//!
//!   000b  PCLKB                 the undivided peripheral clock
//!   001b  PCLKB / 8
//!   011b  PCLKB / 2
//!   100b  AGTLCLK               divided LOCO (32.768 kHz / 2^CKS)
//!   101b  AGT0's underflow      AGT1 only, the cascade pair
//!   110b  AGTSCLK               divided subclock (32.768 kHz / 2^CKS)
//!
//! AGTMR2.CKS[2:0] (+0x0A) selects the additional division ratio 1/1..1/128
//! (`1 << (mr2 & 7)`). Bus-clock-derived pacing (`stepForClock`,
//! `underflowInNsWithMr2`) combines the selected source frequency (PCLKB or
//! 32.768 kHz low-speed clock) with both AGTMR1.TCK and AGTMR2.CKS.
const std = @import("std");

const cadence = @import("../../core/cadence.zig");
const timebase = @import("../time/timebase.zig");

const chip_root = @import("../../root.zig");

/// Low-speed clock rate (LOCO / subclock) for AGTLCLK and AGTSCLK.
pub const low_freq_hz: u64 = 32_768;

/// The AGTMR1 and AGTMR2 fields (ra8_hal/regs/agt.zig, HUM Ch 24.2.5-6).
pub const field = struct {
    const tmod: u8 = 0x07;
    const tck: u8 = 0x70;
    pub const cks: u8 = 0x07;
};

/// The cascade pair: AGT1's TCK = 101b counts AGT0's underflows
/// (ra8_hal/regs/agt.zig `ra8_agt_cascade_channels_t`, HUM Ch 24.2.5 p 1168 note 6).
pub const cascade = struct {
    pub const low: usize = 0;
    pub const high: usize = 1;
};

/// The TCK encodings, already shifted into bits [6:4].
pub const Source = enum(u8) {
    pclkb = 0x00,
    pclkb_div8 = 0x10,
    pclkb_div2 = 0x30,
    agtlclk = 0x40,
    agt0_underflow = 0x50,
    agtsclk = 0x60,
    _,

    /// How many source edges one modelled count stands for from AGTMR1.TCK.
    /// An encoding nobody named counts undivided rather than by an invented number.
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

    /// Whether this source selects one of the 32.768 kHz low-speed clocks.
    pub fn lowSpeed(self: Source) bool {
        return self == .agtlclk or self == .agtsclk;
    }

    pub fn name(self: Source) []const u8 {
        return switch (self) {
            .pclkb => "PCLKB",
            .pclkb_div8 => "PCLKB/8",
            .pclkb_div2 => "PCLKB/2",
            .agtlclk => "AGTLCLK",
            .agt0_underflow => "AGT0 underflow",
            .agtsclk => "AGTSCLK",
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

/// Division factor selected by AGTMR2.CKS[2:0] (`1 << (mr2 & 7)` -> 1..128).
pub fn cksDivider(mr2: u8) u16 {
    const shift: u4 = @intCast(mr2 & field.cks);
    return @as(u16, 1) << shift;
}

/// Effective input clock frequency in Hz for `source` given bus `pclkb_hz`.
pub fn sourceHz(source: Source, pclkb_hz: u64) u64 {
    if (source.cascaded()) return 0;
    if (source.lowSpeed()) return low_freq_hz;
    return pclkb_hz;
}

/// Combined divider from AGTMR1.TCK and AGTMR2.CKS (0 when cascaded).
pub fn totalDivider(source: Source, mr2: u8) u32 {
    if (source.cascaded()) return 0;
    return @as(u32, source.divider()) * @as(u32, cksDivider(mr2));
}

/// The counts one chunk boundary stands for at this source. A divider never
/// scales the step away to nothing: the slowest channel still moves.
pub fn step(per_boundary: u16, source: Source) u16 {
    if (source.cascaded()) return 0;
    const divided = per_boundary / source.divider();
    return @max(1, divided);
}

/// Bus-clock-derived counts for one 50 us chunk boundary honoring both
/// AGTMR1.TCK and AGTMR2.CKS. Clamped to `[1, 0xFFFF]` for non-cascaded clocks
/// with a non-zero source frequency.
pub fn stepForClock(pclkb_hz: u64, source: Source, mr2: u8) u16 {
    if (source.cascaded()) return 0;
    const hz = sourceHz(source, pclkb_hz);
    const div = totalDivider(source, mr2);
    if (hz == 0 or div == 0) return 0;
    const boundary_ns: u128 = @as(u128, cadence.instructions) * ns_per_s / timebase.default_hz;
    const counts = (@as(u128, hz) * boundary_ns) / (@as(u128, ns_per_s) * @as(u128, div));
    return @intCast(@max(1, @min(counts, std.math.maxInt(u16))));
}

/// Virtual ns until a counter at `count` underflows, with PCLKB at `pclkb_hz`
/// and AGTMR2 = 0 (RA8EMU-512).
pub fn underflowInNs(count: u16, source: Source, pclkb_hz: u64) ?u64 {
    return underflowInNsWithMr2(count, source, 0, pclkb_hz);
}

/// Virtual ns until a counter at `count` underflows, honoring AGTMR1.TCK,
/// AGTMR2.CKS, and bus `pclkb_hz`. Reaching zero is not the underflow, the
/// borrow on the next count is, so it takes `count + 1` counts, rounded up.
pub fn underflowInNsWithMr2(count: u16, source: Source, mr2: u8, pclkb_hz: u64) ?u64 {
    const hz = sourceHz(source, pclkb_hz);
    const div = totalDivider(source, mr2);
    if (hz == 0 or div == 0) return null;
    const edges: u128 = (@as(u128, count) + 1) * @as(u128, div);
    const ns = (edges * ns_per_s + hz - 1) / hz;
    return @intCast(@min(ns, std.math.maxInt(u64)));
}

const ns_per_s: u64 = 1_000_000_000;

/// When a channel's next underflow is due on the virtual time base.
pub const sched = @import("sched.zig");

const clk = chip_root.periph.agt.clock;

const agt = chip_root.periph.agt;

const ch0 = agt.win_base;

const ch1 = agt.win_base + agt.stride;

fn arm(unit: *agt.Agt, base: u32, mr1: u8, period: u16) void {
    unit.write(base + agt.off.mr1, 1, mr1);
    unit.write(base + agt.off.cnt, 2, period);
    unit.write(base + agt.off.cr, 1, agt.control.tstart);
}

test "the named TCK encodings decode to their sources" {
    try std.testing.expectEqual(clk.Source.pclkb, clk.sourceOf(0x00, 0));
    try std.testing.expectEqual(clk.Source.pclkb_div8, clk.sourceOf(0x10, 0));
    try std.testing.expectEqual(clk.Source.pclkb_div2, clk.sourceOf(0x30, 0));
    try std.testing.expectEqual(clk.Source.agtlclk, clk.sourceOf(0x40, 0));
    try std.testing.expectEqual(clk.Source.agt0_underflow, clk.sourceOf(0x50, 1));
    try std.testing.expectEqual(clk.Source.agtsclk, clk.sourceOf(0x60, 0));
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
    try std.testing.expectEqual(@as(u16, 1), clk.cksDivider(0));
    try std.testing.expectEqual(@as(u16, 8), clk.cksDivider(3));
    try std.testing.expectEqual(@as(u16, 128), clk.cksDivider(7));
    try std.testing.expectEqual(@as(u32, 64), clk.totalDivider(.pclkb_div8, 3));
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
    try std.testing.expectEqual(@as(u16, 0), clk.stepForClock(40_960_000, .agt0_underflow, 0));
}

test "every source has a name" {
    try std.testing.expectEqualStrings("PCLKB", clk.Source.pclkb.name());
    try std.testing.expectEqualStrings("PCLKB/8", clk.Source.pclkb_div8.name());
    try std.testing.expectEqualStrings("PCLKB/2", clk.Source.pclkb_div2.name());
    try std.testing.expectEqualStrings("AGTLCLK", clk.Source.agtlclk.name());
    try std.testing.expectEqualStrings("AGT0 underflow", clk.Source.agt0_underflow.name());
    try std.testing.expectEqualStrings("AGTSCLK", clk.Source.agtsclk.name());
}

test "AGTMR1 and AGTMR2 read back what was written" {
    var unit = agt.Agt.init();
    unit.write(ch1 + agt.off.mr1, 1, 0x13);
    unit.write(ch1 + agt.off.mr2, 1, 0x05);
    try std.testing.expectEqual(@as(u32, 0x13), unit.read(ch1 + agt.off.mr1, 1));
    try std.testing.expectEqual(@as(u32, 0x05), unit.read(ch1 + agt.off.mr2, 1));
}

test "a divided channel underflows less often than an undivided one" {
    var unit = agt.Agt.init();
    arm(&unit, ch0, 0x00, agt.step_per_tick * 8 - 1);
    arm(&unit, ch1, 0x10, agt.step_per_tick * 8 - 1);
    for (0..8) |_| {
        unit.tick();
    }
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].underflows);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].underflows);
}

test "the slower channel still moves" {
    var unit = agt.Agt.init();
    arm(&unit, ch1, 0x10, 0xFFFF);
    unit.tick();
    try std.testing.expect(unit.channels[1].counter < 0xFFFF);
}

test "divide by two is exactly half the step" {
    var unit = agt.Agt.init();
    arm(&unit, ch1, 0x30, 0xFFFF);
    unit.tick();
    try std.testing.expectEqual(@as(u16, 0xFFFF - agt.step_per_tick / 2), unit.channels[1].counter);
}

test "AGTMR2.CKS scales stepForClock and underflowInNsWithMr2" {
    try std.testing.expectEqual(@as(u16, 2048), clk.stepForClock(40_960_000, .pclkb, 0));
    try std.testing.expectEqual(@as(u16, 512), clk.stepForClock(40_960_000, .pclkb, 2)); // /4
    try std.testing.expectEqual(@as(u16, 3000), clk.stepForClock(60_000_000, .pclkb, 0));
    try std.testing.expectEqual(@as(u16, 1), clk.stepForClock(60_000_000, .agtlclk, 0));

    // 100 MHz / (1 * 4) = 25 MHz -> 40 ns/count -> count 9 takes 10 * 40 = 400 ns.
    try std.testing.expectEqual(@as(?u64, 400), clk.underflowInNsWithMr2(9, .pclkb, 2, 100_000_000));
    // 32768 Hz / 32 = 1024 Hz -> 1024 counts = 1_000_000_000 ns exactly.
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), clk.underflowInNsWithMr2(1023, .agtsclk, 5, 60_000_000));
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
    arm(&unit, ch0, 0x00, agt.step_per_tick - 1);
    arm(&unit, ch1, 0x50, 4);
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].underflows);
    try std.testing.expectEqual(@as(u16, 3), unit.channels[1].counter);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[1].cascaded_steps);
}

test "a stopped cascade channel takes no underflow, and says so" {
    var unit = agt.Agt.init();
    arm(&unit, ch0, 0x00, agt.step_per_tick - 1);
    unit.write(ch1 + agt.off.mr1, 1, 0x50);
    unit.write(ch1 + agt.off.cnt, 2, 4);
    unit.tick();
    try std.testing.expectEqual(@as(u16, 4), unit.channels[1].counter);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].cascaded_steps);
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
