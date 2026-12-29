//! RA4T1 12-bit SAR A/D Converter (`ADC120 = 0x4017_0000`, R01UH0999EJ0140 Ch. 34; RA8EMU-1600).
//!
//! Models classic RA4 12-bit ADC (`ADCSR`, `ADANSA0/1`, `ADANSB0/1`, `ADCER`, `ADSTRGR`,
//! `ADEXICR`, `ADDR0..28`, `ADTSDR`, `ADOCDR`, `ADGSPCR`, `ADCMPCR`/`ADCMPLR`/`ADCMPSR`/`ADCMPDR`)
//! with persistent analog code/millivolt injection, TSN/OCVREF internal channels, ELC/GPT
//! hardware scan triggers, and `ADC0_SCAN_END`/`ADC0_SCAN_END_B`/`ADC0_COMPARE_MATCH` events.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");

const registry = chip.periph.registry;

pub const win_base: u32 = 0x4017_0000;
pub const win_size: u32 = 0x200;
pub const channel_count: usize = 29;

pub const ofs = struct {
    pub const adcsr: u32 = 0x00;
    pub const adansa0: u32 = 0x04;
    pub const adansa1: u32 = 0x06;
    pub const adads0: u32 = 0x08;
    pub const adads1: u32 = 0x0A;
    pub const adadc: u32 = 0x0C;
    pub const adcer: u32 = 0x0E;
    pub const adstrgr: u32 = 0x10;
    pub const adexicr: u32 = 0x12;
    pub const adansb0: u32 = 0x14;
    pub const adansb1: u32 = 0x16;
    pub const addbldr: u32 = 0x18;
    pub const adtsdr: u32 = 0x1A;
    pub const adocdr: u32 = 0x1C;
    pub const addr0: u32 = 0x20;
    pub const adgspcr: u32 = 0x80;
    pub const adhvrefcnt: u32 = 0x8A;
    pub const adcmpcr: u32 = 0x90;
    pub const adcmpanser0: u32 = 0x94;
    pub const adcmpanser1: u32 = 0x96;
    pub const adcmplr0: u32 = 0x98;
    pub const adcmplr1: u32 = 0x9A;
    pub const adcmpdr0: u32 = 0x9C;
    pub const adcmpdr1: u32 = 0x9E;
    pub const adcmpsr0: u32 = 0xA0;
    pub const adcmpsr1: u32 = 0xA2;
};

pub const adcsr_bit = struct {
    pub const gbadie: u16 = 1 << 6;
    pub const trge: u16 = 1 << 9;
    pub const adie: u16 = 1 << 12;
    pub const adcs_mask: u16 = 0x6000;
    pub const adst: u16 = 1 << 15;
};

const default_midscale: u12 = 2048;
const default_tsn_code: u12 = 1800;
const default_ocvref_code: u12 = 1489;

