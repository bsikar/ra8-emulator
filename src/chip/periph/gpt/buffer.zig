//! GTBER: the compare a channel takes up at the end of a cycle.
//!
//! GTBER sits at +0x40 (ra8_hal/regs/gpt.zig, `R_GPT0.GTBER`, "Buffer Enable").
//! Its CCRA field is bits 16..17 and its CCRB field is bits 18..19, and
//! setting the lower bit of a pair selects single-buffer operation: the value
//! firmware parked in the buffer register moves into the live compare at the
//! end of the counting cycle. That is ra8_hal/gpt.zig's `ra8_gpt_buffer_bits_t`
//! (`ra8_gpt_gtber_ccra_single` 0x0001_0000, `ra8_gpt_gtber_ccrb_single`
//! 0x0004_0000), citing HUM Ch 22.2.17 "GTBER" p 932..935. The buffer that
//! feeds GTCCRA is GTCCR[2] at +0x54 and the one that feeds GTCCRB is
//! GTCCR[3] at +0x58; the driver names them C and E (`ra8_gpt_ccr_idx_t`,
//! HUM Ch 22.2.20 "GTCCRA..F" p 938).
//!
//! The register was shadow storage here and both buffers were among the four
//! compare/capture words compare.zig deliberately left alone, so nothing
//! carried a parked value across. That is not a small gap: the HAL's only
//! runtime duty setter never touches the live register at all.
//! `ra8_gpt_duty_cycle_set` (ra8_hal/gpt.zig line 613) writes the new compare into
//! GTCCR[2] or GTCCR[3] and asserts the matching GTBER bit, and
//! `ra8_gpt_three_phase_set_duty` (line 833) does the same for all three
//! motor channels. Against the old model every one of those calls returned
//! success and changed nothing: GTCCRA kept the duty `ra8_gpt_init` gave it,
//! GTST.TCFA went on matching the old value forever, and a driver ramping a
//! motor read back a compare that never moved. The GPT file's own note said
//! a buffered duty "takes effect at once", which was the optimistic reading;
//! it never took effect.
//!
//! WHERE THE CYCLE ENDS. A saw's cycle ends where it wraps, a one-shot's at
//! the single peak that stops it, and a triangle's when it comes back to
//! zero, which is the whole up-and-down. The part is finer than that: HUM
//! distinguishes crest from trough transfer for the triangle modes, and
//! neither this tree nor ra8-firmware carries that table, so a triangle
//! reloads at the trough here and nothing pretends to know what the crest
//! variants do differently.
//!
//! THE PERIOD IS NOT HERE. GTPBR (+0x68) and the live GTPR are a pair of
//! their own and live in src/chip/periph/gpt/period.zig, which hands the parked
//! period over at the same cycle end this file hands the compares over. That
//! transfer is unconditional, because the HAL documents the reload with no
//! enable and no bit position for GTBER's period field exists in either
//! tree; the reasoning is in that file's header.
//!
//! NOT MODELLED, AND NOT GUESSED: double buffering, which is the upper bit of
//! each GTBER pair, so a pair selecting it gets the single-buffer transfer
//! rather than an invented two-deep queue; GTBER's dead-time buffer field and
//! GTPDBR (+0x6C), the period double buffer; and the buffer-transfer skipping
//! in GTITC, which nothing in either tree programs.

const std = @import("std");

const compare = @import("compare.zig");

const chip_root = @import("../../root.zig");

/// Where the register and its two buffers sit in a channel (ra8_hal/regs/gpt.zig).
pub const off = struct {
    pub const gtber: u32 = 0x40;
    /// GTCCR[2], the buffer GTCCRA reloads from.
    pub const buffer_a: u32 = 0x54;
    /// GTCCR[3], the buffer GTCCRB reloads from.
    pub const buffer_b: u32 = 0x58;
    pub const double_a: u32 = 0x5C;
    pub const double_b: u32 = 0x60;
};

/// GTBER's buffer-enable fields (ra8_hal/gpt.zig, HUM Ch 22.2.17 p 932..935).
pub const field = struct {
    const ccra: u32 = 0x0003_0000;
    pub const ccrb: u32 = 0x000C_0000;
    const ccra_single: u32 = 0x0001_0000;
    pub const ccra_double: u32 = 0x0002_0000;
    const ccrb_single: u32 = 0x0004_0000;
    pub const ccrb_double: u32 = 0x0008_0000;
};

/// Which compare a buffer belongs to. The same two sides compare.zig
/// names, so a caller never has to translate between the halves.
pub const Side = compare.Which;

