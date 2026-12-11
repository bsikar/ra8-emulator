//! ADC_B: the 16-bit SAR converter (ADC16H, HUM Ch 53).
//!
//! The block sits at 0x4033_8000 with a 0x2224 window (FSP R_ADC_B0_Type).
//! A polling read configures ADCLK (ADCLKENR/ADCLKSR/ADCLKCR), calibrates
//! (ADCALSTR/ADCALENDSR/ADCALENDSCR), enrols ADCHCRn slots using 1-based
//! SGSEL (0 = unassigned, 1..9 = scan group 0..8), enables the group in
//! ADSGER, kicks ADSTR[group].ADST, waits on ADSCANENDSR / ADSR, and reads
//! ADDR[slot] (pin sources) or ADEXDR[CNVCS - 0x60] (extended analog sources).
//! Conversions and calibration complete instantaneously inside their start
//! writes, so status busy flags stay clear while end flags latch until W1C.
//!
//! Slot arithmetic lives in scan.zig, scan-end interrupt gating in intr.zig,
//! the TSN control register in tsn_ctrl.zig, and factory trim words in
//! tsn_cal.zig.

const Bounded = @import("../../core/bounded.zig").Bounded;
pub const intr = @import("intr.zig");
const periph = @import("../registry.zig");
pub const scan = @import("scan.zig");

/// The scan-end interrupt enable, re-exported beside `intr`.
pub const interrupt = intr;
/// The TSN factory calibration words the die-temperature line pairs with.
pub const tsn_cal = @import("tsn_cal.zig");

/// The TSN control register window (TSCR at 0x4023_5000).
pub const tsn_ctrl = @import("tsn_ctrl.zig");

/// The window. The Non-secure alias is folded onto this base by the bus.
pub const win_base: u32 = 0x4033_8000;
pub const win_span: u32 = 0x2224;

/// The registers this model interprets. Everything else in the window is
/// shadowed so read-modify-writes preserve their bits cleanly.
pub const off = struct {
    pub const adclkenr: u32 = 0x0000;
    pub const adclksr: u32 = 0x0004;
    pub const adclkcr: u32 = 0x0008;
    pub const admdr: u32 = 0x0040;
    pub const adsger: u32 = 0x0048;
    pub const adintcr: u32 = intr.off_adintcr;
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
    /// ADCHCRn and ADDOPCRCn share a 16-byte per-slot stride.
    pub const slot_stride: u32 = 0x10;
    pub const word_stride: u32 = 4;
};

pub const field = struct {
    /// ADCLKENR.CLKEN, ADCLK enable.
    pub const clken: u32 = 0x0000_0001;
    /// ADCLKSR.CLKSR, ADCLK supplied status.
    pub const clksr: u32 = 0x0000_0001;
    /// ADREFCR.VDE, internal reference voltage monitor enable.
    pub const vde: u32 = 0x0000_0001;
    /// ADCALSTR bits for ADC0 (internal circuit + gain/offset) and ADC1.
    pub const cal_adc0: u32 = 0x0000_0003;
    pub const cal_adc1: u32 = 0x0000_0300;
    /// ADCALENDSR / ADCALENDSCR bits for ADC0 and ADC1.
    pub const calend0: u32 = 0x0000_0001;
    pub const calend1: u32 = 0x0000_0002;
    pub const calend_all: u32 = calend0 | calend1;
    /// ADSCANENDSR / ADSCANENDSCR bits SCENDF0..8.
    pub const scend_all: u32 = 0x0000_01FF;
    /// ADSTR[n].ADST, the software start.
    pub const adst: u32 = 0x0000_0001;
    /// ADSR active bits (conversion and calibration busy); held clear.
    pub const adact0: u32 = 0x0000_0001;
    pub const adact1: u32 = 0x0000_0002;
    pub const calact0: u32 = 0x0001_0000;
    pub const calact1: u32 = 0x0002_0000;
    pub const adsr_active: u32 = adact0 | adact1 | calact0 | calact1;
};

/// The ADC0 scan-complete (ADI) event, from the RA8D2 ELC table (HUM Ch 19).
pub const event = struct {
    pub const scan_end: u16 = 0x09C;
};

pub const Due = Bounded(u16, 1);

const words: usize = win_span / 4;

