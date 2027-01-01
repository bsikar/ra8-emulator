//! Media, storage, audio, camera, and pin-IRQ helpers for `CustomPart` plugins
//! (`ra8.board.custom_part_media`).
//!
//! Kept alongside `custom_part_hooks.zig` so both files stay focused and under
//! the 400-line gate cap.
const std = @import("std");

const bus_card = @import("ra8_components").sd_card.bus_card;
const bus_line = @import("ra8_components").sd_card.bus_line;
const ceu = @import("ra8_chip").periph.ceu;
const gpio = @import("ra8_chip").periph.gpio;
const pfs = @import("ra8_chip").periph.pfs;
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;
const sci = @import("ra8_chip").periph.sci;
const sdhi = @import("ra8_chip").periph.sdhi;
const ssie = @import("ra8_chip").periph.ssie;

pub const MediaError = error{
    InvalidChannel,
    UnavailablePeripheral,
    CapacityExceeded,
};

/// Live SDHI controller and backing card counters.
pub const SdhiSample = struct {
    reads: u32 = 0,
    writes: u32 = 0,
    held_blocks: u32 = 0,
    capacity_blocks: u32 = 0,
    can_transfer: bool = false,
};

/// Live CEU parallel camera capture counters.
pub const CeuSample = struct {
    arms: u32 = 0,
    frames: u32 = 0,
    last_width: u32 = 0,
    last_lines: u32 = 0,
    last_bytes: u32 = 0,
    declined: u32 = 0,
};

/// Live SSIE I2S channel activity and decoded stream shape.
pub const SsieSample = struct {
    channel: usize,
    transmitting: bool = false,
    receiving: bool = false,
    transmitted: u32 = 0,
    staged: usize = 0,
    dropped: u32 = 0,
    last_tx: u32 = 0,
    shape: ?ssie.tap.Shape = null,
};

/// Reusable PCM TX audio tap for `SSIE0`/`SSIE1` that tracks frame counts,
/// peak/RMS amplitude, DC offset, and an honest signal-to-noise estimate.
pub const AudioTapMeter = struct {
    data_bits: u6 = 16,
    channels: u4 = 2,
    right_justified: bool = false,
    words: u64 = 0,
    frames: u64 = 0,
    peak_abs: u32 = 0,
    sum_abs: u64 = 0,
    sum_signed: i64 = 0,
    sum_sq: u128 = 0,
    last_word: u32 = 0,

    pub fn tap(self: *AudioTapMeter) ssie.tap.Tap {
        return .{ .context = self, .sample = onSampleThunk };
    }

    pub fn configure(self: *AudioTapMeter, shape: ssie.tap.Shape) void {
        self.data_bits = shape.data_bits;
        self.channels = @max(shape.channels, 1);
        self.right_justified = shape.right_justified;
    }

    pub fn reset(self: *AudioTapMeter) void {
        self.words = 0;
        self.frames = 0;
        self.peak_abs = 0;
        self.sum_abs = 0;
        self.sum_signed = 0;
        self.sum_sq = 0;
        self.last_word = 0;
    }

    pub fn feedWord(self: *AudioTapMeter, word: u32) void {
        self.last_word = word;
        self.words +%= 1;
        const ch = @max(@as(u64, self.channels), 1);
        self.frames = self.words / ch;
        const signed = decodeSigned(word, self.data_bits, self.right_justified);
        const abs_val: u32 = @intCast(@abs(signed));
        if (abs_val > self.peak_abs) self.peak_abs = abs_val;
        self.sum_abs +|= abs_val;
        self.sum_signed +|= signed;
        self.sum_sq +|= @as(u128, abs_val) * @as(u128, abs_val);
    }

    pub fn fullScale(self: *const AudioTapMeter) u32 {
        const bits: u6 = if (self.data_bits == 0 or self.data_bits > 32) 16 else self.data_bits;
        return @as(u32, @intCast((@as(u64, 1) << @intCast(bits - 1)) - 1));
    }

    pub fn peakPermille(self: *const AudioTapMeter) u16 {
        const fs = self.fullScale();
        if (self.words == 0 or fs == 0) return 0;
        const scaled = (@as(u64, self.peak_abs) * 1000 + (fs / 2)) / fs;
        return @intCast(@min(scaled, 1000));
    }

    pub fn rmsPermille(self: *const AudioTapMeter) u16 {
        const fs = self.fullScale();
        if (self.words == 0 or fs == 0) return 0;
        const mean_sq: u64 = @intCast(@min(self.sum_sq / self.words, std.math.maxInt(u64)));
        const rms: u64 = std.math.sqrt(mean_sq);
        const scaled = (rms * 1000 + (fs / 2)) / fs;
        return @intCast(@min(scaled, 1000));
    }

    pub fn dcOffsetPermille(self: *const AudioTapMeter) i16 {
        const fs: i64 = @intCast(self.fullScale());
        if (self.words == 0 or fs == 0) return 0;
        const mean: i64 = @divTrunc(self.sum_signed, @as(i64, @intCast(self.words)));
        const scaled = @divTrunc(mean * 1000, fs);
        return @intCast(std.math.clamp(scaled, -1000, 1000));
    }

    /// Honest quantization/dynamic SNR estimate in tenths of dB (`null` until
    /// real non-silent PCM samples arrive).
    pub fn snrDbTenths(self: *const AudioTapMeter) ?i32 {
        if (self.words == 0 or self.sum_sq == 0) return null;
        const mean_sq: f64 = @as(f64, @floatFromInt(self.sum_sq)) / @as(f64, @floatFromInt(self.words));
        if (mean_sq <= 0.0) return null;
        // 1-LSB quantization noise variance is 1/12.
        const ratio = mean_sq * 12.0;
        const db = 10.0 * @log10(ratio);
        return @intFromFloat(@round(db * 10.0));
    }

    fn onSampleThunk(ctx: *anyopaque, word: u32) void {
        const self: *AudioTapMeter = @ptrCast(@alignCast(ctx));
        self.feedWord(word);
    }
};

