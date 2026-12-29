//! Additive I2C, SPI, UART, GPIO, PWM (GPT), ADC, SDHI, CEU, and SSIE hosts
//! and helpers for `CustomPart` plugins (`ra8.board.custom_part.hooks`).
const std = @import("std");

const adc = @import("ra8_chip").periph.adc;
const bus_card = @import("ra8_components").sd_card.bus_card;
const ceu = @import("ra8_chip").periph.ceu;
const gpio = @import("ra8_chip").periph.gpio;
const gpt = @import("ra8_chip").periph.gpt;
const hx6538 = @import("ra8_chip").vendor.himax.hx6538;
const i3c = @import("ra8_chip").periph.i3c;
pub const media = @import("custom_part_media.zig");
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;
const poeg = @import("ra8_chip").periph.poeg;
const ra4t1 = @import("ra8_chip").vendor.renesas.ra4t1;
const riic = @import("ra8_chip").periph.riic;
const sci = @import("ra8_chip").periph.sci;
const sdhi = @import("ra8_chip").periph.sdhi;
const spi = @import("ra8_chip").periph.spi;
const ssie = @import("ra8_chip").periph.ssie;
const vendor = @import("custom_part_vendor.zig");

pub const AudioTapMeter = media.AudioTapMeter;
pub const CeuSample = media.CeuSample;
pub const SdhiSample = media.SdhiSample;
pub const SpiCsTracker = media.SpiCsTracker;
pub const SsieSample = media.SsieSample;
pub const UartLineBridge = media.UartLineBridge;

pub const I2cLine = enum {
    riic,
    i3c,
};

pub const HookError = error{
    InvalidChannel,
    UnavailablePeripheral,
    InvalidReference,
    CapacityExceeded,
};

/// Live PWM timing snapshot sampled from one RA8 GPT channel (`0..13`).
pub const PwmSample = struct {
    channel: usize,
    running: bool,
    period: u32,
    compare_a: u32,
    compare_b: u32,
    duty_a_permille: u16,
    duty_b_permille: u16,
    overflows: u32,
    output_disabled: bool = false,
    poeg_group: u2 = 0,
    disable_mode_a: gpt.poeg_link.DisableMode = .none,
    disable_mode_b: gpt.poeg_link.DisableMode = .none,
};