pub const Adc120 = struct {
    adcsr: u16 = 0,
    adansa: [2]u16 = .{ 0, 0 },
    adads: [2]u16 = .{ 0, 0 },
    adadc: u8 = 0,
    adcer: u16 = 0,
    adstrgr: u16 = 0,
    adexicr: u16 = 0,
    adansb: [2]u16 = .{ 0, 0 },
    addbldr: u16 = 0,
    adtsdr: u16 = 0,
    adocdr: u16 = 0,
    addr: [channel_count]u16 = @splat(0),
    adgspcr: u16 = 0,
    adhvrefcnt: u8 = 0,
    adcmpcr: u16 = 0,
    adcmpanser: [2]u16 = .{ 0, 0 },
    adcmplr: [2]u16 = .{ 0, 0 },
    adcmpdr0: u16 = 0,
    adcmpdr1: u16 = 0,
    adcmpsr: [2]u16 = .{ 0, 0 },
    injected_valid: [channel_count]bool = @splat(false),
    injected_code: [channel_count]u12 = @splat(default_midscale),
    injected_tsn_valid: bool = false,
    injected_tsn_code: u12 = default_tsn_code,
    scans_a: u64 = 0,
    scans_b: u64 = 0,
    due: ra4_events.Due = .{},

    pub fn init() Adc120 {
        return .{};
    }

    pub fn block(self: *Adc120) registry.Block {
        return .{
            .name = "RA4T1 ADC120",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }

    pub fn injectCode(self: *Adc120, channel: usize, code: u12) void {
        if (channel >= channel_count) return;
        self.injected_valid[channel] = true;
        self.injected_code[channel] = code;
    }

    pub fn injectMillivolts(self: *Adc120, channel: usize, mv: u32, vref_mv: u32) void {
        if (channel >= channel_count or vref_mv == 0) return;
        const scaled = (@as(u64, mv) * 4095) / vref_mv;
        self.injectCode(channel, @intCast(@min(scaled, 4095)));
    }

    pub fn injectTemperatureCode(self: *Adc120, code: u12) void {
        self.injected_tsn_valid = true;
        self.injected_tsn_code = code;
    }

    pub fn clearInjection(self: *Adc120, channel: usize) void {
        if (channel >= channel_count) return;
        self.injected_valid[channel] = false;
        self.injected_code[channel] = default_midscale;
    }

    /// Trigger a Group A scan from ELC or GPT hardware trigger (honoring `ADCSR.TRGE`).
    pub fn triggerGroupA(self: *Adc120) void {
        if ((self.adcsr & adcsr_bit.trge) == 0) return;
        self.runScanA();
    }

    /// Trigger a Group B scan from ELC or GPT hardware trigger (honoring `ADCSR.TRGE`).
    pub fn triggerGroupB(self: *Adc120) void {
        if ((self.adcsr & adcsr_bit.trge) == 0) return;
        self.runScanB();
    }

    pub fn takeEvents(self: *Adc120) ra4_events.Due {
        return self.due.take();
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *Adc120 = @ptrCast(@alignCast(ctx));
        return self.readLive(address, width);
    }

    fn peekThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Adc120 = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Adc120 = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    fn readLive(self: *Adc120, address: u32, width: u3) u32 {
        const out = self.read(address, width);
        if ((self.adcer & (1 << 5)) != 0 and address >= win_base + ofs.addr0) {
            const off = address - win_base;
            if (off >= ofs.addr0 and off < ofs.addr0 + channel_count * 2) {
                self.addr[(off - ofs.addr0) / 2] = 0;
            }
        }
        return out;
    }

    pub fn read(self: *const Adc120, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const off = address - win_base;
        if (off >= ofs.addr0 and off < ofs.addr0 + channel_count * 2) {
            const val = self.addr[(off - ofs.addr0) / 2];
            return cutWidth(if ((off & 1) != 0) val >> 8 else val, width);
        }
        const val = if (off < 0x20) self.readLow(off) else self.readHigh(off);
        return cutWidth(val, width);
    }

    fn readLow(self: *const Adc120, off: u32) u32 {
        return switch (off) {
            ofs.adcsr => self.adcsr,
            ofs.adansa0 => self.adansa[0],
            ofs.adansa1 => self.adansa[1],
            ofs.adads0 => self.adads[0],
            ofs.adads1 => self.adads[1],
            ofs.adadc => self.adadc,
            ofs.adcer => self.adcer,
            ofs.adstrgr => self.adstrgr,
            ofs.adexicr => self.adexicr,
            ofs.adansb0 => self.adansb[0],
            ofs.adansb1 => self.adansb[1],
            ofs.addbldr => self.addbldr,
            ofs.adtsdr => self.adtsdr,
            ofs.adocdr => self.adocdr,
            else => 0,
        };
    }

    fn readHigh(self: *const Adc120, off: u32) u32 {
        return switch (off) {
            ofs.adgspcr => self.adgspcr,
            ofs.adhvrefcnt => self.adhvrefcnt,
            ofs.adcmpcr => self.adcmpcr,
            ofs.adcmpanser0 => self.adcmpanser[0],
            ofs.adcmpanser1 => self.adcmpanser[1],
            ofs.adcmplr0 => self.adcmplr[0],
            ofs.adcmplr1 => self.adcmplr[1],
            ofs.adcmpdr0 => self.adcmpdr0,
            ofs.adcmpdr1 => self.adcmpdr1,
            ofs.adcmpsr0 => self.adcmpsr[0],
            ofs.adcmpsr1 => self.adcmpsr[1],
            else => 0,
        };
    }

    pub fn write(self: *Adc120, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_size) return;
        const off = address - win_base;
        if (off < 0x20) {
            self.writeLow(off, value);
            return;
        }
        self.writeHigh(off, value);
    }

    fn writeLow(self: *Adc120, off: u32, value: u32) void {
        switch (off) {
            ofs.adcsr => self.writeAdcsr(@truncate(value)),
            ofs.adansa0 => self.adansa[0] = @truncate(value),
            ofs.adansa1 => self.adansa[1] = @truncate(value),
            ofs.adads0 => self.adads[0] = @truncate(value),
            ofs.adads1 => self.adads[1] = @truncate(value),
            ofs.adadc => self.adadc = @truncate(value),
            ofs.adcer => self.adcer = @truncate(value),
            ofs.adstrgr => self.adstrgr = @truncate(value),
            ofs.adexicr => self.adexicr = @truncate(value),
            ofs.adansb0 => self.adansb[0] = @truncate(value),
            ofs.adansb1 => self.adansb[1] = @truncate(value),
            else => {},
        }
    }

    fn writeHigh(self: *Adc120, off: u32, value: u32) void {
        switch (off) {
            ofs.adgspcr => self.adgspcr = @truncate(value),
            ofs.adhvrefcnt => self.adhvrefcnt = @truncate(value),
            ofs.adcmpcr => self.adcmpcr = @truncate(value),
            ofs.adcmpanser0 => self.adcmpanser[0] = @truncate(value),
            ofs.adcmpanser1 => self.adcmpanser[1] = @truncate(value),
            ofs.adcmplr0 => self.adcmplr[0] = @truncate(value),
            ofs.adcmplr1 => self.adcmplr[1] = @truncate(value),
            ofs.adcmpdr0 => self.adcmpdr0 = @truncate(value),
            ofs.adcmpdr1 => self.adcmpdr1 = @truncate(value),
            ofs.adcmpsr0 => self.adcmpsr[0] &= @as(u16, @truncate(value)),
            ofs.adcmpsr1 => self.adcmpsr[1] &= @as(u16, @truncate(value)),
            else => {},
        }
    }

    fn writeAdcsr(self: *Adc120, val: u16) void {
        self.adcsr = val;
        if ((val & adcsr_bit.adst) != 0) {
            self.runScanA();
            const mode = (val & adcsr_bit.adcs_mask) >> 13;
            if (mode == 0) self.adcsr &= ~adcsr_bit.adst;
        }
    }

    fn runScanA(self: *Adc120) void {
        self.scans_a +|= 1;
        const mask: u32 = @as(u32, self.adansa[0]) | (@as(u32, self.adansa[1]) << 16);
        self.convertChannels(mask);
        if ((self.adexicr & (1 << 8)) != 0) {
            const raw = if (self.injected_tsn_valid) self.injected_tsn_code else default_tsn_code;
            self.adtsdr = self.formatCode(raw);
        }
        if ((self.adexicr & (1 << 9)) != 0) {
            self.adocdr = self.formatCode(default_ocvref_code);
        }
        self.due.push(ra4_events.id.adc0_scan_end);
    }

    fn runScanB(self: *Adc120) void {
        self.scans_b +|= 1;
        const mask: u32 = @as(u32, self.adansb[0]) | (@as(u32, self.adansb[1]) << 16);
        self.convertChannels(mask);
        if ((self.adexicr & (1 << 10)) != 0) {
            const raw = if (self.injected_tsn_valid) self.injected_tsn_code else default_tsn_code;
            self.adtsdr = self.formatCode(raw);
        }
        if ((self.adexicr & (1 << 11)) != 0) {
            self.adocdr = self.formatCode(default_ocvref_code);
        }
        if ((self.adcsr & adcsr_bit.gbadie) != 0) self.due.push(ra4_events.id.adc0_scan_end_b);
    }

    fn convertChannels(self: *Adc120, mask: u32) void {
        var cmp_hit = false;
        for (0..channel_count) |ch| {
            if ((mask & (@as(u32, 1) << @intCast(ch))) == 0) continue;
            const raw: u12 = if (self.injected_valid[ch]) self.injected_code[ch] else default_midscale;
            const formatted = self.formatCode(raw);
            self.addr[ch] = formatted;
            if (self.checkWindowA(ch, formatted)) cmp_hit = true;
        }
        if (cmp_hit and (self.adcmpcr & (1 << 15)) != 0) {
            self.due.push(ra4_events.id.adc0_compare_match);
        }
    }

    fn checkWindowA(self: *Adc120, ch: usize, value: u16) bool {
        if ((self.adcmpcr & (1 << 11)) == 0) return false;
        const bank: usize = if (ch < 16) 0 else 1;
        const bit: u16 = @as(u16, 1) << @intCast(ch % 16);
        if ((self.adcmpanser[bank] & bit) == 0) return false;
        const cond_ge = (self.adcmplr[bank] & bit) != 0;
        const matched = if (cond_ge) value >= self.adcmpdr0 else value < self.adcmpdr0;
        if (matched) self.adcmpsr[bank] |= bit;
        return matched;
    }

    fn formatCode(self: *const Adc120, raw: u12) u16 {
        const right: u16 = raw;
        return if ((self.adcer & (1 << 15)) != 0) right << 4 else right;
    }
};

