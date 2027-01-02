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
    pub const adsycr: u32 = 0x000C;
    pub const aderintcr: u32 = 0x0020;
    pub const admdr: u32 = 0x0040;
    pub const adsger: u32 = 0x0048;
    pub const adsgcr0: u32 = 0x004C;
    pub const adsgcr1: u32 = 0x0050;
    pub const adsgcr2: u32 = 0x0054;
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
    pub const adcmpenr: u32 = 0x0400;
    pub const adcmpintcr: u32 = 0x0404;
    pub const adcmpmdr0: u32 = 0x0448;
    pub const adcmpmdr1: u32 = 0x044C;
    pub const adcmptbr0: u32 = 0x0458;
    pub const adchcr0: u32 = 0x0600;
    pub const addopcrb0: u32 = 0x0608;
    pub const addopcrc0: u32 = 0x060C;
    pub const adcalstr: u32 = 0x0C00;
    pub const adtrgenr: u32 = 0x0C08;
    pub const adsystr: u32 = 0x0C10;
    pub const adstr0: u32 = 0x0C20;
    pub const adstopr: u32 = 0x0C60;
    pub const adsr: u32 = 0x0C80;
    pub const adgrsr: u32 = 0x0C84;
    pub const adersr: u32 = 0x0C88;
    pub const aderscr: u32 = 0x0C8C;
    pub const adcalendsr: u32 = 0x0C98;
    pub const adcalendscr: u32 = 0x0C9C;
    pub const adcmptbsr: u32 = 0x0D00;
    pub const adcmptbscr: u32 = 0x0D04;
    pub const adcmpchsr0: u32 = 0x0D08;
    pub const adcmpexsr: u32 = 0x0D14;
    pub const adcmpchscr0: u32 = 0x0D18;
    pub const adcmpexscr: u32 = 0x0D24;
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
    pub const cmp_tables: usize = 8;
    pub const cmp_irqs: usize = 4;
    /// ADCHCRn, ADDOPCRBn, ADDOPCRCn, and ADTRG*n share a 16-byte stride.
    pub const slot_stride: u32 = 0x10;
    pub const word_stride: u32 = 4;
};

pub const field = struct {
    pub const clken: u32 = 0x0000_0001;
    pub const clksr: u32 = 0x0000_0001;
    pub const adsycyc_mask: u32 = 0x0000_07FF;
    pub const adsydis0: u32 = 0x0001_0000;
    pub const adsydis1: u32 = 0x0002_0000;
    pub const adsycr_mask: u32 = adsycyc_mask | adsydis0 | adsydis1;
    pub const adeie0: u32 = 0x0000_0001;
    pub const adeie1: u32 = 0x0000_0002;
    pub const ader_all: u32 = adeie0 | adeie1;
    pub const vde: u32 = 0x0000_0001;
    pub const cmpen_all: u32 = 0x0000_00FF;
    pub const cmpie_all: u32 = 0x0000_000F;
    pub const cmpch_all: u32 = 0x007F_FFFF;
    pub const cal_adc0: u32 = 0x0000_0003;
    pub const cal_adc1: u32 = 0x0000_0300;
    pub const calend0: u32 = 0x0000_0001;
    pub const calend1: u32 = 0x0000_0002;
    pub const calend_all: u32 = calend0 | calend1;
    pub const adsyst_all: u32 = 0x0000_01FF;
    pub const scend_all: u32 = 0x0000_01FF;
    pub const adst: u32 = 0x0000_0001;
    pub const adact0: u32 = 0x0000_0001;
    pub const adact1: u32 = 0x0000_0002;
    pub const calact0: u32 = 0x0001_0000;
    pub const calact1: u32 = 0x0002_0000;
    pub const adsr_active: u32 = adact0 | adact1 | calact0 | calact1;
};

/// Per-group ADC_ADI0..8, compare-match CMPI0..3, and converter error events
/// (RA8D2/RA8P1 HUM Table 13.4 & Table 19.3; FSP bsp_elc.h).
pub const event = struct {
    pub const adi0: u16 = 0x34D;
    pub const scan_end: u16 = adi0;
    pub const cmpi0: u16 = 0x35F;
    pub const cmpi1: u16 = 0x360;
    pub const err0: u16 = 0x363;
    pub const cmpi2: u16 = 0x367;
    pub const cmpi3: u16 = 0x368;
    pub const err1: u16 = 0x36B;

    pub fn adi(group: usize) u16 {
        return adi0 + @as(u16, @intCast(group));
    }

    pub fn cmpi(table: usize) ?u16 {
        return switch (table) {
            0 => cmpi0,
            1 => cmpi1,
            2 => cmpi2,
            3 => cmpi3,
            else => null,
        };
    }

    pub fn err(unit_id: u1) u16 {
        return if (unit_id == 0) err0 else err1;
    }
};

pub fn slotAddress(index: usize) u32 {
    return win_base + off.adchcr0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

pub fn opcrbAddress(index: usize) u32 {
    return win_base + off.addopcrb0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

pub fn formatAddress(index: usize) u32 {
    return win_base + off.addopcrc0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

pub fn cmpTableAddress(table: usize) u32 {
    return win_base + off.adcmptbr0 + @as(u32, @intCast(table)) * limits.word_stride;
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