pub const MountHost = struct {
    riic: ?*riic.Riic = null,
    i3c: ?*i3c.I3c = null,
    spi: ?*spi.Spi = null,
    sci: ?*sci.Sci = null,
    pins: ?*gpio.Gpio = null,
    pwm: ?*gpt.Gpt = null,
    adc: ?*adc.Adc = null,
    sdhi: ?*sdhi.Sdhi = null,
    host_card: ?*bus_card.Card = null,
    ceu: ?*ceu.Ceu = null,
    ssie: ?*ssie.Ssie = null,
    pin_edges: ?*pin_irq.Queue = null,
    ra4t1: ?*ra4t1.State = null,
    hx6538: ?*hx6538.Periph = null,

    pub fn attachI2c(self: *MountHost, line: I2cLine, device: riic.bus.Device) (HookError || riic.bus.Error)!void {
        switch (line) {
            .riic => try (self.riic orelse return HookError.UnavailablePeripheral).attachDevice(device),
            .i3c => try (self.i3c orelse return HookError.UnavailablePeripheral).attachDevice(device),
        }
    }

    pub fn attachI2cChannel(
        self: *MountHost,
        channel: usize,
        device: riic.bus.Device,
    ) (HookError || riic.bus.Error)!void {
        const ctrl = self.riic orelse return HookError.UnavailablePeripheral;
        ctrl.attachDeviceOn(channel, device) catch |err| return switch (err) {
            error.InvalidChannel => HookError.InvalidChannel,
            else => |e| e,
        };
    }

    pub fn attachSpi(self: *MountHost, channel: usize, device: spi.Device) HookError!void {
        const bank = self.spi orelse return HookError.UnavailablePeripheral;
        if (channel >= bank.channels.len) return HookError.InvalidChannel;
        bank.attachDevice(channel, device);
    }

    pub fn attachUart(self: *MountHost, channel: usize, device: sci.device.Device) HookError!void {
        const bank = self.sci orelse return HookError.UnavailablePeripheral;
        if (channel >= bank.channels.len) return HookError.InvalidChannel;
        bank.attachDevice(channel, device);
    }

    pub fn attachSdCard(self: *MountHost, line: sdhi.line.Line) HookError!void {
        return media.attachSdCardOn(self.sdhi, line);
    }

    pub fn attachHostSdCard(self: *MountHost) HookError!void {
        return media.attachHostSdCardOn(self.sdhi, self.host_card);
    }

    pub fn detachSdCard(self: *MountHost) HookError!void {
        return media.detachSdCardOn(self.sdhi);
    }

    pub fn attachCameraSource(self: *MountHost, source: ceu.camera.frame_source.FrameSource) HookError!void {
        return media.attachCameraSourceOn(self.ceu, source);
    }

    pub fn detachCameraSource(self: *MountHost) HookError!void {
        return media.detachCameraSourceOn(self.ceu);
    }

    pub fn attachAudioTap(self: *MountHost, channel: usize, listener: ssie.tap.Tap) HookError!void {
        return media.attachAudioTapOn(self.ssie, channel, listener);
    }

    pub fn detachAudioTap(self: *MountHost, channel: usize) HookError!void {
        return media.detachAudioTapOn(self.ssie, channel);
    }

    pub fn attachAudioRx(self: *MountHost, channel: usize, source: ssie.tap.RxSource) HookError!void {
        return media.attachAudioRxOn(self.ssie, channel, source);
    }

    pub fn detachAudioRx(self: *MountHost, channel: usize) HookError!void {
        return media.detachAudioRxOn(self.ssie, channel);
    }

    pub fn observeGpio(
        self: *MountHost,
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, *gpio.Gpio, u8) void,
    ) HookError!void {
        const bank = self.pins orelse return HookError.UnavailablePeripheral;
        bank.addObserver(context, changedFn) catch return HookError.CapacityExceeded;
    }

    pub fn unobserveGpio(
        self: *MountHost,
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, *gpio.Gpio, u8) void,
    ) bool {
        const bank = self.pins orelse return false;
        return bank.removeObserver(context, changedFn);
    }

    pub fn setPinInput(self: *MountHost, port: u8, pin: u4, high: bool) void {
        vendor.drivePinInput(self.pins, self.ra4t1, port, pin, high);
    }

    pub fn setPinInputWithIrq(self: *MountHost, port: u8, pin: u4, high: bool) void {
        vendor.drivePinWithIrq(self.pins, self.ra4t1, self.pin_edges, port, pin, high);
    }

    pub fn pullUpPin(self: *MountHost, port: u8, pin: u4) void {
        if (self.pins) |p| p.pullUp(port, pin);
    }

    pub fn readPwm(self: *const MountHost, channel: usize) HookError!PwmSample {
        return readPwmChannel(self.pwm, channel);
    }

    pub fn attachAdc(self: *MountHost, sampler: adc.Sampler) HookError!void {
        return attachAdcOn(self.adc, sampler);
    }

    pub fn detachAdc(self: *MountHost) HookError!void {
        return detachAdcOn(self.adc);
    }

    pub fn injectAdcCode(self: *MountHost, channel: usize, code: u16) HookError!void {
        return injectAdcCodeOn(self.adc, channel, code);
    }

    pub fn injectAdcMillivolts(self: *MountHost, channel: usize, mv: u32, vref_mv: u32, bits: u5) HookError!u16 {
        return injectAdcMillivoltsOn(self.adc, channel, mv, vref_mv, bits);
    }

    pub fn readAdcCode(self: *const MountHost, channel: usize) HookError!u16 {
        return readAdcCodeOn(self.adc, channel);
    }

    pub fn injectUartRx(self: *MountHost, channel: usize, bytes: []const u8) HookError!void {
        return vendor.injectUartRx(self.sci, self.ra4t1, self.hx6538, channel, bytes);
    }

    pub fn spiChannelActive(self: *const MountHost, channel: usize) bool {
        return spiChannelActiveOn(self.spi, channel);
    }
};

