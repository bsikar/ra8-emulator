//! Extended `CustomPart` SIL/HIL peripheral hooks (`dac`, `acmphs`, `can`,
//! `pdm`, `usb`, `rswitch`, `glcdc`) and per-MCU pin-IRQ routing.
const std = @import("std");

const acmphs = @import("ra8_chip").periph.acmphs;
const adc = @import("ra8_chip").periph.adc;
const board_net = @import("net.zig");
const board_usb = @import("usb/usb.zig");
const canfd = @import("ra8_chip").periph.canfd;
const dac = @import("ra8_chip").periph.dac;
const glcdc = @import("ra8_chip").periph.glcdc;
const gpio = @import("ra8_chip").periph.gpio;
const pdm = @import("ra8_chip").periph.pdm;
const PeripheralSet = @import("ra8_chip").core.machine.memory.PeripheralSet;
const pfs = @import("ra8_chip").periph.pfs;
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;
const sci = @import("ra8_chip").periph.sci;
const spi = @import("ra8_chip").periph.spi;

pub const ExtError = error{
    InvalidChannel,
    UnavailablePeripheral,
    InvalidReference,
};

pub const DacSample = struct {
    channel: usize,
    enabled: bool = false,
    driving: bool = false,
    code: u16 = 0,
    outputs: u32 = 0,
    dark: u32 = 0,
    blocked: u32 = 0,
    peak: u16 = 0,
};

pub const AcmphsSample = struct {
    channel: usize,
    operating: bool = false,
    driving: bool = false,
    inverted: bool = false,
    polls: u32 = 0,
    dark_polls: u32 = 0,
};

pub const CanSample = struct {
    channel: usize,
    running: bool = false,
    global_mode: canfd.Mode = .reset,
    channel_mode: canfd.Mode = .reset,
    sent: u32 = 0,
    lost: u32 = 0,
};

pub const PdmSample = struct {
    channel: usize,
    live: bool = false,
    filled: usize = 0,
    read_samples: u32 = 0,
    overrun: u32 = 0,
    last: u32 = 0,
};

pub const UsbSample = struct {
    vbus: bool = false,
    status: u16 = 0,
    interrupt_line: bool = false,
    loopback: bool = false,
};

pub const RswitchSample = struct {
    tx_frames: u32 = 0,
    rx_frames: u32 = 0,
    port_count: usize = 0,
};

pub const GlcdcSample = struct {
    output_enabled: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    updates: u32 = 0,
    frames: u32 = 0,
};

pub fn readDacOn(unit: ?*const dac.Dac, channel: usize) ExtError!DacSample {
    const bank = unit orelse return ExtError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return ExtError.InvalidChannel;
    const ch = &bank.channels[channel];
    return .{
        .channel = channel,
        .enabled = ch.enabled(),
        .driving = ch.driving(),
        .code = ch.code(),
        .outputs = ch.outputs,
        .dark = ch.dark,
        .blocked = ch.blocked,
        .peak = ch.peak,
    };
}

pub fn readAcmphsOn(unit: ?*const acmphs.Acmphs, channel: usize) ExtError!AcmphsSample {
    const bank = unit orelse return ExtError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return ExtError.InvalidChannel;
    const ch = &bank.channels[channel];
    return .{
        .channel = channel,
        .operating = ch.operating(),
        .driving = ch.driving(),
        .inverted = ch.inverted(),
        .polls = ch.polls,
        .dark_polls = ch.dark_polls,
    };
}

pub fn readCanOn(unit: ?*const canfd.Canfd, channel: usize) ExtError!CanSample {
    const bank = unit orelse return ExtError.UnavailablePeripheral;
    if (channel >= bank.units.len) return ExtError.InvalidChannel;
    const ch = &bank.units[channel];
    return .{
        .channel = channel,
        .running = ch.running(),
        .global_mode = ch.global,
        .channel_mode = ch.channel,
        .sent = ch.sent,
        .lost = ch.lost,
    };
}

