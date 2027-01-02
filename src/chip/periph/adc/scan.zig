//! What one A/D scan slot converts to: which group the slot belongs to, which
//! physical source it names, how ADDOPCRB/ADDOPCRC format and accumulate it,
//! and the code that source reports.
//!
//! The register window next door in adc.zig owns the addresses and the scan
//! machine; this file owns the arithmetic, so neither has to carry the other.
//! Every function here is pure: give it a register word and it tells you what
//! the converter would answer.
//!
//! There is no analog core behind any of this. A mid-scale input is the only
//! honest thing to report for a pin nothing drives, and the self-diagnosis
//! codes are the IDEAL result for the armed mode, which is to say a healthy
//! SAR. A stuck converter cannot be injected here and stays a bench test.

const std = @import("std");

/// ADCHCRn fields (HUM Ch 53.2.3.1 p 3335-3336).
pub const chcr = struct {
    /// SGSEL[4:0]: 0 = unassigned, 1..9 = scan group 0..8.
    const sgsel: u32 = 0x0000_001F;
    pub const sgsel_none: u32 = 0;
    pub const sgsel_base: u32 = 1;
    const sgsel_max: u32 = 9;
    /// CNVCS[14:8], the physical source the slot samples.
    const cnvcs_mask: u32 = 0x0000_7F00;
    pub const cnvcs_shift: u5 = 8;
};

/// ADDOPCRBn fields: AVEMD[1:0], ADC[11:8], and CMPTBLEm[23:16]
/// (HUM Ch 53.2.3.3; FSP R_ADC_B0_ADDOPCRB0).
pub const opcrb = struct {
    pub const avemd_mask: u32 = 0x0000_0003;
    pub const adc_mask: u32 = 0x0000_0F00;
    pub const adc_shift: u5 = 8;
    pub const cmptblem_mask: u32 = 0x00FF_0000;
    pub const cmptblem_shift: u5 = 16;
};

/// ADDOPCRCn fields: ADPRC[17:16] data format and SIGNSEL[20] sign format
/// (HUM Ch 53.2.3.4 p 3339-3340).
pub const opcrc = struct {
    const adprc_mask: u32 = 0x0003_0000;
    pub const adprc_shift: u5 = 16;
    pub const signsel_mask: u32 = 0x0010_0000;
    pub const signsel_shift: u5 = 20;

    /// True when SIGNSEL selects unsigned output (1), false for signed 2's complement (0).
    pub fn isUnsigned(word: u32) bool {
        return word & signsel_mask != 0;
    }
};

/// ADSGDCRn.DIAGVAL[2:0], the self-diagnosis mode armed for a group.
const sgdcr = struct {
    const diagval: u32 = 0x0000_0007;
};

/// ADDR / ADEXDR carry the code in DATA[15:0]; the bits above it are status.
pub const result = struct {
    pub const data: u32 = 0x0000_FFFF;
};

/// ADDOPCRBn.AVEMD[1:0] addition / averaging mode.
pub const AvgMode = enum(u2) {
    none = 0,
    add = 1,
    average = 2,
    reserved = 3,
};

/// Decode ADDOPCRBn.AVEMD[1:0].
pub fn avgMode(opcrb_word: u32) AvgMode {
    const bits: u2 = @truncate(opcrb_word & opcrb.avemd_mask);
    return @fromBackingInt(@intCast(bits));
}

/// Decode ADDOPCRBn.ADC[3:0] sample count (FSP `adc_b_add_avg_count_t`, HUM Ch 53.2.3.3).
/// Returns 1 when addition/averaging is off or the encoding is reserved.
pub fn sampleCount(opcrb_word: u32) u16 {
    const mode = avgMode(opcrb_word);
    if (mode == .none or mode == .reserved) return 1;
    const code: u4 = @truncate((opcrb_word & opcrb.adc_mask) >> opcrb.adc_shift);
    return switch (code) {
        0x0 => 1,
        0x1 => 2,
        0x2 => if (mode == .add) 3 else 4,
        0x3 => 4,
        0x4 => 8,
        0x5 => 16,
        0x6 => 32,
        0x7 => 64,
        0x8 => 128,
        0x9 => 256,
        0xA => 512,
        0xB => 1024,
        else => 1,
    };
}