fn decodeSigned(word: u32, data_bits: u6, right_justified: bool) i64 {
    const shape: ssie.tap.Shape = .{
        .data_bits = if (data_bits == 0 or data_bits > 32) 16 else data_bits,
        .channels = 2,
        .right_justified = right_justified,
    };
    const raw = shape.value(word);
    const bits = shape.data_bits;
    if (bits >= 32) return @as(i32, @bitCast(raw));
    const sign_bit: u32 = @as(u32, 1) << @intCast(bits - 1);
    if (raw & sign_bit == 0) return @intCast(raw);
    const mask: u32 = (@as(u32, 1) << @intCast(bits)) - 1;
    const mag = ((~raw) & mask) + 1;
    return -@as(i64, @intCast(mag));
}

pub fn attachSdCardOn(unit: ?*sdhi.Sdhi, line: sdhi.line.Line) MediaError!void {
    const ctrl = unit orelse return MediaError.UnavailablePeripheral;
    ctrl.card = line;
}

pub fn attachHostSdCardOn(unit: ?*sdhi.Sdhi, card: ?*bus_card.Card) MediaError!void {
    const ctrl = unit orelse return MediaError.UnavailablePeripheral;
    const host = card orelse return MediaError.UnavailablePeripheral;
    ctrl.card = bus_line.line(host);
}

pub fn detachSdCardOn(unit: ?*sdhi.Sdhi) MediaError!void {
    const ctrl = unit orelse return MediaError.UnavailablePeripheral;
    ctrl.card = sdhi.line.absent;
}

pub fn readSdhiStats(unit: ?*const sdhi.Sdhi, card: ?*const bus_card.Card) MediaError!SdhiSample {
    const ctrl = unit orelse return MediaError.UnavailablePeripheral;
    return .{
        .reads = ctrl.reads,
        .writes = ctrl.writes,
        .held_blocks = ctrl.card.held(),
        .capacity_blocks = if (card) |c| c.capacity() else 0,
        .can_transfer = ctrl.card.canTransfer(),
    };
}

pub fn attachCameraSourceOn(
    unit: ?*ceu.Ceu,
    source: ceu.camera.frame_source.FrameSource,
) MediaError!void {
    const cap = unit orelse return MediaError.UnavailablePeripheral;
    cap.source.close();
    cap.source = source;
}

pub fn detachCameraSourceOn(unit: ?*ceu.Ceu) MediaError!void {
    const cap = unit orelse return MediaError.UnavailablePeripheral;
    cap.source.close();
    cap.source = ceu.camera.gradient.source();
}

pub fn readCeuStats(unit: ?*const ceu.Ceu) MediaError!CeuSample {
    const cap = unit orelse return MediaError.UnavailablePeripheral;
    return .{
        .arms = cap.arms,
        .frames = cap.frames,
        .last_width = cap.last_width,
        .last_lines = cap.last_lines,
        .last_bytes = cap.last_bytes,
        .declined = cap.declined,
    };
}

pub fn attachAudioTapOn(unit: ?*ssie.Ssie, channel: usize, listener: ssie.tap.Tap) MediaError!void {
    const bank = unit orelse return MediaError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return MediaError.InvalidChannel;
    bank.channels[channel].addListener(listener) catch return MediaError.CapacityExceeded;
}

pub fn removeAudioTapOn(unit: ?*ssie.Ssie, channel: usize, listener: ssie.tap.Tap) MediaError!bool {
    const bank = unit orelse return MediaError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return MediaError.InvalidChannel;
    return bank.channels[channel].removeListener(listener);
}

pub fn detachAudioTapOn(unit: ?*ssie.Ssie, channel: usize) MediaError!void {
    const bank = unit orelse return MediaError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return MediaError.InvalidChannel;
    bank.channels[channel].clearListeners();
}

