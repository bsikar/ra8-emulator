//! The temperature sensor's factory calibration words, as memory.
//!
//! HUM Ch 55.2.2 p 3498-3499 puts TSCDR and TSCDR2 in the MRAM trim area at
//! 0x02C1_EDA0: TSCDR is the ADC code the die read at the high reference
//! (125 degC on the EK-RA8D2's part) and TSCDR2 the code at -40 degC. Only
//! the low 12 bits carry the code. The firmware's TSN driver reads both
//! with ordinary loads and converts a live sample with a two-point line.
//!
//! Nothing mapped that page, so adc_diag_tsn_demo stopped in
//! ra8_tsn_convert_to_milli_c on an unmapped read of 0x02C1_EDA0.
//!
//! The words seeded here pair with adc_scan.temperature_code (1800): the
//! firmware's integer maths turns that code into 26.000 degC, the same
//! plausible deterministic die the ADC model already promised. A page an
//! image already mapped keeps its bytes, the way mram/window.zig does.
const std = @import("std");

const Guest = @import("../../core/cpu/memory/guest/guest.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

pub const page: u32 = 0x1000;

/// Where the two words live.
pub const addr = struct {
    pub const tscdr: u32 = 0x02C1_EDA0;
    pub const tscdr2: u32 = 0x02C1_EDA4;
    pub const page_base: u32 = tscdr & ~(page - 1);
};

/// The seeded codes: high reference (125 degC) and low reference (-40 degC).
pub const code = struct {
    pub const high: u32 = 2790;
    pub const low: u32 = 1140;
};

/// Map the page and seed both words. Returns false and writes nothing when
/// something already mapped the page.
pub fn map(machine: Guest.Guest) Guest.Error!bool {
    machine.map(addr.page_base, page) catch return false;
    try machine.writeWord(addr.tscdr, code.high);
    try machine.writeWord(addr.tscdr2, code.low);
    return true;
}

const tsn_cal = @This();

const adc_scan = chip_root.periph.adc.scan;

test "map seeds both calibration words where adc_diag_tsn_demo stopped" {
    const core = try store_memory.open();
    defer store_memory.close(core);

    try std.testing.expect(try tsn_cal.map(core));
    try std.testing.expectEqual(tsn_cal.code.high, try core.readWord(0x02C1_EDA0));
    try std.testing.expectEqual(tsn_cal.code.low, try core.readWord(0x02C1_EDA4));
}

test "a page something already mapped keeps its bytes" {
    const core = try store_memory.open();
    defer store_memory.close(core);

    try core.map(tsn_cal.addr.page_base, tsn_cal.page);
    try core.writeWord(tsn_cal.addr.tscdr, 0x0000_0ABC);
    try std.testing.expect(!try tsn_cal.map(core));
    try std.testing.expectEqual(@as(u32, 0x0000_0ABC), try core.readWord(tsn_cal.addr.tscdr));
}

/// The firmware's two-point conversion (ra8_tsn_convert_to_milli_c), with
/// its constants: AVCC 3.3 V in uV, a 4096-code full scale, 125 / -40 degC.
fn milliC(raw: u32, hi: u32, lo: u32) i64 {
    const avcc: i64 = 3_300_000;
    const full: i64 = 4096;
    const v1 = @divTrunc(avcc * hi, full);
    const v2 = @divTrunc(avcc * lo, full);
    const vs = @divTrunc(avcc * raw, full);
    const t1: i64 = 125_000;
    const t2: i64 = -40_000;
    return @divTrunc((vs - v1) * (t1 - t2), v1 - v2) + t1;
}

test "the seed turns the modelled die code into 26 degC" {
    try std.testing.expect(tsn_cal.code.high & 0xFFF == tsn_cal.code.high);
    try std.testing.expect(tsn_cal.code.low & 0xFFF == tsn_cal.code.low);
    try std.testing.expect(tsn_cal.code.high != tsn_cal.code.low);
    const t = milliC(adc_scan.temperature_code, tsn_cal.code.high, tsn_cal.code.low);
    try std.testing.expectEqual(@as(i64, 26_000), t);
}
