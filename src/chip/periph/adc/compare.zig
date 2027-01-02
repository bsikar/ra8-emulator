//! ADC_B hardware window comparator evaluation (HUM Ch 53.2.2 / 53.2.11).
//!
//! Each conversion slot selects up to 8 compare tables via ADDOPCRBn.CMPTBLEm[23:16].
//! Tables enabled globally in ADCMPENR[7:0] compare the converted code against
//! ADCMPTBRt (low=[15:0], high=[31:16]) using the 2-bit mode in ADCMPMDR0/1:
//!   0: disabled
//!   1: inside window (low <= code <= high)
//!   2: outside window (code < low or code > high)
//!   3: greater than or equal to high (code >= high)

const std = @import("std");

const regs = @import("regs.zig");
const scan = @import("scan.zig");

/// Compare match mode encoded per table in ADCMPMDR0 (tables 0..3) and
/// ADCMPMDR1 (tables 4..7), 2 bits per 8-bit lane (ra8_hal/regs/adc_b.zig).
pub const Mode = enum(u2) {
    disabled = 0,
    inside = 1,
    outside = 2,
    greater_eq = 3,
};

/// Low and high threshold pair packed in ADCMPTBRn (low=[15:0], high=[31:16]).
pub const Bounds = struct {
    low: u16,
    high: u16,

    pub fn decode(word: u32) Bounds {
        return .{
            .low = @truncate(word & 0xFFFF),
            .high = @truncate(word >> 16),
        };
    }

    pub fn encode(low: u16, high: u16) u32 {
        return @as(u32, low) | (@as(u32, high) << 16);
    }
};

/// Extract the 2-bit match mode for compare table `table` (0..7).
pub fn modeForTable(mdr0: u32, mdr1: u32, table: usize) Mode {
    if (table >= regs.limits.cmp_tables) return .disabled;
    const word = if (table < 4) mdr0 else mdr1;
    const shift: u5 = @intCast((table % 4) * 8);
    const bits: u2 = @truncate((word >> shift) & 0x3);
    return @fromBackingInt(@intCast(bits));
}

/// Evaluate one compare table against `value`.
/// Uses signed 16-bit ordering when `unsigned == false` and the threshold span
/// crosses zero (`low > high` in unsigned representation, e.g. -100..+100).
pub fn matches(mode: Mode, value: u16, bounds: Bounds, unsigned: bool) bool {
    if (!unsigned and bounds.low > bounds.high) {
        const v: i16 = @bitCast(value);
        const lo: i16 = @bitCast(bounds.low);
        const hi: i16 = @bitCast(bounds.high);
        return switch (mode) {
            .disabled => false,
            .inside => v >= lo and v <= hi,
            .outside => v < lo or v > hi,
            .greater_eq => v >= hi,
        };
    }
    return switch (mode) {
        .disabled => false,
        .inside => value >= bounds.low and value <= bounds.high,
        .outside => value < bounds.low or value > bounds.high,
        .greater_eq => value >= bounds.high,
    };
}

/// Evaluate all enabled compare tables for one converted slot and return the
/// 8-bit bitmask of matched tables (bit `t` corresponds to ADCMPTBRt).
pub fn evaluate(
    value: u16,
    unsigned: bool,
    opcrb: u32,
    cmpenr: u32,
    mdr0: u32,
    mdr1: u32,
    tables: *const [regs.limits.cmp_tables]u32,
) u8 {
    const slot_mask: u8 = @truncate((opcrb & scan.opcrb.cmptblem_mask) >> scan.opcrb.cmptblem_shift);
    const global_mask: u8 = @truncate(cmpenr & regs.field.cmpen_all);
    const active = slot_mask & global_mask;
    if (active == 0) return 0;

    var hits: u8 = 0;
    for (0..regs.limits.cmp_tables) |t| {
        const bit = @as(u8, 1) << @intCast(t);
        if (active & bit == 0) continue;
        const mode = modeForTable(mdr0, mdr1, t);
        if (matches(mode, value, Bounds.decode(tables[t]), unsigned)) {
            hits |= bit;
        }
    }
    return hits;
}