/// ADPRC[1:0] data formats (HUM Ch 53.2.3.4 p 3339) and the half-full-scale
/// code each one reports for a mid-scale input.
pub const Format = enum(u2) {
    bits16 = 0,
    bits14 = 1,
    bits12 = 2,
    bits10 = 3,

    pub fn midscale(self: Format) u16 {
        return switch (self) {
            .bits16 => 0x8000,
            .bits14 => 0x2000,
            .bits12 => 0x0800,
            .bits10 => 0x0200,
        };
    }

    pub fn bits(self: Format) u5 {
        return switch (self) {
            .bits16 => 16,
            .bits14 => 14,
            .bits12 => 12,
            .bits10 => 10,
        };
    }

    pub fn mask(self: Format) u16 {
        return switch (self) {
            .bits16 => 0xFFFF,
            .bits14 => 0x3FFF,
            .bits12 => 0x0FFF,
            .bits10 => 0x03FF,
        };
    }

    pub fn maskCode(self: Format, code: u16) u16 {
        return code & self.mask();
    }
};

/// The internal sources. A CNVCS at or above `base` samples no pin: it routes
/// an on-chip source and reports through ADEXDR[CNVCS - base] rather than the
/// ordinary ADDR slot (HUM Ch 53.2.13.2 p 3391).
pub const ext = struct {
    pub const base: u32 = 0x60;
    pub const selfdiag: u32 = 0x60;
    pub const selfdiag_adc0: u32 = 0x60;
    pub const selfdiag_adc1: u32 = 0x61;
    pub const temperature: u32 = 0x64;
    pub const int_vref: u32 = 0x65;
    pub const vbatt_div6: u32 = 0x66;
    pub const dac0: u32 = 0x68;
    pub const dac1: u32 = 0x69;
};

/// The self-diagnosis modes and their ideal results (HUM Table 53.19 p 3412).
pub const diag = struct {
    pub const mode1: u32 = 0x4;
    pub const mode2: u32 = 0x5;
    pub const mode3: u32 = 0x6;

    pub const zero: u16 = 0x0000;
    pub const negative_full_scale: u16 = 0x8000;
    pub const positive_full_scale: u16 = 0x7FFF;
};

/// The die-temperature code. Paired with the factory calibration board
/// attach seeds at 0x02C1EDA0 (tsn_cal.zig), the two-point conversion
/// in the firmware's TSN driver maps this to 26 degrees, a plausible
/// deterministic die.
pub const temperature_code: u16 = 1800;

/// What any other internal source reports: a 12-bit half-scale sample.
pub const sample_code: u16 = 2048;

/// One configured slot, as ADCHCRn describes it.
pub const Slot = struct {
    /// Raw 5-bit SGSEL field (0 = unassigned, 1..9 = scan group 0..8).
    sgsel: u32,
    /// Decoded 0-based scan group (0..8), or null when unassigned or reserved.
    group: ?u32,
    source: u32,

    pub fn decode(word: u32) Slot {
        const raw = word & chcr.sgsel;
        const decoded: ?u32 = if (raw >= chcr.sgsel_base and raw <= chcr.sgsel_max)
            raw - chcr.sgsel_base
        else
            null;
        return .{
            .sgsel = raw,
            .group = decoded,
            .source = (word & chcr.cnvcs_mask) >> chcr.cnvcs_shift,
        };
    }

    /// True when the source is an on-chip one, which reports through ADEXDR.
    pub fn internal(self: Slot) bool {
        return self.source >= ext.base;
    }

    /// The ADEXDR index this source answers on. Only meaningful for an
    /// internal source, so the caller asks `internal` first.
    pub fn extIndex(self: Slot) u32 {
        return self.source - ext.base;
    }
};

/// The data format a slot's ADDOPCRCn word selects.
pub fn format(opcrc_word: u32) Format {
    const code: u2 = @truncate((opcrc_word & opcrc.adprc_mask) >> opcrc.adprc_shift);
    return @fromBackingInt(@intCast(code));
}

/// The ideal 16-bit signed result for an armed self-diagnosis mode. Anything
/// that is not mode 2 or mode 3, including the mode-off encoding, drives zero.
fn selfDiagnosis(diagval: u32) u16 {
    return selfDiagnosisFormatted(diagval, .bits16, false);
}

