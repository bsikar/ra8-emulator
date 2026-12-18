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

const std = @import("std");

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
fn formatAddress(index: usize) u32 {
    return win_base + off.addopcrc0 + @as(u32, @intCast(index)) * limits.slot_stride;
}

/// The address of one group's software-start register.
pub fn startAddress(group: usize) u32 {
    return win_base + off.adstr0 + @as(u32, @intCast(group)) * limits.word_stride;
}

/// The address of one group's self-diagnosis control register.
fn diagAddress(group: usize) u32 {
    return win_base + off.adsgdcr0 + @as(u32, @intCast(group)) * limits.word_stride;
}

/// The address of one ordinary result register.
fn resultAddress(index: usize) u32 {
    return win_base + off.addr0 + @as(u32, @intCast(index)) * limits.word_stride;
}

/// The address of one extended-analog result register.
fn extResultAddress(index: usize) u32 {
    return win_base + off.adexdr0 + @as(u32, @intCast(index)) * limits.word_stride;
}

// --- tests ---
const adc = @This();

fn unit() adc.Adc {
    return adc.Adc.init();
}

/// Enrol a slot the way a driver does: the source and 1-based scan group in
/// ADCHCRn, and the data format in that slot's ADDOPCRCn.
fn enrol(block: *adc.Adc, slot: usize, group: u32, source: u32, format: scan.Format) void {
    const word = (source << scan.chcr.cnvcs_shift) | (group + scan.chcr.sgsel_base);
    block.write(adc.slotAddress(slot), 4, word);
    const code: u32 = @backingInt(format);
    block.write(adc.formatAddress(slot), 4, code << scan.opcrc.adprc_shift);
}

fn enableGroup(block: *adc.Adc, group: u5) void {
    const current = block.read(adc.win_base + adc.off.adsger, 4);
    block.write(adc.win_base + adc.off.adsger, 4, current | (@as(u32, 1) << group));
}

fn test_start(block: *adc.Adc, group: usize) void {
    block.write(adc.startAddress(group), 4, adc.field.adst);
}

test "a fresh converter is quiet and its results are empty" {
    var block = unit();
    try std.testing.expect(block.quiet());
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.resultAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adsr, 4));
}

test "a control register reads back what was written" {
    var block = unit();
    block.write(adc.slotAddress(3), 4, 0x0000_0402);
    try std.testing.expectEqual(@as(u32, 0x0000_0402), block.read(adc.slotAddress(3), 4));
}

test "an enabled group converts its enrolled channel" {
    var block = unit();
    enrol(&block, 2, 1, 2, .bits16);
    enableGroup(&block, 1);
    test_start(&block, 1);
    try std.testing.expectEqual(@as(u32, 0x8000), block.read(adc.resultAddress(2), 4));
    try std.testing.expectEqual(@as(u32, 1), block.scans);
    try std.testing.expectEqual(@as(u32, 1), block.converted);
    try std.testing.expectEqual(@as(u16, 0x8000), block.last_code);
}

test "a start on a group ADSGER never enabled is refused" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    test_start(&block, 3);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.resultAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 1), block.refused_disabled);
    try std.testing.expectEqual(@as(u32, 0), block.scans);
}

test "the refused start leaves no event behind" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    test_start(&block, 3);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);
}

test "a completed scan offers the scan end event once" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    enableGroup(&block, 3);
    // ADINTCR gates the event (src/chip/periph/adc/intr.zig); a scan run with it
    // clear converts and raises nothing, which is its own test next door.
    block.write(adc.win_base + adc.off.adintcr, 4, 0x0000_0008);
    test_start(&block, 3);
    const due = block.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(adc.event.scan_end, due.constSlice()[0]);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);
}

test "the result follows the slot's data format" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits10);
    enrol(&block, 1, 3, 1, .bits14);
    enableGroup(&block, 3);
    test_start(&block, 3);
    try std.testing.expectEqual(@as(u32, 0x0200), block.read(adc.resultAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 0x2000), block.read(adc.resultAddress(1), 4));
    try std.testing.expectEqual(@as(u32, 2), block.converted);
}

