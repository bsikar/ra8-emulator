//! Register map, geometry, field masks, and ELC event numbers for ADC_B (HUM Ch 53).

const intr = @import("intr.zig");

/// The window. The Non-secure alias is folded onto this base by the bus.
pub const win_base: u32 = 0x4033_8000;
pub const win_span: u32 = 0x2224;

/// Registers interpreted by the ADC_B model. All other words in the window are shadowed.
pub const off = struct {
    pub const adclkenr: u32 = 0x0000;
    pub const adclksr: u32 = 0x0004;
    pub const adclkcr: u32 = 0x0008;
    pub const admdr: u32 = 0x0040;
    pub const adsger: u32 = 0x0048;
    pub const adintcr: u32 = intr.off_adintcr;
    /// ADTRGEXTn / ADTRGELCn / ADTRGGPTn share a 0x10 per-group stride (HUM Ch 53.2.2.7-9).
    pub const adtrgext0: u32 = 0x00C0;
    pub const adtrgelc0: u32 = 0x00C4;
    pub const adtrggpt0: u32 = 0x00C8;
    /// Alias matching callers referring to per-group ELC scan trigger selection.
    pub const adsgtrgr: u32 = adtrgelc0;
    pub const adsgdcr0: u32 = 0x0200;
    pub const adsstr0: u32 = 0x0240;
    pub const adcnvstr: u32 = 0x0260;
    pub const adcalstcr: u32 = 0x0264;
    pub const adrefcr: u32 = 0x0320;
    pub const adchcr0: u32 = 0x0600;
    pub const addopcrc0: u32 = 0x060C;
    pub const adcalstr: u32 = 0x0C00;
    pub const adtrgenr: u32 = 0x0C08;
    pub const adstr0: u32 = 0x0C20;
    pub const adstopr: u32 = 0x0C60;
    pub const adsr: u32 = 0x0C80;
    pub const adersr: u32 = 0x0C88;
    pub const aderscr: u32 = 0x0C8C;
    pub const adcalendsr: u32 = 0x0C98;
    pub const adcalendscr: u32 = 0x0C9C;
    pub const adscanendsr: u32 = 0x0D50;
    pub const adscanendscr: u32 = 0x0D54;
    pub const addr0: u32 = 0x2000;
    pub const adexdr0: u32 = 0x2180;
};

/// Array dimensions, mirroring ra8_adc_b_limits_t.
pub const limits = struct {
    pub const slots: usize = 24;
    pub const results: usize = 23;
    pub const ext_results: usize = 23;
    pub const groups: usize = 9;
    /// ADCHCRn, ADDOPCRCn, and ADTRG*n share a 16-byte stride.
    pub const slot_stride: u32 = 0x10;
    pub const word_stride: u32 = 4;
};

pub const field = struct {
    pub const clken: u32 = 0x0000_0001;
    pub const clksr: u32 = 0x0000_0001;
    pub const vde: u32 = 0x0000_0001;
    pub const cal_adc0: u32 = 0x0000_0003;
    pub const cal_adc1: u32 = 0x0000_0300;
    pub const calend0: u32 = 0x0000_0001;
    pub const calend1: u32 = 0x0000_0002;
    pub const calend_all: u32 = calend0 | calend1;
    pub const scend_all: u32 = 0x0000_01FF;
    pub const adst: u32 = 0x0000_0001;
    pub const adact0: u32 = 0x0000_0001;
    pub const adact1: u32 = 0x0000_0002;
    pub const calact0: u32 = 0x0001_0000;
    pub const calact1: u32 = 0x0002_0000;
    pub const adsr_active: u32 = adact0 | adact1 | calact0 | calact1;
};

/// Per-group ADC_ADI0..8 events (RA8D2/RA8P1 HUM Table 13.4 & Table 19.3).
pub const event = struct {
    pub const adi0: u16 = 0x34D;
    pub const scan_end: u16 = adi0;

    pub fn adi(group: usize) u16 {
        return adi0 + @as(u16, @intCast(group));
    }
};

pub fn slotAddress(index: usize) u32 {
    return win_base + off.adchcr0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

pub fn formatAddress(index: usize) u32 {
    return win_base + off.addopcrc0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

pub fn startAddress(group: usize) u32 {
    return win_base + off.adstr0 + @as(u32, @intCast(group)) * limits.word_stride;
}

pub fn adtrgelcAddress(group: usize) u32 {
    return win_base + off.adtrgelc0 + @as(u32, @intCast(group)) * limits.slot_stride;
}

pub fn diagAddress(group: usize) u32 {
    return win_base + off.adsgdcr0 + @as(u32, @intCast(group)) * limits.word_stride;
}

pub fn resultAddress(index: usize) u32 {
    return win_base + off.addr0 + @as(u32, @intCast(index)) * limits.word_stride;
}

pub fn extResultAddress(index: usize) u32 {
    return win_base + off.adexdr0 + @as(u32, @intCast(index)) * limits.word_stride;
}