/// Ideal self-diagnosis code formatted for `fmt` (ADPRC) and `unsigned` (SIGNSEL)
/// per RA8D2 HUM Table 53.19:
/// - Signed (SIGNSEL = 0): mode1 = 0, mode2 = -FS (sign-extended to 16b), mode3 = +FS.
/// - Unsigned (SIGNSEL = 1): mode1 = midscale (Vref/2), mode2 = 0, mode3 = full-scale mask.
pub fn selfDiagnosisFormatted(diagval: u32, fmt: Format, unsigned: bool) u16 {
    const mode = diagval & sgdcr.diagval;
    if (unsigned) {
        return switch (mode) {
            diag.mode1 => fmt.midscale(),
            diag.mode2 => diag.zero,
            diag.mode3 => fmt.mask(),
            else => diag.zero,
        };
    }
    return switch (mode) {
        diag.mode2 => switch (fmt) {
            .bits16 => 0x8000,
            .bits14 => 0xE000,
            .bits12 => 0xF800,
            .bits10 => 0xFE00,
        },
        diag.mode3 => switch (fmt) {
            .bits16 => 0x7FFF,
            .bits14 => 0x1FFF,
            .bits12 => 0x07FF,
            .bits10 => 0x01FF,
        },
        else => diag.zero,
    };
}

/// What an internal source reports, given the group's self-diagnosis mode.
pub fn internalValue(source: u32, diagval: u32) u16 {
    return internalValueFormatted(source, diagval, .bits16, false);
}

/// Format- and sign-aware internal source resolution (supports ADC0/ADC1 self-diag).
pub fn internalValueFormatted(source: u32, diagval: u32, fmt: Format, unsigned: bool) u16 {
    return switch (source) {
        ext.selfdiag_adc0, ext.selfdiag_adc1 => selfDiagnosisFormatted(diagval, fmt, unsigned),
        ext.temperature => temperature_code,
        else => sample_code,
    };
}

const scan = @This();

test "a slot word decodes 1-based SGSEL into its group and its source" {
    const slot = scan.Slot.decode(0x0000_0504);
    try std.testing.expectEqual(@as(u32, 4), slot.sgsel);
    try std.testing.expectEqual(@as(?u32, 3), slot.group);
    try std.testing.expectEqual(@as(u32, 5), slot.source);
    try std.testing.expect(!slot.internal());
}

test "SGSEL zero is unassigned and SGSEL one through nine map to groups zero through eight" {
    try std.testing.expectEqual(@as(?u32, null), scan.Slot.decode(0x0000_0000).group);
    try std.testing.expectEqual(@as(?u32, 0), scan.Slot.decode(0x0000_0001).group);
    try std.testing.expectEqual(@as(?u32, 8), scan.Slot.decode(0x0000_0009).group);
    try std.testing.expectEqual(@as(?u32, null), scan.Slot.decode(0x0000_000A).group);
}

test "a source at or above the extended base is an on-chip one" {
    const slot = scan.Slot.decode(0x0000_6409);
    try std.testing.expect(slot.internal());
    try std.testing.expectEqual(@as(?u32, 8), slot.group);
    try std.testing.expectEqual(@as(u32, 4), slot.extIndex());
}

test "the source field stops at seven bits and reserved SGSEL decodes as null" {
    const slot = scan.Slot.decode(0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x7F), slot.source);
    try std.testing.expectEqual(@as(u32, 0x1F), slot.sgsel);
    try std.testing.expectEqual(@as(?u32, null), slot.group);
}

test "each data format reports its own half scale" {
    try std.testing.expectEqual(@as(u16, 0x8000), scan.Format.bits16.midscale());
    try std.testing.expectEqual(@as(u16, 0x2000), scan.Format.bits14.midscale());
    try std.testing.expectEqual(@as(u16, 0x0800), scan.Format.bits12.midscale());
    try std.testing.expectEqual(@as(u16, 0x0200), scan.Format.bits10.midscale());
}

test "ADPRC picks the format out of bits seventeen and sixteen" {
    try std.testing.expectEqual(scan.Format.bits16, scan.format(0x0000_0000));
    try std.testing.expectEqual(scan.Format.bits14, scan.format(0x0001_0000));
    try std.testing.expectEqual(scan.Format.bits12, scan.format(0x0002_0000));
    try std.testing.expectEqual(scan.Format.bits10, scan.format(0x0003_0000));
}

test "the bits around ADPRC do not change the format" {
    try std.testing.expectEqual(scan.Format.bits12, scan.format(0xFFFC_FFFF | 0x0002_0000));
}