test "only the started group converts" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    enrol(&block, 1, 4, 1, .bits12);
    enableGroup(&block, 4);
    test_start(&block, 4);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.resultAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 0x0800), block.read(adc.resultAddress(1), 4));
}

test "an on chip source reports through ADEXDR, not ADDR" {
    var block = unit();
    enrol(&block, 0, 3, scan.ext.temperature, .bits12);
    enableGroup(&block, 3);
    test_start(&block, 3);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.resultAddress(0), 4));
    try std.testing.expectEqual(
        @as(u32, scan.temperature_code),
        block.read(adc.extResultAddress(4), 4),
    );
}

test "the self diagnosis source takes the group's armed mode" {
    var block = unit();
    enrol(&block, 0, 2, scan.ext.selfdiag, .bits16);
    block.write(adc.diagAddress(2), 4, scan.diag.mode3);
    enableGroup(&block, 2);
    test_start(&block, 2);
    try std.testing.expectEqual(
        @as(u32, scan.diag.positive_full_scale),
        block.read(adc.extResultAddress(0), 4),
    );
}

test "a store into a result register is refused" {
    var block = unit();
    block.write(adc.resultAddress(5), 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.resultAddress(5), 4));
    try std.testing.expectEqual(@as(u32, 1), block.faked);
}

test "a store into an extended result register is refused" {
    var block = unit();
    block.write(adc.extResultAddress(1), 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.extResultAddress(1), 4));
    try std.testing.expectEqual(@as(u32, 1), block.faked);
}

test "a store into ADSR is refused" {
    var block = unit();
    block.write(adc.win_base + adc.off.adsr, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adsr, 4));
    try std.testing.expectEqual(@as(u32, 1), block.faked);
}

test "ADACT0 reads idle so a busy poll completes" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    enableGroup(&block, 3);
    test_start(&block, 3);
    const status = block.read(adc.win_base + adc.off.adsr, 4);
    try std.testing.expectEqual(@as(u32, 0), status & adc.field.adact0);
}

test "the start bit is spent by the time the store returns" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    enableGroup(&block, 3);
    test_start(&block, 3);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.startAddress(3), 4));
}

test "a refused start spends the bit too, and keeps the rest of the word" {
    var block = unit();
    block.write(adc.startAddress(3), 4, 0x0000_00FF);
    try std.testing.expectEqual(@as(u32, 0x0000_00FE), block.read(adc.startAddress(3), 4));
    try std.testing.expectEqual(@as(u32, 1), block.refused_disabled);
}

test "a start register written with ADST clear is just a store" {
    var block = unit();
    enableGroup(&block, 3);
    block.write(adc.startAddress(3), 4, 0x0000_0010);
    try std.testing.expectEqual(@as(u32, 0x0000_0010), block.read(adc.startAddress(3), 4));
    try std.testing.expectEqual(@as(u32, 0), block.scans);
}

test "a byte store to ADST leaves the bytes above it alone" {
    var block = unit();
    block.write(adc.startAddress(3), 4, 0xAABB_CC00);
    enableGroup(&block, 3);
    block.write(adc.startAddress(3), 1, adc.field.adst);
    try std.testing.expectEqual(@as(u32, 1), block.scans);
    try std.testing.expectEqual(@as(u32, 0xAABB_CC00), block.read(adc.startAddress(3), 4));
}

test "a halfword store into a slot keeps the bytes above it" {
    var block = unit();
    block.write(adc.slotAddress(0), 4, 0x00AA_0000);
    block.write(adc.slotAddress(0), 2, 0x0503);
    try std.testing.expectEqual(@as(u32, 0x00AA_0503), block.read(adc.slotAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 0x0503), block.read(adc.slotAddress(0), 2));
}

test "a group with nothing enrolled converts nothing and says so" {
    var block = unit();
    enableGroup(&block, 6);
    test_start(&block, 6);
    try std.testing.expectEqual(@as(u32, 1), block.empty);
    try std.testing.expectEqual(@as(u32, 0), block.converted);
    try std.testing.expectEqual(@as(u32, 1), block.scans);
}