/// The modelled converter and paired TSN control register.
pub const Adc = struct {
    reg: [words]u32 = @splat(0),
    /// TSN control block (TSCR at 0x4023_5000).
    tsn: tsn_ctrl.TsnCtrl = .{},
    /// Scans that actually ran.
    scans: u32 = 0,
    /// Channels converted across every scan.
    converted: u32 = 0,
    /// The last code written into a result register.
    last_code: u16 = 0,
    /// Starts refused because the group was not enabled in ADSGER.
    refused_disabled: u32 = 0,
    /// Stores into a result or status register, refused.
    faked: u32 = 0,
    /// Scans that found no slot enrolled in the group.
    empty: u32 = 0,
    /// Converted slots with no result register behind them.
    unbacked: u32 = 0,
    /// Force-stops taken through ADSTOPR.
    stops: u32 = 0,
    /// Scans that finished with ADINTCR clear, so no event was raised.
    masked: u32 = 0,
    due_scan: bool = false,

    pub fn init() Adc {
        return .{};
    }

    pub fn quiet(self: *const Adc) bool {
        return self.scans == 0 and self.refused_disabled == 0 and self.faked == 0 and
            self.stops == 0;
    }

    /// The event this boundary earned, offered once.
    pub fn dueEvents(self: *Adc) Due {
        var due = Due{};
        if (self.due_scan) {
            self.due_scan = false;
            due.appendAssumeCapacity(event.scan_end);
        }
        return due;
    }

    pub fn read(self: *Adc, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const word = self.reg[offset / 4];
        const aligned = offset & ~@as(u32, 3);
        const value = if (aligned == off.adsr) word & ~field.adsr_active else word;
        return part(value, offset % 4, width);
    }

    pub fn write(self: *Adc, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const aligned = offset & ~@as(u32, 3);
        if (self.controllerOwned(aligned)) {
            self.faked +%= 1;
            return;
        }
        const byte_off = offset % 4;
        if (self.writeSpecial(aligned, byte_off, width, value)) return;
        const merged = merge(self.reg[offset / 4], byte_off, width, value);
        if (self.startedGroup(aligned, merged)) |group| {
            self.reg[offset / 4] = merged & ~field.adst;
            self.start(group);
            return;
        }
        self.reg[offset / 4] = merged;
    }

    fn writeSpecial(self: *Adc, aligned: u32, byte_off: u32, width: u3, value: u32) bool {
        switch (aligned) {
            off.adstopr => self.forceStop(),
            off.adclkenr => self.writeClkEnable(byte_off, width, value),
            off.adrefcr => self.writeRefCtrl(byte_off, width, value),
            off.adcalstr => self.startCalibration(merge(0, byte_off, width, value)),
            off.aderscr => self.reg[off.adersr / 4] &= ~merge(0, byte_off, width, value),
            off.adcalendscr => self.clearCalEnd(merge(0, byte_off, width, value)),
            off.adscanendscr => self.clearScanEnd(merge(0, byte_off, width, value)),
            else => return false,
        }
        return true;
    }

    fn writeClkEnable(self: *Adc, byte_off: u32, width: u3, value: u32) void {
        const merged = merge(self.reg[off.adclkenr / 4], byte_off, width, value) & field.clken;
        self.reg[off.adclkenr / 4] = merged;
        self.reg[off.adclksr / 4] = if (merged != 0) field.clksr else 0;
    }

    fn writeRefCtrl(self: *Adc, byte_off: u32, width: u3, value: u32) void {
        self.reg[off.adrefcr / 4] = merge(self.reg[off.adrefcr / 4], byte_off, width, value) & field.vde;
    }

    fn startCalibration(self: *Adc, written: u32) void {
        var done: u32 = 0;
        if (written & field.cal_adc0 != 0) done |= field.calend0;
        if (written & field.cal_adc1 != 0) done |= field.calend1;
        self.reg[off.adcalendsr / 4] |= done;
    }

    fn clearCalEnd(self: *Adc, written: u32) void {
        self.reg[off.adcalendsr / 4] &= ~(written & field.calend_all);
    }

    fn clearScanEnd(self: *Adc, written: u32) void {
        self.reg[off.adscanendsr / 4] &= ~(written & field.scend_all);
    }

    /// Status registers and both result banks are read-only controller state.
    fn controllerOwned(self: *const Adc, aligned: u32) bool {
        _ = self;
        switch (aligned) {
            off.adclksr, off.adsr, off.adersr, off.adcalendsr, off.adscanendsr => return true,
            else => {},
        }
        if (inBank(aligned, off.addr0, limits.results)) return true;
        return inBank(aligned, off.adexdr0, limits.ext_results);
    }

    /// The group a store is trying to start, if it is one.
    fn startedGroup(self: *const Adc, aligned: u32, merged: u32) ?u32 {
        _ = self;
        if (!inBank(aligned, off.adstr0, limits.groups)) return null;
        if (merged & field.adst == 0) return null;
        return (aligned - off.adstr0) / limits.word_stride;
    }

    /// Start one scan group. The group must be enabled in ADSGER first.
    fn start(self: *Adc, group: u32) void {
        const group_bit = @as(u32, 1) << @intCast(group);
        if (self.reg[off.adsger / 4] & group_bit == 0) {
            self.refused_disabled +%= 1;
            return;
        }
        const converted = self.convert(group);
        if (converted == 0) self.empty +%= 1;
        self.converted +%= converted;
        self.scans +%= 1;
        self.reg[off.adscanendsr / 4] |= group_bit;
        if (intr.enabled(self.reg[off.adintcr / 4])) {
            self.due_scan = true;
        } else {
            self.masked +%= 1;
        }
    }

    /// Convert every slot whose 1-based SGSEL selects `group`.
    fn convert(self: *Adc, group: u32) u32 {
        var converted: u32 = 0;
        const diagval = self.reg[(off.adsgdcr0 + group * limits.word_stride) / 4];
        for (0..limits.slots) |index| {
            const slot = scan.Slot.decode(self.slotWord(off.adchcr0, index));
            const slot_group = slot.group orelse continue;
            if (slot_group != group) continue;
            if (self.convertSlot(index, slot, diagval)) converted += 1;
        }
        return converted;
    }

    fn convertSlot(self: *Adc, index: usize, slot: scan.Slot, diagval: u32) bool {
        if (slot.internal()) {
            const ext_index = slot.extIndex();
            if (ext_index >= limits.ext_results) {
                self.unbacked +%= 1;
                return false;
            }
            const code = self.internalCode(slot.source, diagval);
            self.deliver(off.adexdr0, ext_index, code);
            return true;
        }
        if (index >= limits.results) {
            self.unbacked +%= 1;
            return false;
        }
        const format = scan.format(self.slotWord(off.addopcrc0, index));
        self.deliver(off.addr0, @intCast(index), format.midscale());
        return true;
    }

    fn internalCode(self: *const Adc, source: u32, diagval: u32) u16 {
        if (source == scan.ext.int_vref and (self.reg[off.adrefcr / 4] & field.vde == 0)) {
            return 0;
        }
        return scan.internalValue(source, diagval);
    }

    /// Put a code in a result register. DATA[15:0] is the whole of it; the
    /// error bits above it stay clear, because nothing here can fault.
    fn deliver(self: *Adc, bank: u32, index: u32, code: u16) void {
        self.reg[(bank + index * limits.word_stride) / 4] = @as(u32, code) & scan.result.data;
        self.last_code = code;
    }

    /// ADSTOPR: every armed group gives up its start bit.
    fn forceStop(self: *Adc) void {
        for (0..limits.groups) |group| {
            const word = (off.adstr0 + @as(u32, @intCast(group)) * limits.word_stride) / 4;
            self.reg[word] &= ~field.adst;
        }
        self.stops +%= 1;
    }

    fn slotWord(self: *const Adc, bank: u32, index: usize) u32 {
        return self.reg[(bank + @as(u32, @intCast(index)) * limits.slot_stride) / 4];
    }

    pub fn block(self: *Adc) periph.Block {
        return .{
            .name = "ADC_B",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    pub fn tsnBlock(self: *Adc) periph.Block {
        return self.tsn.block();
    }
};

/// Whether an aligned offset lands in a bank of `count` word-wide registers.
fn inBank(aligned: u32, bank: u32, count: usize) bool {
    return aligned >= bank and aligned < bank + @as(u32, @intCast(count)) * limits.word_stride;
}

/// The part of a 32-bit register a narrow access names.
fn part(value: u32, byte_offset: u32, width: u3) u32 {
    if (width >= 4) return value;
    const shift: u5 = @intCast(byte_offset * 8);
    const shifted = value >> shift;
    return if (width == 1) shifted & 0xFF else shifted & 0xFFFF;
}

/// Fold a narrow write into a 32-bit register, leaving the bytes the access
/// does not name where they were.
fn merge(current: u32, byte_offset: u32, width: u3, value: u32) u32 {
    if (width >= 4) return value;
    const shift: u5 = @intCast(byte_offset * 8);
    const bits: u32 = if (width == 1) 0xFF else 0xFFFF;
    const window: u32 = bits << shift;
    return (current & ~window) | ((value & bits) << shift);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Adc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Adc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one ADCHCRn slot.
pub fn slotAddress(index: usize) u32 {
    return win_base + off.adchcr0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

/// The address of one ADDOPCRCn slot.
pub fn formatAddress(index: usize) u32 {
    return win_base + off.addopcrc0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

/// The address of one group's software-start register.
pub fn startAddress(group: usize) u32 {
    return win_base + off.adstr0 + @as(u32, @intCast(group)) * limits.word_stride;
}

/// The address of one group's self-diagnosis control register.
pub fn diagAddress(group: usize) u32 {
    return win_base + off.adsgdcr0 + @as(u32, @intCast(group)) * limits.word_stride;
}

/// The address of one ordinary result register.
pub fn resultAddress(index: usize) u32 {
    return win_base + off.addr0 + @as(u32, @intCast(index)) * limits.word_stride;
}

/// The address of one extended-analog result register.
pub fn extResultAddress(index: usize) u32 {
    return win_base + off.adexdr0 + @as(u32, @intCast(index)) * limits.word_stride;
}