pub const TickHost = struct {
    now_ns: u64,
    delta_ns: u64,
    instructions: u32,
    pins: ?*gpio.Gpio = null,
    pwm: ?*gpt.Gpt = null,
    adc: ?*adc.Adc = null,
    sci: ?*sci.Sci = null,
    spi: ?*spi.Spi = null,
    sdhi: ?*sdhi.Sdhi = null,
    host_card: ?*bus_card.Card = null,
    ceu: ?*ceu.Ceu = null,
    ssie: ?*ssie.Ssie = null,
    pin_edges: ?*pin_irq.Queue = null,
    ra4t1: ?*ra4t1.State = null,
    hx6538: ?*hx6538.Periph = null,

    pub fn setPinInput(self: *TickHost, port: u8, pin: u4, high: bool) void {
        vendor.drivePinInput(self.pins, self.ra4t1, port, pin, high);
    }

    pub fn setPinInputWithIrq(self: *TickHost, port: u8, pin: u4, high: bool) void {
        vendor.drivePinWithIrq(self.pins, self.ra4t1, self.pin_edges, port, pin, high);
    }

    pub fn attachSdCard(self: *TickHost, line: sdhi.line.Line) HookError!void {
        return media.attachSdCardOn(self.sdhi, line);
    }

    pub fn attachHostSdCard(self: *TickHost) HookError!void {
        return media.attachHostSdCardOn(self.sdhi, self.host_card);
    }

    pub fn detachSdCard(self: *TickHost) HookError!void {
        return media.detachSdCardOn(self.sdhi);
    }

    pub fn sdhiStats(self: *const TickHost) HookError!SdhiSample {
        return media.readSdhiStats(self.sdhi, self.host_card);
    }

    pub fn attachCameraSource(self: *TickHost, source: ceu.camera.frame_source.FrameSource) HookError!void {
        return media.attachCameraSourceOn(self.ceu, source);
    }

    pub fn detachCameraSource(self: *TickHost) HookError!void {
        return media.detachCameraSourceOn(self.ceu);
    }

    pub fn ceuStats(self: *const TickHost) HookError!CeuSample {
        return media.readCeuStats(self.ceu);
    }

    pub fn attachAudioTap(self: *TickHost, channel: usize, listener: ssie.tap.Tap) HookError!void {
        return media.attachAudioTapOn(self.ssie, channel, listener);
    }

    pub fn detachAudioTap(self: *TickHost, channel: usize) HookError!void {
        return media.detachAudioTapOn(self.ssie, channel);
    }

    pub fn attachAudioRx(self: *TickHost, channel: usize, source: ssie.tap.RxSource) HookError!void {
        return media.attachAudioRxOn(self.ssie, channel, source);
    }

    pub fn detachAudioRx(self: *TickHost, channel: usize) HookError!void {
        return media.detachAudioRxOn(self.ssie, channel);
    }

    pub fn ssieStats(self: *const TickHost, channel: usize) HookError!SsieSample {
        return media.readSsieStats(self.ssie, channel);
    }

    pub fn readPwm(self: *const TickHost, channel: usize) HookError!PwmSample {
        return readPwmChannel(self.pwm, channel);
    }

    pub fn attachAdc(self: *TickHost, sampler: adc.Sampler) HookError!void {
        return attachAdcOn(self.adc, sampler);
    }

    pub fn detachAdc(self: *TickHost) HookError!void {
        return detachAdcOn(self.adc);
    }

    pub fn injectAdcCode(self: *TickHost, channel: usize, code: u16) HookError!void {
        return injectAdcCodeOn(self.adc, channel, code);
    }

    pub fn injectAdcMillivolts(self: *TickHost, channel: usize, mv: u32, vref_mv: u32, bits: u5) HookError!u16 {
        return injectAdcMillivoltsOn(self.adc, channel, mv, vref_mv, bits);
    }

    pub fn readAdcCode(self: *const TickHost, channel: usize) HookError!u16 {
        return readAdcCodeOn(self.adc, channel);
    }

    pub fn adcScanCount(self: *const TickHost) u32 {
        return adcScanCountOn(self.adc);
    }

    pub fn injectUartRx(self: *TickHost, channel: usize, bytes: []const u8) HookError!void {
        return vendor.injectUartRx(self.sci, self.ra4t1, self.hx6538, channel, bytes);
    }

    pub fn spiChannelActive(self: *const TickHost, channel: usize) bool {
        return spiChannelActiveOn(self.spi, channel);
    }
};