pub fn attachAudioRxOn(unit: ?*ssie.Ssie, channel: usize, source: ssie.tap.RxSource) MediaError!void {
    const bank = unit orelse return MediaError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return MediaError.InvalidChannel;
    bank.channels[channel].rx_source = source;
}

pub fn detachAudioRxOn(unit: ?*ssie.Ssie, channel: usize) MediaError!void {
    const bank = unit orelse return MediaError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return MediaError.InvalidChannel;
    bank.channels[channel].rx_source = null;
}

pub fn readSsieStats(unit: ?*const ssie.Ssie, channel: usize) MediaError!SsieSample {
    const bank = unit orelse return MediaError.UnavailablePeripheral;
    if (channel >= bank.channels.len) return MediaError.InvalidChannel;
    const ch = bank.channels[channel];
    return .{
        .channel = channel,
        .transmitting = ch.transmitting(),
        .receiving = ch.receiving(),
        .transmitted = ch.transmitted,
        .staged = ch.staged(),
        .dropped = ch.dropped(),
        .last_tx = ch.last,
        .shape = ssie.tap.shape(ch.ssicr),
    };
}

/// Drive an external GPIO input and enqueue a matching ICU pin-IRQ edge when
/// the live level actually changes on an IRQ-capable pad.
pub fn drivePinWithIrq(
    pins: *gpio.Gpio,
    edges: ?*pin_irq.Queue,
    port: u8,
    pin: u4,
    high: bool,
) void {
    const before = pins.pinLevel(port, pin);
    pins.setInput(port, pin, high);
    const after = pins.pinLevel(port, pin);
    if (before == after) return;
    const queue = edges orelse return;
    const pad = pfs.capabilities.get(port, pin);
    const channel = pad.irq orelse return;
    queue.push(.{
        .channel = channel,
        .port = port,
        .pin = pin,
        .falling = !after,
    });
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

test "AudioTapMeter measures peak, RMS, DC offset, and honest SNR from real SSIE words" {
    var bank = ssie.Ssie.init();
    var meter: AudioTapMeter = .{ .data_bits = 16, .channels = 2, .right_justified = true };
    try attachAudioTapOn(&bank, 1, meter.tap());
    try std.testing.expectEqual(@as(?i32, null), meter.snrDbTenths());

    const ch1 = ssie.channelAddress(1);
    bank.write(ch1 + ssie.off_ssicr, 4, ssie.field.ten | (1 << ssie.tap.dwl_shift) | ssie.tap.pdta);
    // Alternating +/-16384 (~50% full-scale square wave -> peak 500 permille, RMS 500 permille, DC 0).
    const pos: u32 = 16384;
    const neg: u32 = @as(u16, @bitCast(@as(i16, -16384)));
    bank.write(ch1 + ssie.off_ssiftdr, 4, pos);
    bank.write(ch1 + ssie.off_ssiftdr, 4, neg);
    bank.write(ch1 + ssie.off_ssiftdr, 4, pos);
    bank.write(ch1 + ssie.off_ssiftdr, 4, neg);

    try std.testing.expectEqual(@as(u64, 4), meter.words);
    try std.testing.expectEqual(@as(u64, 2), meter.frames);
    try std.testing.expectEqual(@as(u16, 500), meter.peakPermille());
    try std.testing.expectEqual(@as(u16, 500), meter.rmsPermille());
    try std.testing.expectEqual(@as(i16, 0), meter.dcOffsetPermille());
    try std.testing.expect(meter.snrDbTenths().? > 900);

    const stats = try readSsieStats(&bank, 1);
    try std.testing.expect(stats.transmitting);
    try std.testing.expectEqual(@as(u32, 4), stats.transmitted);
    try std.testing.expectEqual(@as(u6, 16), stats.shape.?.data_bits);
    try detachAudioTapOn(&bank, 1);
    try std.testing.expectError(MediaError.InvalidChannel, readSsieStats(&bank, 9));
}

test "SDHI, CEU, and drivePinWithIrq helpers wire cleanly and report stats" {
    var ctrl = sdhi.Sdhi.init();
    var card = bus_card.Card.init(std.testing.allocator);
    defer card.deinit();

    try attachHostSdCardOn(&ctrl, &card);
    const attached = try readSdhiStats(&ctrl, &card);
    try std.testing.expectEqual(card.capacity(), attached.capacity_blocks);
    try detachSdCardOn(&ctrl);
    try std.testing.expect(!ctrl.card.canTransfer());

    var cap = ceu.Ceu.init();
    const ceu_stats = try readCeuStats(&cap);
    try std.testing.expectEqual(@as(u32, 0), ceu_stats.frames);
    try detachCameraSourceOn(&cap);

    var pins = gpio.Gpio.init();
    pins.pullUp(0, 9);
    var edges: pin_irq.Queue = .{};
    drivePinWithIrq(&pins, &edges, 0, 9, false);
    const taken = edges.take();
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqual(@as(u8, 13), taken[0].channel);
    try std.testing.expect(taken[0].falling);
}