pub fn readPdmOn(unit: ?*const pdm.Pdm, channel: usize) ExtError!PdmSample {
    const bank = unit orelse return ExtError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return ExtError.InvalidChannel;
    const ch = &bank.channels[channel];
    return .{
        .channel = channel,
        .live = ch.live(),
        .filled = ch.filled,
        .read_samples = ch.read,
        .overrun = ch.overrun,
        .last = ch.last,
    };
}

pub fn readUsbOn(unit: ?*const board_usb.Usb) ExtError!UsbSample {
    const u = unit orelse return ExtError.UnavailablePeripheral;
    return .{
        .vbus = u.device.vbus,
        .status = u.device.status,
        .interrupt_line = u.device.interruptLine(),
        .loopback = u.cable != null,
    };
}

pub fn readRswitchOn(unit: ?*const board_net.Rswitch) ExtError!RswitchSample {
    const net = unit orelse return ExtError.UnavailablePeripheral;
    return .{
        .tx_frames = net.queues.rings.tx_frames,
        .rx_frames = net.queues.rings.rx_frames,
        .port_count = net.ports.len,
    };
}

pub fn readGlcdcOn(unit: ?*const glcdc.Glcdc) ExtError!GlcdcSample {
    const disp = unit orelse return ExtError.UnavailablePeripheral;
    return .{
        .output_enabled = disp.outputEnabled(),
        .width = disp.panelWidth(),
        .height = disp.panelHeight(),
        .updates = disp.updates(),
        .frames = disp.system.frames,
    };
}

/// Attach a dynamic analog sampler callback onto ADC_B.
pub fn attachAdcOn(unit: ?*adc.Adc, sampler: adc.Sampler) ExtError!void {
    const conv = unit orelse return ExtError.UnavailablePeripheral;
    conv.attachSampler(sampler);
}

/// Remove any attached analog sampler callback from ADC_B.
pub fn detachAdcOn(unit: ?*adc.Adc) ExtError!void {
    const conv = unit orelse return ExtError.UnavailablePeripheral;
    conv.detachSampler();
}

/// Persist a raw conversion code on ADC_B `channel` so scans return it.
pub fn injectAdcCodeOn(unit: ?*adc.Adc, channel: usize, code: u16) ExtError!void {
    const conv = unit orelse return ExtError.UnavailablePeripheral;
    if (!conv.injectCode(channel, code)) return ExtError.InvalidChannel;
}

/// Convert a physical millivolt reading into a clamped `bits`-wide ADC code and store it.
pub fn injectAdcMillivoltsOn(
    unit: ?*adc.Adc,
    channel: usize,
    millivolts: u32,
    vref_mv: u32,
    bits: u5,
) ExtError!u16 {
    if (vref_mv == 0 or bits == 0 or bits > 16) return ExtError.InvalidReference;
    const max_code: u32 = (@as(u32, 1) << bits) - 1;
    const clamped_mv = @min(millivolts, vref_mv);
    const scaled: u64 = (@as(u64, clamped_mv) * @as(u64, max_code) + (vref_mv / 2)) / vref_mv;
    const code: u16 = @intCast(@min(scaled, max_code));
    try injectAdcCodeOn(unit, channel, code);
    return code;
}

pub fn readAdcCodeOn(unit: ?*const adc.Adc, channel: usize) ExtError!u16 {
    const conv = unit orelse return ExtError.UnavailablePeripheral;
    if (channel >= adc.limits.results) return ExtError.InvalidChannel;
    const word_index = (adc.off.addr0 + @as(u32, @intCast(channel)) * 4) / 4;
    return @truncate(conv.reg[word_index] & 0xFFFF);
}

pub fn adcScanCountOn(unit: ?*const adc.Adc) u32 {
    const conv = unit orelse return 0;
    return conv.scans;
}

pub fn injectUartRxOn(unit: ?*sci.Sci, channel: usize, bytes: []const u8) ExtError!void {
    const bank = unit orelse return ExtError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return ExtError.InvalidChannel;
    bank.feed(channel, bytes);
}