/// Sample live period, compare registers, and 0..1000 duty permille from GPT.
pub fn readPwmChannel(unit: ?*const gpt.Gpt, channel: usize) HookError!PwmSample {
    const bank = unit orelse return HookError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return HookError.InvalidChannel;
    const ch = bank.channels[channel];
    const period = ch.periodOrDefault();
    const running = ch.running();
    const poeg_state = bank.outputState(channel);
    const disabled = poeg_state.outputDisabled();
    const duty_a = channelDuty(running, disabled, poeg_state.disable_mode_a, ch.compares.a, period);
    const duty_b = channelDuty(running, disabled, poeg_state.disable_mode_b, ch.compares.b, period);
    return .{
        .channel = channel,
        .running = running,
        .period = period,
        .compare_a = ch.compares.a,
        .compare_b = ch.compares.b,
        .duty_a_permille = duty_a,
        .duty_b_permille = duty_b,
        .overflows = ch.overflows,
        .output_disabled = disabled,
        .poeg_group = poeg_state.poeg_group,
        .disable_mode_a = poeg_state.disable_mode_a,
        .disable_mode_b = poeg_state.disable_mode_b,
    };
}

/// Attach a dynamic analog sampler callback onto ADC_B.
pub fn attachAdcOn(unit: ?*adc.Adc, sampler: adc.Sampler) HookError!void {
    const conv = unit orelse return HookError.UnavailablePeripheral;
    conv.attachSampler(sampler);
}

/// Remove any attached analog sampler callback from ADC_B.
pub fn detachAdcOn(unit: ?*adc.Adc) HookError!void {
    const conv = unit orelse return HookError.UnavailablePeripheral;
    conv.detachSampler();
}

/// Persist a raw conversion code on ADC_B `channel` so scans return it.
pub fn injectAdcCodeOn(unit: ?*adc.Adc, channel: usize, code: u16) HookError!void {
    const conv = unit orelse return HookError.UnavailablePeripheral;
    if (!conv.injectCode(channel, code)) return HookError.InvalidChannel;
}

/// Convert a physical millivolt reading into a clamped `bits`-wide ADC code and store it.
pub fn injectAdcMillivoltsOn(
    unit: ?*adc.Adc,
    channel: usize,
    millivolts: u32,
    vref_mv: u32,
    bits: u5,
) HookError!u16 {
    if (vref_mv == 0 or bits == 0 or bits > 16) return HookError.InvalidReference;
    const max_code: u32 = (@as(u32, 1) << bits) - 1;
    const clamped_mv = @min(millivolts, vref_mv);
    const scaled: u64 = (@as(u64, clamped_mv) * @as(u64, max_code) + (vref_mv / 2)) / vref_mv;
    const code: u16 = @intCast(@min(scaled, max_code));
    try injectAdcCodeOn(unit, channel, code);
    return code;
}

/// Read back the current 16-bit result stored in ADC_B `ADDR<channel>`.
pub fn readAdcCodeOn(unit: ?*const adc.Adc, channel: usize) HookError!u16 {
    const conv = unit orelse return HookError.UnavailablePeripheral;
    if (channel >= adc.limits.results) return HookError.InvalidChannel;
    const word_index = (adc.off.addr0 + @as(u32, @intCast(channel)) * 4) / 4;
    return @truncate(conv.reg[word_index] & 0xFFFF);
}

/// Return how many ADC scan sequences firmware has completed so far.
pub fn adcScanCountOn(unit: ?*const adc.Adc) u32 {
    const conv = unit orelse return 0;
    return conv.scans;
}

/// Push unsolicited asynchronous RX bytes (e.g. Bluetooth URCs) onto an SCI channel.
pub fn injectUartRxOn(unit: ?*sci.Sci, channel: usize, bytes: []const u8) HookError!void {
    const bank = unit orelse return HookError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return HookError.InvalidChannel;
    bank.feed(channel, bytes);
}



