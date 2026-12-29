//! Vendor-MCU (`ra4t1`, `hx6538`) routing helpers for `CustomPart` hosts (RA8EMU-1593).
const adc = @import("ra8_chip").periph.adc;
const gpio = @import("ra8_chip").periph.gpio;
const hx6538 = @import("ra8_chip").vendor.himax.hx6538;
const media = @import("custom_part_media.zig");
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;
const ra4t1 = @import("ra8_chip").vendor.renesas.ra4t1;
const sci = @import("ra8_chip").periph.sci;
const spi = @import("ra8_chip").periph.spi;

pub const Error = error{
    InvalidChannel,
    InvalidReference,
    UnavailablePeripheral,
};

pub fn drivePinInput(ra8_pins: ?*gpio.Gpio, ra4: ?*ra4t1.State, port: u8, pin: u4, high: bool) void {
    if (ra8_pins) |p| p.setInput(port, pin, high) else if (ra4) |r| r.port.setInput(port, pin, high);
}

pub fn drivePinWithIrq(
    ra8_pins: ?*gpio.Gpio,
    ra4: ?*ra4t1.State,
    edges: ?*pin_irq.Queue,
    port: u8,
    pin: u4,
    high: bool,
) void {
    if (ra8_pins) |p| {
        media.drivePinWithIrq(p, edges, port, pin, high);
    } else if (ra4) |r| {
        r.port.setInput(port, pin, high);
    }
}

pub fn injectUartRx(
    ra8_sci: ?*sci.Sci,
    ra4: ?*ra4t1.State,
    hx: ?*hx6538.Periph,
    channel: usize,
    bytes: []const u8,
) Error!void {
    if (ra8_sci) |bank| {
        if (channel >= bank.channels.len) return Error.InvalidChannel;
        bank.feed(channel, bytes);
        return;
    }
    if (hx) |periph| {
        if (channel >= periph.uarts.channels.len) return Error.InvalidChannel;
        for (bytes) |byte| {
            periph.uarts.channels[channel].pushRx(byte);
        }
        return;
    }
    if (ra4) |state| {
        const slot: u1 = switch (channel) {
            0 => 0,
            9 => 1,
            else => return Error.InvalidChannel,
        };
        for (bytes) |byte| {
            _ = state.sci.pushRx(slot, byte);
        }
        return;
    }
    return Error.UnavailablePeripheral;
}

pub fn attachAdcOn(unit: ?*adc.Adc, sampler: adc.Sampler) Error!void {
    const conv = unit orelse return Error.UnavailablePeripheral;
    conv.attachSampler(sampler);
}

pub fn detachAdcOn(unit: ?*adc.Adc) Error!void {
    const conv = unit orelse return Error.UnavailablePeripheral;
    conv.detachSampler();
}

pub fn injectAdcCodeOn(unit: ?*adc.Adc, channel: usize, code: u16) Error!void {
    const conv = unit orelse return Error.UnavailablePeripheral;
    if (!conv.injectCode(channel, code)) return Error.InvalidChannel;
}

pub fn injectAdcMillivoltsOn(unit: ?*adc.Adc, channel: usize, millivolts: u32, vref_mv: u32, bits: u5) Error!u16 {
    if (vref_mv == 0 or bits == 0 or bits > 16) return Error.InvalidReference;
    const max_code: u32 = (@as(u32, 1) << bits) - 1;
    const clamped_mv = @min(millivolts, vref_mv);
    const scaled: u64 = (@as(u64, clamped_mv) * @as(u64, max_code) + (vref_mv / 2)) / vref_mv;
    const code: u16 = @intCast(@min(scaled, max_code));
    try injectAdcCodeOn(unit, channel, code);
    return code;
}

pub fn readAdcCodeOn(unit: ?*const adc.Adc, channel: usize) Error!u16 {
    const conv = unit orelse return Error.UnavailablePeripheral;
    if (channel >= adc.limits.results) return Error.InvalidChannel;
    const word_index = (adc.off.addr0 + @as(u32, @intCast(channel)) * 4) / 4;
    return @truncate(conv.reg[word_index] & 0xFFFF);
}

pub fn adcScanCountOn(unit: ?*const adc.Adc) u32 {
    const conv = unit orelse return 0;
    return conv.scans;
}

pub fn injectUartRxOn(unit: ?*sci.Sci, channel: usize, bytes: []const u8) Error!void {
    const bank = unit orelse return Error.UnavailablePeripheral;
    if (channel >= bank.channels.len) return Error.InvalidChannel;
    bank.feed(channel, bytes);
}

pub fn spiChannelActiveOn(unit: ?*const spi.Spi, channel: usize) bool {
    const bank = unit orelse return false;
    if (channel >= bank.channels.len) return false;
    return bank.channels[channel].device != null;
}