test "a pin channel on the slot with no result register is counted" {
    var block = unit();
    enrol(&block, 23, 5, 3, .bits12);
    enableGroup(&block, 5);
    test_start(&block, 5);
    try std.testing.expectEqual(@as(u32, 1), block.unbacked);
    try std.testing.expectEqual(@as(u32, 0), block.converted);
}

test "ADSTOPR is a force stop, and keeps the rest of the start word" {
    var block = unit();
    block.write(adc.startAddress(1), 4, 0x0000_00FE);
    block.write(adc.win_base + adc.off.adstopr, 4, 1);
    try std.testing.expectEqual(@as(u32, 0x0000_00FE), block.read(adc.startAddress(1), 4));
    try std.testing.expectEqual(@as(u32, 1), block.stops);
}

test "an access past the window answers zero and changes nothing" {
    var block = unit();
    block.write(adc.win_base + adc.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.win_span, 4));
    try std.testing.expect(block.quiet());
}

test "the block answers for its own window" {
    var block = unit();
    const descriptor = block.block();
    try std.testing.expectEqual(adc.win_base, descriptor.base);
    try std.testing.expectEqual(adc.win_span, descriptor.size);
    try std.testing.expect(descriptor.covers(adc.resultAddress(0)));
    try std.testing.expect(!descriptor.covers(adc.win_base + adc.win_span));
}

test "a run that only converted is still reported" {
    var block = unit();
    enrol(&block, 0, 3, 0, .bits12);
    enableGroup(&block, 3);
    test_start(&block, 3);
    try std.testing.expect(!block.quiet());
}

test "unprogrammed slots with SGSEL zero are ignored even on group zero" {
    var block = unit();
    enableGroup(&block, 0);
    test_start(&block, 0);
    try std.testing.expectEqual(@as(u32, 0), block.converted);
    try std.testing.expectEqual(@as(u32, 0), block.unbacked);
    try std.testing.expectEqual(@as(u32, 1), block.empty);

    // Programming SGSEL = 1 enrols only slot 0 into scan group 0.
    enrol(&block, 0, 0, 0, .bits12);
    test_start(&block, 0);
    try std.testing.expectEqual(@as(u32, 1), block.converted);
    try std.testing.expectEqual(@as(u32, 0x0800), block.read(adc.resultAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.resultAddress(1), 4));
}

test "ADCLKSR tracks ADCLKENR when ADCLKCR is configured and rejects writes" {
    var block = unit();
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adclksr, 4));
    block.write(adc.win_base + adc.off.adclkcr, 4, 0x0002_0002);
    try std.testing.expectEqual(@as(u32, 0x0002_0002), block.read(adc.win_base + adc.off.adclkcr, 4));
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adclksr, 4));

    block.write(adc.win_base + adc.off.adclkenr, 4, adc.field.clken);
    try std.testing.expectEqual(adc.field.clksr, block.read(adc.win_base + adc.off.adclksr, 4));

    block.write(adc.win_base + adc.off.adclksr, 4, 0);
    try std.testing.expectEqual(@as(u32, 1), block.faked);
    try std.testing.expectEqual(adc.field.clksr, block.read(adc.win_base + adc.off.adclksr, 4));

    block.write(adc.win_base + adc.off.adclkenr, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adclksr, 4));
}

test "ADCALSTR completes immediately into ADCALENDSR and clears via ADCALENDSCR" {
    var block = unit();
    block.write(adc.win_base + adc.off.adcalstcr, 4, (5 << 16) | 16);
    try std.testing.expectEqual(@as(u32, (5 << 16) | 16), block.read(adc.win_base + adc.off.adcalstcr, 4));

    block.write(adc.win_base + adc.off.adcalstr, 4, adc.field.cal_adc0);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adcalstr, 4));
    try std.testing.expectEqual(adc.field.calend0, block.read(adc.win_base + adc.off.adcalendsr, 4));
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adsr, 4) & adc.field.calact0);

    block.write(adc.win_base + adc.off.adcalstr, 4, adc.field.cal_adc1);
    try std.testing.expectEqual(adc.field.calend_all, block.read(adc.win_base + adc.off.adcalendsr, 4));

    // Direct writes to RO ADCALENDSR are refused; W1C through ADCALENDSCR clears selected bits.
    block.write(adc.win_base + adc.off.adcalendsr, 4, 0);
    try std.testing.expectEqual(@as(u32, 1), block.faked);
    block.write(adc.win_base + adc.off.adcalendscr, 4, adc.field.calend0);
    try std.testing.expectEqual(adc.field.calend1, block.read(adc.win_base + adc.off.adcalendsr, 4));
    block.write(adc.win_base + adc.off.adcalendscr, 4, adc.field.calend1);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adcalendsr, 4));
}