/// Report whether a SPI_B channel currently has a wired peripheral device attached.
pub fn spiChannelActiveOn(unit: ?*const spi.Spi, channel: usize) bool {
    const bank = unit orelse return false;
    if (channel >= bank.channels.len) return false;
    return bank.channels[channel].device != null;
}

fn channelDuty(running: bool, disabled: bool, mode: gpt.poeg_link.DisableMode, cmp: u32, period: u32) u16 {
    if (disabled) return if (mode == .high) 1000 else 0;
    return if (running) dutyPermille(cmp, period) else 0;
}

fn dutyPermille(compare: u32, period: u32) u16 {
    if (period == 0 or compare == 0) return 0;
    const clamped = @min(compare, period);
    const scaled: u64 = (@as(u64, clamped) * 1000 + (period / 2)) / period;
    return @intCast(@min(scaled, 1000));
}

test "readPwmChannel computes live duty permille when running and zero when stopped" {
    var bank = gpt.Gpt.init();
    bank.channels[10].period.live = 1000;
    bank.channels[10].compares.a = 250;
    bank.channels[10].compares.b = 750;

    const stopped = try readPwmChannel(&bank, 10);
    try std.testing.expect(!stopped.running);
    try std.testing.expectEqual(@as(u16, 0), stopped.duty_a_permille);

    bank.channels[10].cr |= gpt.control.cst;
    const active = try readPwmChannel(&bank, 10);
    try std.testing.expect(active.running);
    try std.testing.expectEqual(@as(u16, 250), active.duty_a_permille);
    try std.testing.expectEqual(@as(u16, 750), active.duty_b_permille);
    try std.testing.expectError(HookError.InvalidChannel, readPwmChannel(&bank, 99));
}

test "injectAdcMillivoltsOn clamps cleanly and reads back via readAdcCodeOn" {
    var conv = adc.Adc.init();
    const mid = try injectAdcMillivoltsOn(&conv, 3, 1650, 3300, 12);
    try std.testing.expectEqual(@as(u16, 2048), mid);
    try std.testing.expectEqual(@as(u16, 2048), try readAdcCodeOn(&conv, 3));

    const over = try injectAdcMillivoltsOn(&conv, 7, 5000, 3300, 12);
    try std.testing.expectEqual(@as(u16, 4095), over);
    try std.testing.expectError(HookError.InvalidChannel, readAdcCodeOn(&conv, 40));
    try std.testing.expectError(HookError.InvalidReference, injectAdcMillivoltsOn(&conv, 0, 1000, 0, 12));
}

test "UartLineBridge frames AT commands, handles overruns, and injectUartRxOn feeds SCI" {
    const Echo = struct {
        seen: u32 = 0,
        fn handle(ctx: *anyopaque, line: []const u8, buf: []u8) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.seen += 1;
            if (std.mem.eql(u8, line, "AT")) return std.fmt.bufPrint(buf, "OK\r\n", .{}) catch "";
            return std.fmt.bufPrint(buf, "ECHO:{s}\r\n", .{line}) catch "";
        }
    };
    var echo: Echo = .{};
    var bridge = UartLineBridge.init(&echo, Echo.handle);
    const dev = bridge.device();
    try std.testing.expectEqual(@as(usize, 0), dev.feed('A').len);
    try std.testing.expectEqual(@as(usize, 0), dev.feed('T').len);
    try std.testing.expectEqualStrings("OK\r\n", dev.feed('\r'));
    try std.testing.expectEqual(@as(u32, 1), bridge.lines_handled);

    for (0..UartLineBridge.max_line + 4) |_| {
        _ = dev.feed('X');
    }
    try std.testing.expectEqualStrings("ERROR\r\n", dev.feed('\n'));
    try std.testing.expectEqual(@as(u32, 1), bridge.overlong_lines);

    var serial = sci.Sci.init();
    serial.write(sci.regAddress(5, sci.off_ccr0), 4, sci.ccr0.re);
    try injectUartRxOn(&serial, 5, "+READY\r\n");
    try std.testing.expect(serial.channels[5].readable());
}