/// One channel's buffer registers and the enable word that governs them.
pub const Buffers = struct {
    ber: u32 = 0,
    a: u32 = 0,
    b: u32 = 0,
    da: u32 = 0,
    db: u32 = 0,
    /// Transfers made, so an image that parks a duty and never completes a
    /// cycle is distinguishable from one that did.
    reloads: u32 = 0,

    /// Is this side's buffer enabled for the single-buffer transfer?
    pub fn single(self: *const Buffers, side: Side) bool {
        const bit = switch (side) {
            .a => field.ccra_single,
            .b => field.ccrb_single,
        };
        return self.ber & bit != 0;
    }

    pub fn value(self: *const Buffers, side: Side) u32 {
        return switch (side) {
            .a => self.a,
            .b => self.b,
        };
    }

    pub fn doubleEnabled(self: *const Buffers, side: Side) bool {
        return switch (side) {
            .a => (self.ber & field.ccra) == field.ccra_double or (self.ber & field.ccra) == field.ccra,
            .b => (self.ber & field.ccrb) == field.ccrb_double or (self.ber & field.ccrb) == field.ccrb,
        };
    }

    pub fn doubleValue(self: *const Buffers, side: Side) u32 {
        return switch (side) {
            .a => self.da,
            .b => self.db,
        };
    }

    pub fn setDouble(self: *Buffers, side: Side, new_value: u32) void {
        switch (side) {
            .a => self.da = new_value,
            .b => self.db = new_value,
        }
    }

    pub fn set(self: *Buffers, side: Side, new_value: u32) void {
        switch (side) {
            .a => self.a = new_value,
            .b => self.b = new_value,
        }
    }

    /// Value taken at cycle end; in double-buffer mode shifts double -> single.
    pub fn take(self: *Buffers, side: Side) ?u32 {
        if (!self.single(side) and !self.doubleEnabled(side)) return null;
        const out = self.value(side);
        if (self.doubleEnabled(side)) self.set(side, self.doubleValue(side));
        self.reloads +%= 1;
        return out;
    }

    pub fn quiet(self: *const Buffers) bool {
        return self.ber == 0 and self.reloads == 0;
    }
};

/// The buffer a channel-local offset belongs to, or null when the offset is
/// neither of the two.
pub fn whichDouble(local: u32) ?Side {
    if (local >= off.double_a and local < off.double_a + 4) return .a;
    if (local >= off.double_b and local < off.double_b + 4) return .b;
    return null;
}

pub fn which(local: u32) ?Side {
    if (local >= off.buffer_a and local < off.buffer_a + 4) return .a;
    if (local >= off.buffer_b and local < off.buffer_b + 4) return .b;
    return null;
}

const testing = std.testing;

const buf = chip_root.periph.gpt.buffer;

const test_compare = chip_root.periph.gpt.compare;

const gpt = chip_root.periph.gpt;

const md = chip_root.periph.gpt.mode;

const ch0 = gpt.win_base;

/// A GTCR word carrying a mode encoding and the start bit.
fn control(encoding: u32) u32 {
    return gpt.control.cst | (encoding << md.field.shift);
}

/// Run boundaries until `want` is set in GTST, or give up.
fn until(unit: *gpt.Gpt, want: u32, budget: usize) bool {
    for (0..budget) |_| {
        unit.tick();
        if (unit.read(ch0 + gpt.off.gtst, 4) & want != 0) return true;
    }
    return false;
}

test "a reset buffer set is empty and silent" {
    var set = buf.Buffers{};
    try testing.expect(set.quiet());
    try testing.expect(!set.single(.a));
    try testing.expect(!set.single(.b));
    try testing.expectEqual(@as(?u32, null), set.take(.a));
}

test "each side answers to its own GTBER bit" {
    var set = buf.Buffers{ .ber = buf.field.ccra_single };
    try testing.expect(set.single(.a));
    try testing.expect(!set.single(.b));
    set.ber = buf.field.ccrb_single;
    try testing.expect(!set.single(.a));
    try testing.expect(set.single(.b));
}

test "an enabled side hands its value over and counts the transfer" {
    var set = buf.Buffers{ .ber = buf.field.ccra_single };
    set.set(.a, 0x1234);
    try testing.expectEqual(@as(?u32, 0x1234), set.take(.a));
    try testing.expectEqual(@as(u32, 1), set.reloads);
    try testing.expect(!set.quiet());
}

test "a disabled side hands nothing over and counts nothing" {
    var set = buf.Buffers{};
    set.set(.b, 0x99);
    try testing.expectEqual(@as(?u32, null), set.take(.b));
    try testing.expectEqual(@as(u32, 0), set.reloads);
}

