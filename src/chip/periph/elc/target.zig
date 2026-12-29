//! ELC ELSR[n] peripheral target table (RA8D2/RA8P1 HUM Table 19.2 & RA8E1, RA8EMU-1588).
//!
//! Maps each ELSR[n] slot index to the downstream peripheral action it triggers
//! when ELCR.ELCON is set and an event matching ELSR[n].ELS arrives.
//!
//! RA8D2 / RA8P1 (R01UH1065EJ0130 Table 19.2, pp. 820-821):
//!   ELSR0..7   -> GPT (A..H) (ELC_GPTA..ELC_GPTH)
//!   ELSR12..13 -> DAC12 ch 0..1 (ELC_DA0..ELC_DA1)
//!   ELSR14..17 -> PORT1..PORT4 (ELC_PORT1..ELC_PORT4)
//!   ELSR19..24 -> ADC16HA0..C0, ADC16HA1..C1 (ELC_HAD00..12 -> ADTRGELCn.TRGELC0..5)
//!   ELSR25..27 -> ADC16HA2..C2 (ELC_HAD20..22)
//!   ELSR30     -> I3C (ELC_I3C)
//!   ELSR31..32 -> ESWM (ELC_GPTP0..1)
//!   ELSR33..36 -> POEG group A..D shutoff trigger (above Table 19.2's ELSR32)
//!
//! RA8E1 differences:
//!   ELSR8..11  -> ADC0/ADC0_B/ADC1/ADC1_B scan group triggers (0..3)

const std = @import("std");

pub const Profile = enum {
    ra8d2,
    ra8e1,
};

/// Canonical ELSR[n] slot indices.
pub const slot = struct {
    pub const gpt_a: usize = 0;
    pub const gpt_b: usize = 1;
    pub const gpt_c: usize = 2;
    pub const gpt_d: usize = 3;
    pub const gpt_e: usize = 4;
    pub const gpt_f: usize = 5;
    pub const gpt_g: usize = 6;
    pub const gpt_h: usize = 7;
    pub const ra8e1_adc0: usize = 8;
    pub const ra8e1_adc0_b: usize = 9;
    pub const ra8e1_adc1: usize = 10;
    pub const ra8e1_adc1_b: usize = 11;
    pub const dac0: usize = 12;
    pub const dac1: usize = 13;
    pub const port1: usize = 14;
    pub const port2: usize = 15;
    pub const port3: usize = 16;
    pub const port4: usize = 17;
    pub const adc_a0: usize = 19;
    pub const adc_b0: usize = 20;
    pub const adc_c0: usize = 21;
    pub const adc_a1: usize = 22;
    pub const adc_b1: usize = 23;
    pub const adc_c1: usize = 24;
    pub const adc_a2: usize = 25;
    pub const adc_b2: usize = 26;
    pub const adc_c2: usize = 27;
    pub const i3c: usize = 30;
    pub const eswm_gptp0: usize = 31;
    pub const eswm_gptp1: usize = 32;
    pub const poeg_a: usize = 33;
    pub const poeg_b: usize = 34;
    pub const poeg_c: usize = 35;
    pub const poeg_d: usize = 36;
};

/// Downstream peripheral action behind one ELSR[n] slot.
pub const Target = union(enum) {
    gpt: u3,
    adc: u4,
    dac: u1,
    ioport: u4,
    poeg: u2,
    i3c,
    eswm_gptp: u1,
};

/// Resolve an ELSR[n] index for `profile` into a concrete peripheral target.
pub fn resolve(profile: Profile, index: u8) ?Target {
    if (index <= slot.gpt_h) return .{ .gpt = @intCast(index) };
    if (index >= slot.dac0 and index <= slot.dac1) return .{ .dac = @intCast(index - slot.dac0) };
    if (index >= slot.port1 and index <= slot.port4) return .{ .ioport = @intCast(1 + index - slot.port1) };
    if (index >= slot.poeg_a and index <= slot.poeg_d) return .{ .poeg = @intCast(index - slot.poeg_a) };
    return resolveProfileSpecific(profile, index);
}

fn resolveProfileSpecific(profile: Profile, index: u8) ?Target {
    if (profile == .ra8e1) {
        if (index >= slot.ra8e1_adc0 and index <= slot.ra8e1_adc1_b) {
            return .{ .adc = @intCast(index - slot.ra8e1_adc0) };
        }
        return null;
    }
    if (index >= slot.adc_a0 and index <= slot.adc_c2) return .{ .adc = @intCast(index - slot.adc_a0) };
    if (index == slot.i3c) return .i3c;
    if (index == slot.eswm_gptp0 or index == slot.eswm_gptp1) {
        return .{ .eswm_gptp = @intCast(index - slot.eswm_gptp0) };
    }
    return null;
}

test "RA8D2 Table 19.2 slots map to GPT, DAC, IOPORT, ADC16H, and POEG targets" {
    try std.testing.expectEqual(Target{ .gpt = 0 }, resolve(.ra8d2, slot.gpt_a).?);
    try std.testing.expectEqual(Target{ .gpt = 7 }, resolve(.ra8d2, slot.gpt_h).?);
    try std.testing.expectEqual(@as(?Target, null), resolve(.ra8d2, slot.ra8e1_adc0));
    try std.testing.expectEqual(Target{ .dac = 0 }, resolve(.ra8d2, slot.dac0).?);
    try std.testing.expectEqual(Target{ .dac = 1 }, resolve(.ra8d2, slot.dac1).?);
    try std.testing.expectEqual(Target{ .ioport = 1 }, resolve(.ra8d2, slot.port1).?);
    try std.testing.expectEqual(Target{ .ioport = 4 }, resolve(.ra8d2, slot.port4).?);
    try std.testing.expectEqual(Target{ .adc = 0 }, resolve(.ra8d2, slot.adc_a0).?);
    try std.testing.expectEqual(Target{ .adc = 5 }, resolve(.ra8d2, slot.adc_c1).?);
    try std.testing.expectEqual(Target{ .poeg = 0 }, resolve(.ra8d2, slot.poeg_a).?);
    try std.testing.expectEqual(Target{ .poeg = 3 }, resolve(.ra8d2, slot.poeg_d).?);
}

test "RA8E1 profile maps ELSR8..11 to ADC triggers while sharing GPT/DAC/PORT/POEG" {
    try std.testing.expectEqual(Target{ .adc = 0 }, resolve(.ra8e1, slot.ra8e1_adc0).?);
    try std.testing.expectEqual(Target{ .adc = 3 }, resolve(.ra8e1, slot.ra8e1_adc1_b).?);
    try std.testing.expectEqual(@as(?Target, null), resolve(.ra8e1, slot.adc_a0));
    try std.testing.expectEqual(Target{ .gpt = 2 }, resolve(.ra8e1, slot.gpt_c).?);
    try std.testing.expectEqual(Target{ .poeg = 1 }, resolve(.ra8e1, slot.poeg_b).?);
}