test "SpiCsTracker counts active-low chip-select frame edges" {
    var pins = gpio.Gpio.init();
    pins.pullUp(4, 2);
    var tracker: SpiCsTracker = .{ .port = 4, .pin = 2 };
    try std.testing.expectEqual(SpiCsTracker.Edge.none, tracker.poll(&pins));
    pins.setInput(4, 2, false);
    try std.testing.expectEqual(SpiCsTracker.Edge.asserted, tracker.poll(&pins));
    try std.testing.expectEqual(@as(u32, 1), tracker.frames);
    pins.setInput(4, 2, true);
    try std.testing.expectEqual(SpiCsTracker.Edge.deasserted, tracker.poll(&pins));
}

test "readPwmChannel surfaces POEG output-disable state and safe duty levels" {
    var shutoff = poeg.Poeg.init();
    var bank = gpt.Gpt.init();
    bank.attachPoeg(&shutoff);
    bank.channels[4].period.live = 1000;
    bank.channels[4].compares.a = 400;
    bank.channels[4].compares.b = 600;
    bank.channels[4].cr |= gpt.control.cst;
    const ch4 = gpt.win_base + 4 * gpt.stride;
    const gtior: u32 = (@as(u32, 1) << gpt.poeg_link.field.oadf_shift) |
        (@as(u32, 3) << gpt.poeg_link.field.obdf_shift);
    bank.write(ch4 + gpt.poeg_link.off.gtior, 4, gtior);
    bank.write(ch4 + gpt.poeg_link.off.gtintad, 4, @as(u32, 1) << gpt.poeg_link.field.grp_shift);

    const running = try readPwmChannel(&bank, 4);
    try std.testing.expect(!running.output_disabled);
    try std.testing.expectEqual(@as(u16, 400), running.duty_a_permille);
    try std.testing.expectEqual(@as(u16, 600), running.duty_b_permille);

    shutoff.write(poeg.groupAddress(1), 4, poeg.field.pide);
    shutoff.setPin(1, true);
    const tripped = try readPwmChannel(&bank, 4);
    try std.testing.expect(tripped.output_disabled);
    try std.testing.expectEqual(@as(u2, 1), tripped.poeg_group);
    try std.testing.expectEqual(gpt.poeg_link.DisableMode.hi_z, tripped.disable_mode_a);
    try std.testing.expectEqual(gpt.poeg_link.DisableMode.high, tripped.disable_mode_b);
    try std.testing.expectEqual(@as(u16, 0), tripped.duty_a_permille);
    try std.testing.expectEqual(@as(u16, 1000), tripped.duty_b_permille);
}

test "injectAdcMillivoltsOn survives a live ADSTRn scan and attachAdcOn samples dynamically" {
    var conv = adc.Adc.init();
    _ = try injectAdcMillivoltsOn(&conv, 3, 2475, 3300, 12);
    const adchcr = (3 << adc.scan.chcr.cnvcs_shift) | (0 + adc.scan.chcr.sgsel_base);
    conv.write(adc.slotAddress(3), 4, adchcr);
    conv.write(adc.win_base + adc.off.addopcrc0 + 3 * adc.limits.slot_stride, 4, 2 << adc.scan.opcrc.adprc_shift);
    conv.write(adc.win_base + adc.off.adsger, 4, 1 << 0);
    conv.write(adc.startAddress(0), 4, adc.field.adst);
    try std.testing.expectEqual(@as(u16, 3071), try readAdcCodeOn(&conv, 3));

    const Dyn = struct {
        fn sample(_: *anyopaque, ch: u32, _: adc.scan.Format) ?u16 {
            return if (ch == 3) 0x0555 else null;
        }
    };
    var dummy: u8 = 0;
    try attachAdcOn(&conv, .{ .context = &dummy, .sampleFn = Dyn.sample });
    conv.write(adc.startAddress(0), 4, adc.field.adst);
    try std.testing.expectEqual(@as(u16, 0x0555), try readAdcCodeOn(&conv, 3));
    try detachAdcOn(&conv);
}
