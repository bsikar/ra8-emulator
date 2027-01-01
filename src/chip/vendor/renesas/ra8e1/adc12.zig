//! RA8E1 12-bit A/D Converter (`ADC120` @ `0x4033_2000`, `ADC121` @ `0x4033_2200`)
//! and TSN factory calibration words (`R_TSN_CAL_BASE` @ `0x4011_B17C`).
//!
//! Register offsets follow `R01UH1129EJ0110` Ch 48 and Renesas CMSIS `R7FA8E1AF.h`.
const std = @import("std");

const Bounded = @import("../../../core/bounded.zig").Bounded;
const lanes = @import("../../../periph/lanes.zig");
const periph = @import("../../../periph/registry.zig");
const tsn_cal_consts = @import("../../../periph/adc/tsn_cal.zig").code;

pub const adc0_base: u32 = 0x4033_2000;
pub const adc1_base: u32 = 0x4033_2200;
pub const win_span: u32 = 0x200;
pub const tsn_cal_base: u32 = 0x4011_B17C;
pub const tsn_cal_span: u32 = 0x8;
pub const channel_count: usize = 29;
const midscale_12bit: u16 = 0x0800;
const temperature_code: u16 = 1800;

pub const off = struct {
    pub const adcsr: u32 = 0x000;
    pub const adansa0: u32 = 0x004;
    pub const adansa1: u32 = 0x006;
    pub const adexicr: u32 = 0x012;
    pub const adtsdr: u32 = 0x01A;
    pub const adocdr: u32 = 0x01C;
    pub const addr0: u32 = 0x020;
};

pub const field = struct {
    pub const adst: u16 = 1 << 15;
    pub const adie: u16 = 1 << 12;
    pub const tss: u16 = 1 << 8;
};

pub const event = struct {
    pub const adc0_scan_end: u16 = 0x1AE;
    pub const adc1_scan_end: u16 = 0x1B5;
};

pub const Due = Bounded(u16, 1);

pub const Adc12 = struct {
    base: u32,
    scan_end_event: u16,
    shadow: [win_span / 4]u32 = @splat(0),
    injected: [channel_count]?u16 = @splat(null),
    scans: u32 = 0,
    pending: bool = false,

    pub fn init(base: u32, scan_end_event: u16) Adc12 {
        return .{ .base = base, .scan_end_event = scan_end_event };
    }

    pub fn injectCode(self: *Adc12, channel: usize, code: u16) void {
        if (channel >= channel_count) return;
        self.injected[channel] = code & 0x0FFF;
    }

    pub fn dueEvents(self: *Adc12) Due {
        var due = Due{};
        if (!self.pending) return due;
        self.pending = false;
        due.appendAssumeCapacity(self.scan_end_event);
        return due;
    }

    pub fn read(self: *const Adc12, address: u32, width: u3) u32 {
        const offset = address -% self.base;
        if (offset >= win_span) return 0;
        return lanes.part(self.shadow[offset / 4], lanes.lane(offset), width);
    }

    pub fn write(self: *Adc12, address: u32, width: u3, value: u32) void {
        const offset = address -% self.base;
        if (offset >= win_span) return;
        const idx = offset / 4;
        self.shadow[idx] = lanes.merge(self.shadow[idx], lanes.lane(offset), width, value);
        if (idx == 0) {
            const adcsr: u16 = @truncate(self.shadow[0]);
            if ((adcsr & field.adst) != 0) {
                self.runScan(adcsr);
                self.shadow[0] &= ~@as(u32, field.adst);
            }
        }
    }

    fn runScan(self: *Adc12, adcsr: u16) void {
        const ansa0: u16 = @truncate(self.shadow[off.adansa0 / 4]);
        const ansa1: u16 = @truncate(self.shadow[off.adansa0 / 4] >> 16);
        const mask: u32 = @as(u32, ansa0) | (@as(u32, ansa1) << 16);
        for (0..channel_count) |ch| {
            if ((mask & (@as(u32, 1) << @intCast(ch))) == 0) continue;
            const code = self.injected[ch] orelse midscale_12bit;
            self.writeHalf(off.addr0 + @as(u32, @intCast(ch)) * 2, code);
        }
        if ((self.readHalf(off.adexicr) & field.tss) != 0) self.writeHalf(off.adtsdr, temperature_code);
        self.scans +%= 1;
        if ((adcsr & field.adie) != 0) self.pending = true;
    }

    fn readHalf(self: *const Adc12, offset: u32) u16 {
        return @truncate(lanes.part(self.shadow[offset / 4], lanes.lane(offset), 2));
    }

    fn writeHalf(self: *Adc12, offset: u32, value: u16) void {
        const idx = offset / 4;
        self.shadow[idx] = lanes.merge(self.shadow[idx], lanes.lane(offset), 2, value);
    }

    pub fn block(self: *Adc12, name: []const u8) periph.Block {
        return .{
            .name = name,
            .base = self.base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
    const self: *Adc12 = @ptrCast(@alignCast(ctx));
    return self.read(address, width);
}

fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Adc12 = @ptrCast(@alignCast(ctx));
    self.write(address, width, value);
}

/// Read-only RA8E1 TSN factory calibration window (`0x4011_B17C..0x4011_B183`).
pub const TsnCal = struct {
    high: u32 = tsn_cal_consts.high,
    low: u32 = tsn_cal_consts.low,

    pub fn read(self: *const TsnCal, address: u32, width: u3) u32 {
        const offset = address -% tsn_cal_base;
        if (offset >= tsn_cal_span) return 0;
        const word = if (offset < 4) self.high else self.low;
        return lanes.part(word, lanes.lane(offset), width);
    }

    pub fn block(self: *TsnCal) periph.Block {
        return .{
            .name = "RA8E1 TSN_CAL",
            .base = tsn_cal_base,
            .size = tsn_cal_span,
            .context = self,
            .readFn = tsnReadThunk,
            .writeFn = tsnWriteThunk,
        };
    }
};

fn tsnReadThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
    const self: *TsnCal = @ptrCast(@alignCast(ctx));
    return self.read(address, width);
}

fn tsnWriteThunk(_: *anyopaque, _: u32, _: u3, _: u32) void {}

test "RA8E1 ADC12 scans selected channels, reads TSN temperature, and raises scan-end event" {
    var unit = Adc12.init(adc0_base, event.adc0_scan_end);
    unit.injectCode(2, 0x0ABC);
    unit.write(adc0_base + off.adansa0, 2, (1 << 0) | (1 << 2));
    unit.write(adc0_base + off.adexicr, 2, field.tss);
    unit.write(adc0_base + off.adcsr, 2, field.adst | field.adie);

    try std.testing.expectEqual(@as(u32, 0), unit.read(adc0_base + off.adcsr, 2) & field.adst);
    try std.testing.expectEqual(@as(u32, midscale_12bit), unit.read(adc0_base + off.addr0, 2));
    try std.testing.expectEqual(@as(u32, 0x0ABC), unit.read(adc0_base + off.addr0 + 4, 2));
    try std.testing.expectEqual(@as(u32, temperature_code), unit.read(adc0_base + off.adtsdr, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.scans);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(event.adc0_scan_end, due.get(0));

    var cal: TsnCal = .{};
    try std.testing.expectEqual(tsn_cal_consts.high, cal.read(tsn_cal_base, 4));
    try std.testing.expectEqual(tsn_cal_consts.low, cal.read(tsn_cal_base + 4, 4));
}