fn cutWidth(val: u32, width: u3) u32 {
    return switch (width) {
        1 => val & 0xFF,
        2 => val & 0xFFFF,
        else => val,
    };
}

test "ADC120 converts injected channels, TSN, left/right alignment, and emits SCAN_END" {
    var adc = Adc120.init();
    adc.injectMillivolts(0, 1650, 3300);
    adc.injectCode(2, 0x0ABC);
    adc.injectTemperatureCode(1950);

    adc.write(win_base + ofs.adansa0, 2, (1 << 0) | (1 << 2));
    adc.write(win_base + ofs.adexicr, 2, (1 << 8) | (1 << 9));
    adc.write(win_base + ofs.adcsr, 2, adcsr_bit.adst);

    try std.testing.expectEqual(@as(u32, 0), adc.read(win_base + ofs.adcsr, 2) & adcsr_bit.adst);
    try std.testing.expectEqual(@as(u32, 2047), adc.read(win_base + ofs.addr0, 2));
    try std.testing.expectEqual(@as(u32, 0x0ABC), adc.read(win_base + ofs.addr0 + 4, 2));
    try std.testing.expectEqual(@as(u32, 1950), adc.read(win_base + ofs.adtsdr, 2));
    try std.testing.expectEqual(@as(u32, default_ocvref_code), adc.read(win_base + ofs.adocdr, 2));
    try std.testing.expectEqualSlices(u16, &.{ra4_events.id.adc0_scan_end}, adc.takeEvents().slice());
}