test "modeForTable extracts each 2-bit field from ADCMPMDR0 and ADCMPMDR1" {
    const mdr0: u32 = (1 << 0) | (2 << 8) | (3 << 16) | (0 << 24);
    const mdr1: u32 = (3 << 0) | (1 << 8) | (2 << 16) | (1 << 24);
    try std.testing.expectEqual(Mode.inside, modeForTable(mdr0, mdr1, 0));
    try std.testing.expectEqual(Mode.outside, modeForTable(mdr0, mdr1, 1));
    try std.testing.expectEqual(Mode.greater_eq, modeForTable(mdr0, mdr1, 2));
    try std.testing.expectEqual(Mode.disabled, modeForTable(mdr0, mdr1, 3));
    try std.testing.expectEqual(Mode.greater_eq, modeForTable(mdr0, mdr1, 4));
    try std.testing.expectEqual(Mode.inside, modeForTable(mdr0, mdr1, 5));
    try std.testing.expectEqual(Mode.outside, modeForTable(mdr0, mdr1, 6));
    try std.testing.expectEqual(Mode.inside, modeForTable(mdr0, mdr1, 7));
    try std.testing.expectEqual(Mode.disabled, modeForTable(mdr0, mdr1, 8));
}

test "matches evaluates disabled, inside, outside, and greater_eq bounds inclusively" {
    const b = Bounds{ .low = 100, .high = 500 };
    try std.testing.expect(!matches(.disabled, 250, b, true));

    try std.testing.expect(!matches(.inside, 99, b, true));
    try std.testing.expect(matches(.inside, 100, b, true));
    try std.testing.expect(matches(.inside, 500, b, true));
    try std.testing.expect(!matches(.inside, 501, b, true));

    try std.testing.expect(matches(.outside, 99, b, true));
    try std.testing.expect(!matches(.outside, 100, b, true));
    try std.testing.expect(!matches(.outside, 500, b, true));
    try std.testing.expect(matches(.outside, 501, b, true));

    try std.testing.expect(!matches(.greater_eq, 499, b, true));
    try std.testing.expect(matches(.greater_eq, 500, b, true));
    try std.testing.expect(matches(.greater_eq, 1000, b, true));
}

test "matches honours signed 16-bit windows crossing zero when SIGNSEL is signed" {
    const neg_100: u16 = @bitCast(@as(i16, -100));
    const pos_100: u16 = @bitCast(@as(i16, 100));
    const b = Bounds{ .low = neg_100, .high = pos_100 };
    try std.testing.expect(matches(.inside, 0, b, false));
    try std.testing.expect(matches(.inside, @bitCast(@as(i16, -50)), b, false));
    try std.testing.expect(!matches(.inside, @bitCast(@as(i16, -200)), b, false));
    try std.testing.expect(matches(.outside, @bitCast(@as(i16, -200)), b, false));
}

test "evaluate gates tables by both ADDOPCRB.CMPTBLEm and ADCMPENR" {
    var tables: [regs.limits.cmp_tables]u32 = @splat(0);
    tables[0] = Bounds.encode(100, 300);
    tables[5] = Bounds.encode(100, 300);
    const mdr0: u32 = 1 << 0;
    const mdr1: u32 = 1 << 8;
    const opcrb: u32 = (@as(u32, (1 << 0) | (1 << 5))) << scan.opcrb.cmptblem_shift;

    try std.testing.expectEqual(@as(u8, 0), evaluate(200, true, opcrb, 0, mdr0, mdr1, &tables));
    try std.testing.expectEqual(@as(u8, 1 << 0), evaluate(200, true, opcrb, 1 << 0, mdr0, mdr1, &tables));
    try std.testing.expectEqual(
        @as(u8, (1 << 0) | (1 << 5)),
        evaluate(200, true, opcrb, (1 << 0) | (1 << 5), mdr0, mdr1, &tables),
    );
    try std.testing.expectEqual(@as(u8, 0), evaluate(400, true, opcrb, 0xFF, mdr0, mdr1, &tables));
}