test "the two buffers keep their own values" {
    var set = buf.Buffers{ .ber = buf.field.ccra_single | buf.field.ccrb_single };
    set.set(.a, 7);
    set.set(.b, 9);
    try testing.expectEqual(@as(?u32, 7), set.take(.a));
    try testing.expectEqual(@as(?u32, 9), set.take(.b));
}

test "double buffering falls back to the single transfer rather than guessing" {
    const upper = buf.field.ccra & ~buf.field.ccra_single;
    var set = buf.Buffers{ .ber = upper };
    try testing.expect(!set.single(.a));
}

test "only the two buffer words belong to this file" {
    try testing.expectEqual(buf.Side.a, buf.which(buf.off.buffer_a).?);
    try testing.expectEqual(buf.Side.a, buf.which(buf.off.buffer_a + 3).?);
    try testing.expectEqual(buf.Side.b, buf.which(buf.off.buffer_b).?);
    try testing.expectEqual(@as(?buf.Side, null), buf.which(test_compare.off.gtccra));
    try testing.expectEqual(@as(?buf.Side, null), buf.which(0x5C));
}

test "GTBER and both buffers read back what was written" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + buf.off.buffer_a, 4, 0xDEAD);
    unit.write(ch0 + buf.off.buffer_b, 4, 0xBEEF);
    try testing.expectEqual(buf.field.ccra_single, unit.read(ch0 + buf.off.gtber, 4));
    try testing.expectEqual(@as(u32, 0xDEAD), unit.read(ch0 + buf.off.buffer_a, 4));
    try testing.expectEqual(@as(u32, 0xBEEF), unit.read(ch0 + buf.off.buffer_b, 4));
}

test "a parked compare does not disturb the live one before the cycle ends" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0xFFFF_FFFF);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    unit.tick();
    try testing.expectEqual(@as(u32, 0x1000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a saw takes the parked compare up at its wrap" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    try testing.expect(until(&unit, gpt.status.tcfpo, 8));
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a compare nobody buffered stays where firmware put it" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccrb, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_b, 4, 0x2000);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    try testing.expect(until(&unit, gpt.status.tcfpo, 8));
    try testing.expectEqual(@as(u32, 0x1000), unit.read(ch0 + test_compare.off.gtccrb, 4));
}

test "a triangle reloads at the trough, not at the peak" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + test_compare.off.gtccra, 4, 0x1000);
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x8000);
    unit.write(ch0 + gpt.off.gtcr, 4, control(4));
    try testing.expect(until(&unit, gpt.status.tcfpo, 16));
    try testing.expectEqual(@as(u32, 0x1000), unit.read(ch0 + test_compare.off.gtccra, 4));
    try testing.expect(until(&unit, gpt.status.tcfpu, 16));
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a reloaded compare is the one the next cycle matches against" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + buf.off.buffer_a, 4, 0x2000);
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    unit.write(ch0 + gpt.off.gtpr, 4, 0x4000);
    unit.write(ch0 + gpt.off.gtstr, 4, 1);
    unit.tick();
    // GTCCRA was zero, which is unarmed, so nothing can have matched yet.
    try testing.expectEqual(@as(u32, 0), unit.read(ch0 + gpt.off.gtst, 4) & gpt.status.tcfa);
    try testing.expect(until(&unit, gpt.status.tcfa, 16));
    try testing.expectEqual(@as(u32, 0x2000), unit.read(ch0 + test_compare.off.gtccra, 4));
}

test "a channel that only parked a duty is not quiet" {
    var unit = gpt.Gpt.init();
    try testing.expect(unit.quiet());
    unit.write(ch0 + buf.off.gtber, 4, buf.field.ccra_single);
    try testing.expect(!unit.quiet());
}

test "a narrow store lands on GTBER's own lane" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + buf.off.gtber + 2, 1, 0x05);
    try testing.expectEqual(@as(u32, 0x0005_0000), unit.read(ch0 + buf.off.gtber, 4));
    try testing.expect(unit.read(ch0 + buf.off.gtber, 4) & buf.field.ccra_single != 0);
}

test "GPT double-buffering shifts GTCCRD -> GTCCRC -> GTCCRA across cycles" {
    var bufs: Buffers = .{};
    bufs.ber = field.ccra_double;
    bufs.set(.a, 100);
    bufs.setDouble(.a, 250);
    try std.testing.expectEqual(@as(?u32, 100), bufs.take(.a));
    try std.testing.expectEqual(@as(u32, 250), bufs.value(.a));
    try std.testing.expectEqual(@as(?u32, 250), bufs.take(.a));
}