pub fn spiChannelActiveOn(unit: ?*const spi.Spi, channel: usize) bool {
    const bank = unit orelse return false;
    if (channel >= bank.channels.len) return false;
    return bank.channels[channel].hasDevice();
}

pub fn dutyPermille(compare: u32, period: u32) u16 {
    if (period == 0 or compare == 0) return 0;
    const clamped = @min(compare, period);
    const scaled: u64 = (@as(u64, clamped) * 1000 + (period / 2)) / period;
    return @intCast(@min(scaled, 1000));
}

const PinIrqEntry = struct { port: u8, pin: u4, irq: u8 };

/// RA8E1 IRQ0..15 pad routing (`R01UH1129EJ0110` Table 19.8 / pin list).
const ra8e1_irq_table = [_]PinIrqEntry{
    .{ .port = 0, .pin = 0, .irq = 6 },
    .{ .port = 0, .pin = 1, .irq = 7 },
    .{ .port = 0, .pin = 2, .irq = 8 },
    .{ .port = 0, .pin = 4, .irq = 9 },
    .{ .port = 0, .pin = 5, .irq = 10 },
    .{ .port = 0, .pin = 6, .irq = 11 },
    .{ .port = 0, .pin = 8, .irq = 12 },
    .{ .port = 0, .pin = 9, .irq = 13 },
    .{ .port = 0, .pin = 10, .irq = 14 },
    .{ .port = 0, .pin = 14, .irq = 4 },
    .{ .port = 0, .pin = 15, .irq = 13 },
    .{ .port = 1, .pin = 0, .irq = 2 },
    .{ .port = 1, .pin = 1, .irq = 1 },
    .{ .port = 1, .pin = 5, .irq = 0 },
    .{ .port = 2, .pin = 5, .irq = 1 },
    .{ .port = 2, .pin = 6, .irq = 0 },
    .{ .port = 4, .pin = 0, .irq = 0 },
    .{ .port = 4, .pin = 1, .irq = 5 },
    .{ .port = 4, .pin = 2, .irq = 4 },
    .{ .port = 4, .pin = 8, .irq = 7 },
    .{ .port = 4, .pin = 9, .irq = 6 },
    .{ .port = 4, .pin = 10, .irq = 5 },
    .{ .port = 4, .pin = 14, .irq = 9 },
    .{ .port = 4, .pin = 15, .irq = 8 },
    .{ .port = 5, .pin = 5, .irq = 14 },
    .{ .port = 5, .pin = 6, .irq = 15 },
    .{ .port = 8, .pin = 4, .irq = 14 },
};

/// RA4T1 IRQ0..15 pad routing (`R01UH0999EJ0140` Table 19.6 / pin list).
const ra4t1_irq_table = [_]PinIrqEntry{
    .{ .port = 0, .pin = 0, .irq = 6 },
    .{ .port = 0, .pin = 1, .irq = 7 },
    .{ .port = 0, .pin = 2, .irq = 8 },
    .{ .port = 0, .pin = 4, .irq = 9 },
    .{ .port = 1, .pin = 0, .irq = 2 },
    .{ .port = 1, .pin = 1, .irq = 1 },
    .{ .port = 1, .pin = 4, .irq = 1 },
    .{ .port = 1, .pin = 5, .irq = 0 },
    .{ .port = 1, .pin = 9, .irq = 4 },
    .{ .port = 1, .pin = 10, .irq = 3 },
    .{ .port = 2, .pin = 5, .irq = 1 },
    .{ .port = 2, .pin = 6, .irq = 0 },
    .{ .port = 3, .pin = 1, .irq = 6 },
    .{ .port = 3, .pin = 2, .irq = 5 },
    .{ .port = 4, .pin = 0, .irq = 0 },
    .{ .port = 4, .pin = 1, .irq = 5 },
    .{ .port = 4, .pin = 2, .irq = 4 },
    .{ .port = 4, .pin = 8, .irq = 7 },
    .{ .port = 4, .pin = 9, .irq = 6 },
};

fn lookupIrq(table: []const PinIrqEntry, port: u8, pin: u4) ?u8 {
    for (table) |entry| {
        if (entry.port == port and entry.pin == pin) return entry.irq;
    }
    return null;
}