test "ADC120 ELC hardware trigger respects TRGE and Window A compare emits event" {
    var adc = Adc120.init();
    adc.injectCode(1, 3000);
    adc.write(win_base + ofs.adansa0, 2, 1 << 1);
    adc.write(win_base + ofs.adcmpdr0, 2, 2500);
    adc.write(win_base + ofs.adcmpanser0, 2, 1 << 1);
    adc.write(win_base + ofs.adcmplr0, 2, 1 << 1); // >= threshold
    adc.write(win_base + ofs.adcmpcr, 2, (1 << 15) | (1 << 11)); // CMPAIE | CMPAE

    adc.triggerGroupA(); // TRGE=0 -> ignored
    try std.testing.expectEqual(@as(u64, 0), adc.scans_a);

    adc.write(win_base + ofs.adcsr, 2, adcsr_bit.trge);
    adc.triggerGroupA();
    try std.testing.expectEqual(@as(u64, 1), adc.scans_a);
    try std.testing.expectEqual(@as(u32, 1 << 1), adc.read(win_base + ofs.adcmpsr0, 2));
    const ev = adc.takeEvents();
    try std.testing.expectEqualSlices(
        u16,
        &.{ ra4_events.id.adc0_compare_match, ra4_events.id.adc0_scan_end },
        ev.slice(),
    );
}