test "ADSCANENDSR latches per-group scan end and clears via ADSCANENDSCR" {
    var block = unit();
    enrol(&block, 0, 2, 0, .bits12);
    enrol(&block, 1, 8, 1, .bits12);
    // Disabled group start does not set SCENDF.
    test_start(&block, 2);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adscanendsr, 4));

    enableGroup(&block, 2);
    enableGroup(&block, 8);
    test_start(&block, 2);
    test_start(&block, 8);
    const expected: u32 = (1 << 2) | (1 << 8);
    try std.testing.expectEqual(expected, block.read(adc.win_base + adc.off.adscanendsr, 4));

    // Direct writes to RO ADSCANENDSR are refused; W1C clears only written bits.
    block.write(adc.win_base + adc.off.adscanendsr, 4, 0);
    try std.testing.expectEqual(@as(u32, 1), block.faked);
    block.write(adc.win_base + adc.off.adscanendscr, 4, 1 << 2);
    try std.testing.expectEqual(@as(u32, 1 << 8), block.read(adc.win_base + adc.off.adscanendsr, 4));
    block.write(adc.win_base + adc.off.adscanendscr, 4, 1 << 8);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.win_base + adc.off.adscanendsr, 4));
}

test "ADREFCR.VDE gates the internal reference voltage channel" {
    var block = unit();
    enrol(&block, 23, 8, scan.ext.int_vref, .bits12);
    enableGroup(&block, 8);

    // With VDE clear, internal Vref converts as zero.
    test_start(&block, 8);
    try std.testing.expectEqual(@as(u32, 0), block.read(adc.extResultAddress(5), 4));

    // Setting ADREFCR.VDE enables internal Vref sampling.
    block.write(adc.win_base + adc.off.adrefcr, 4, adc.field.vde | 0xFFFF_FFFE);
    try std.testing.expectEqual(adc.field.vde, block.read(adc.win_base + adc.off.adrefcr, 4));
    test_start(&block, 8);
    try std.testing.expectEqual(@as(u32, scan.sample_code), block.read(adc.extResultAddress(5), 4));
}

test "timing, mode, and SIGNSEL configuration registers store cleanly" {
    var block = unit();
    block.write(adc.win_base + adc.off.adcnvstr, 4, (5 << 8) | 5);
    block.write(adc.win_base + adc.off.adsstr0, 4, (250 << 16) | 32);
    block.write(adc.win_base + adc.off.admdr, 4, 0x0000_0101);
    block.write(adc.formatAddress(4), 4, (2 << scan.opcrc.adprc_shift) | scan.opcrc.signsel_mask);

    try std.testing.expectEqual(@as(u32, (5 << 8) | 5), block.read(adc.win_base + adc.off.adcnvstr, 4));
    try std.testing.expectEqual(@as(u32, (250 << 16) | 32), block.read(adc.win_base + adc.off.adsstr0, 4));
    try std.testing.expectEqual(@as(u32, 0x0000_0101), block.read(adc.win_base + adc.off.admdr, 4));
    try std.testing.expectEqual(
        @as(u32, (2 << scan.opcrc.adprc_shift) | scan.opcrc.signsel_mask),
        block.read(adc.formatAddress(4), 4),
    );
}

test {
    _ = intr;
    _ = scan;
    _ = tsn_cal;
    _ = tsn_ctrl;
}