test "self diagnosis reports the ideal for the armed mode" {
    try std.testing.expectEqual(scan.diag.zero, scan.selfDiagnosis(scan.diag.mode1));
    try std.testing.expectEqual(scan.diag.negative_full_scale, scan.selfDiagnosis(scan.diag.mode2));
    try std.testing.expectEqual(scan.diag.positive_full_scale, scan.selfDiagnosis(scan.diag.mode3));
}

test "self diagnosis adapts to ADPRC precision and SIGNSEL polarity" {
    try std.testing.expectEqual(@as(u16, 0x0800), scan.selfDiagnosisFormatted(scan.diag.mode1, .bits12, true));
    try std.testing.expectEqual(@as(u16, 0x0000), scan.selfDiagnosisFormatted(scan.diag.mode2, .bits12, true));
    try std.testing.expectEqual(@as(u16, 0x0FFF), scan.selfDiagnosisFormatted(scan.diag.mode3, .bits12, true));

    try std.testing.expectEqual(@as(u16, 0x0000), scan.selfDiagnosisFormatted(scan.diag.mode1, .bits12, false));
    try std.testing.expectEqual(@as(u16, 0xF800), scan.selfDiagnosisFormatted(scan.diag.mode2, .bits12, false));
    try std.testing.expectEqual(@as(u16, 0x07FF), scan.selfDiagnosisFormatted(scan.diag.mode3, .bits12, false));

    try std.testing.expectEqual(@as(u16, 0xFE00), scan.selfDiagnosisFormatted(scan.diag.mode2, .bits10, false));
    try std.testing.expectEqual(@as(u16, 0x01FF), scan.selfDiagnosisFormatted(scan.diag.mode3, .bits10, false));
}

test "ADDOPCRB decodes addition/averaging mode and oversampling sample count" {
    try std.testing.expectEqual(scan.AvgMode.none, scan.avgMode(0));
    try std.testing.expectEqual(@as(u16, 1), scan.sampleCount(0x0000_0500));

    try std.testing.expectEqual(scan.AvgMode.add, scan.avgMode(1));
    try std.testing.expectEqual(@as(u16, 2), scan.sampleCount(1 | (1 << scan.opcrb.adc_shift)));
    try std.testing.expectEqual(@as(u16, 3), scan.sampleCount(1 | (2 << scan.opcrb.adc_shift)));
    try std.testing.expectEqual(@as(u16, 4), scan.sampleCount(1 | (3 << scan.opcrb.adc_shift)));
    try std.testing.expectEqual(@as(u16, 16), scan.sampleCount(1 | (5 << scan.opcrb.adc_shift)));
    try std.testing.expectEqual(@as(u16, 1024), scan.sampleCount(1 | (0xB << scan.opcrb.adc_shift)));

    try std.testing.expectEqual(scan.AvgMode.average, scan.avgMode(2));
    try std.testing.expectEqual(@as(u16, 4), scan.sampleCount(2 | (2 << scan.opcrb.adc_shift)));
    try std.testing.expectEqual(@as(u16, 64), scan.sampleCount(2 | (7 << scan.opcrb.adc_shift)));
    try std.testing.expectEqual(@as(u16, 1), scan.sampleCount(2 | (0xF << scan.opcrb.adc_shift)));
}

test "an unarmed or unknown diagnosis mode drives zero" {
    try std.testing.expectEqual(scan.diag.zero, scan.selfDiagnosis(0));
    try std.testing.expectEqual(scan.diag.zero, scan.selfDiagnosis(7));
}

test "only DIAGVAL's three bits pick the mode" {
    try std.testing.expectEqual(scan.diag.positive_full_scale, scan.selfDiagnosis(0xFFFF_FFF6));
}

test "the temperature sensor has its own code" {
    try std.testing.expectEqual(scan.temperature_code, scan.internalValue(scan.ext.temperature, 0));
}

test "both ADC0 and ADC1 self diagnosis sources follow the group's mode" {
    try std.testing.expectEqual(
        scan.diag.negative_full_scale,
        scan.internalValue(scan.ext.selfdiag_adc0, scan.diag.mode2),
    );
    try std.testing.expectEqual(
        scan.diag.positive_full_scale,
        scan.internalValue(scan.ext.selfdiag_adc1, scan.diag.mode3),
    );
}

test "any other internal source reports a mid scale sample" {
    try std.testing.expectEqual(scan.sample_code, scan.internalValue(scan.ext.int_vref, 0));
    try std.testing.expectEqual(scan.sample_code, scan.internalValue(0x70, 0));
}