/// Resolve the external ICU IRQ channel for `(port, pin)` on a given MCU family.
pub fn pinIrqFor(mcu: PeripheralSet, port: u8, pin: u4) ?u8 {
    return switch (mcu) {
        .ra8_dual => if (pfs.capabilities.get(port, pin).irq) |ch| @as(u8, ch) else null,
        .ra8e1 => lookupIrq(&ra8e1_irq_table, port, pin),
        .ra4t1 => lookupIrq(&ra4t1_irq_table, port, pin),
        .hx6538, .none => null,
    };
}

/// Drive an external GPIO input and enqueue an ICU edge using the target MCU's IRQ map.
pub fn drivePinWithIrqFor(
    pins: *gpio.Gpio,
    edges: ?*pin_irq.Queue,
    mcu: PeripheralSet,
    port: u8,
    pin: u4,
    high: bool,
) void {
    const before = pins.pinLevel(port, pin);
    pins.setInput(port, pin, high);
    const after = pins.pinLevel(port, pin);
    if (before == after) return;
    const queue = edges orelse return;
    const channel = pinIrqFor(mcu, port, pin) orelse return;
    queue.push(.{
        .channel = channel,
        .port = port,
        .pin = pin,
        .falling = !after,
    });
}

const test_pdctr = @import("ra8_chip").periph.pdctr;
const test_prcr = @import("ra8_chip").periph.prcr;

test "extended CustomPart hooks sample DAC, ACMPHS, CANFD, PDM, USB, RSWITCH, and GLCDC" {
    const pdctr = test_pdctr;
    const prcr = test_prcr;

    var analog = dac.Dac.init();
    const dac_s = try readDacOn(&analog, 0);
    try std.testing.expect(!dac_s.enabled);
    try std.testing.expectError(ExtError.InvalidChannel, readDacOn(&analog, 9));
    try std.testing.expectError(ExtError.UnavailablePeripheral, readDacOn(null, 0));

    var cmp = acmphs.Acmphs.init();
    const cmp_s = try readAcmphsOn(&cmp, 0);
    try std.testing.expect(!cmp_s.operating);

    var can = canfd.Canfd.init();
    const can_s = try readCanOn(&can, 0);
    try std.testing.expectEqual(canfd.Mode.reset, can_s.global_mode);

    var mic = pdm.Pdm.init();
    const pdm_s = try readPdmOn(&mic, 0);
    try std.testing.expect(!pdm_s.live);

    var usb: board_usb.Usb = .{};
    usb.device.connectVbus();
    const usb_s = try readUsbOn(&usb);
    try std.testing.expect(usb_s.vbus);

    var net: board_net.Rswitch = .{};
    const net_s = try readRswitchOn(&net);
    try std.testing.expectEqual(@as(usize, 2), net_s.port_count);

    var prot = prcr.Prcr.init();
    var domains = pdctr.Domains.init(&prot);
    var disp = glcdc.Glcdc.init(&domains.graphics);
    const disp_s = try readGlcdcOn(&disp);
    try std.testing.expect(!disp_s.output_enabled);
}

test "drivePinWithIrqFor routes pin IRQs through per-MCU tables" {
    try std.testing.expectEqual(@as(?u8, 13), pinIrqFor(.ra8_dual, 0, 9));
    try std.testing.expectEqual(@as(?u8, 13), pinIrqFor(.ra8e1, 0, 9));
    try std.testing.expectEqual(@as(?u8, 1), pinIrqFor(.ra4t1, 2, 5));
    try std.testing.expectEqual(@as(?u8, null), pinIrqFor(.hx6538, 0, 9));

    var pins = gpio.Gpio.init();
    pins.pullUp(2, 5);
    var edges: pin_irq.Queue = .{};
    drivePinWithIrqFor(&pins, &edges, .ra4t1, 2, 5, false);
    const taken = edges.take();
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqual(@as(u8, 1), taken[0].channel);
    try std.testing.expect(taken[0].falling);
}
