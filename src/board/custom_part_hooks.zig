//! Additive I2C, SPI, UART, GPIO, PWM (GPT), and ADC hosts and helpers for
//! `CustomPart` plugins (`ra8.board.custom_part.hooks`, RA8EMU-1517).
const std = @import("std");

const adc = @import("ra8_chip").periph.adc;
const gpio = @import("ra8_chip").periph.gpio;
const gpt = @import("ra8_chip").periph.gpt;
const i3c = @import("ra8_chip").periph.i3c;
const riic = @import("ra8_chip").periph.riic;
const sci = @import("ra8_chip").periph.sci;
const spi = @import("ra8_chip").periph.spi;

pub const I2cLine = enum {
    riic,
    i3c,
};

pub const HookError = error{
    InvalidChannel,
    UnavailablePeripheral,
    InvalidReference,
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
};

pub const MountHost = struct {
    riic: *riic.Riic,
    i3c: *i3c.I3c,
    spi: *spi.Spi,
    sci: *sci.Sci,
    pins: *gpio.Gpio,
    pwm: ?*gpt.Gpt = null,
    adc: ?*adc.Adc = null,

    pub fn attachI2c(self: *MountHost, line: I2cLine, device: riic.bus.Device) riic.bus.Error!void {
        switch (line) {
            .riic => try self.riic.attachDevice(device),
            .i3c => try self.i3c.attachDevice(device),
        }
    }

    pub fn attachSpi(self: *MountHost, channel: usize, device: spi.Device) error{InvalidChannel}!void {
        if (channel >= self.spi.channels.len) return error.InvalidChannel;
        self.spi.attachDevice(channel, device);
    }

    pub fn attachUart(self: *MountHost, channel: usize, device: sci.device.Device) error{InvalidChannel}!void {
        if (channel >= self.sci.channels.len) return error.InvalidChannel;
        self.sci.attachDevice(channel, device);
    }

    pub fn observeGpio(
        self: *MountHost,
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, *gpio.Gpio, u8) void,
    ) void {
        self.pins.observe(context, changedFn);
    }

    pub fn setPinInput(self: *MountHost, port: u8, pin: u4, high: bool) void {
        self.pins.setInput(port, pin, high);
    }

    pub fn pullUpPin(self: *MountHost, port: u8, pin: u4) void {
        self.pins.pullUp(port, pin);
    }

    pub fn readPwm(self: *const MountHost, channel: usize) HookError!PwmSample {
        return readPwmChannel(self.pwm, channel);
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
        return injectUartRxOn(self.sci, channel, bytes);
    }

    pub fn spiChannelActive(self: *const MountHost, channel: usize) bool {
        return spiChannelActiveOn(self.spi, channel);
    }
};

pub const TickHost = struct {
    now_ns: u64,
    delta_ns: u64,
    instructions: u32,
    pins: *gpio.Gpio,
    pwm: ?*gpt.Gpt = null,
    adc: ?*adc.Adc = null,
    sci: ?*sci.Sci = null,
    spi: ?*spi.Spi = null,

    pub fn readPwm(self: *const TickHost, channel: usize) HookError!PwmSample {
        return readPwmChannel(self.pwm, channel);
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
        return injectUartRxOn(self.sci, channel, bytes);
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
    return .{
        .channel = channel,
        .running = running,
        .period = period,
        .compare_a = ch.compares.a,
        .compare_b = ch.compares.b,
        .duty_a_permille = if (running) dutyPermille(ch.compares.a, period) else 0,
        .duty_b_permille = if (running) dutyPermille(ch.compares.b, period) else 0,
        .overflows = ch.overflows,
    };
}

/// Inject a raw conversion code into ADC_B result register `ADDR<channel>`.
pub fn injectAdcCodeOn(unit: ?*adc.Adc, channel: usize, code: u16) HookError!void {
    const conv = unit orelse return HookError.UnavailablePeripheral;
    if (channel >= adc.limits.results) return HookError.InvalidChannel;
    const word_index = (adc.off.addr0 + @as(u32, @intCast(channel)) * 4) / 4;
    conv.reg[word_index] = @as(u32, code);
    conv.last_code = code;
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

/// Active-low SPI chip-select edge tracker for stateful SPI custom peripherals.
pub const SpiCsTracker = struct {
    port: u8,
    pin: u4,
    asserted: bool = false,
    frames: u32 = 0,

    pub const Edge = enum { none, asserted, deasserted };

    pub fn poll(self: *SpiCsTracker, pins: *const gpio.Gpio) Edge {
        const now_asserted = !pins.pinLevel(self.port, self.pin);
        if (now_asserted == self.asserted) return .none;
        self.asserted = now_asserted;
        if (now_asserted) {
            self.frames +|= 1;
            return .asserted;
        }
        return .deasserted;
    }
};

/// Bounded line-buffered UART adapter for custom AT/ASCII peripherals on SCI0..SCI9.
pub const UartLineBridge = struct {
    pub const max_line: usize = 256;
    pub const max_reply: usize = 256;

    pub const HandlerFn = *const fn (
        context: *anyopaque,
        line: []const u8,
        reply_buf: []u8,
    ) []const u8;

    context: *anyopaque,
    onLineFn: HandlerFn,
    line_buf: [max_line]u8 = undefined,
    line_len: usize = 0,
    overrun: bool = false,
    reply_buf: [max_reply]u8 = undefined,
    lines_handled: u32 = 0,
    overlong_lines: u32 = 0,

    pub fn init(context: *anyopaque, onLineFn: HandlerFn) UartLineBridge {
        return .{ .context = context, .onLineFn = onLineFn };
    }

    pub fn device(self: *UartLineBridge) sci.device.Device {
        return .{
            .context = self,
            .feedFn = feedThunk,
            .spi_only = false,
        };
    }

    pub fn feed(self: *UartLineBridge, byte: u8) []const u8 {
        if (byte == '\r' or byte == '\n') {
            if (self.line_len == 0 and !self.overrun) return &.{};
            const was_overrun = self.overrun;
            const len = self.line_len;
            self.line_len = 0;
            self.overrun = false;
            if (was_overrun) {
                self.overlong_lines +|= 1;
                return "ERROR\r\n";
            }
            self.lines_handled +|= 1;
            return self.onLineFn(self.context, self.line_buf[0..len], &self.reply_buf);
        }
        if (self.line_len >= self.line_buf.len) {
            self.overrun = true;
            return &.{};
        }
        self.line_buf[self.line_len] = byte;
        self.line_len += 1;
        return &.{};
    }

    fn feedThunk(ctx: *anyopaque, byte: u8) []const u8 {
        const self: *UartLineBridge = @ptrCast(@alignCast(ctx));
        return self.feed(byte);
    }
};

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
