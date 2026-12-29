//! Per-board LogicRecorder & AudioRing taps for cluster runs (RA8EMU-1599).
//!
//! Hooks guest `pins`, `serial` (unrouted SCI channels), `spi`, `wire` (RIIC),
//! `audio` (SSIE), and `analog` (DAC_B) into the cluster's shared `LogicRecorder`
//! and `AudioRing` without blocking inside peripheral callbacks.
const std = @import("std");

const codecs = @import("bridge_codecs.zig");
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");

const gpio = ra8_chip.periph.gpio;
const lab = ra8_session.lab;
const sci = ra8_chip.periph.sci;
const ssie = ra8_chip.periph.ssie;

const default_uart_bit_ns: u64 = 8_680; // 115200 baud
const default_bus_half_ns: u64 = 50;

const GpioChangeEvent = struct {
    port: u8,
    levels: u16,
    changed: u16,
    ts_ns: u64,
};

const SpiLogicCh = struct {
    sck: u16,
    sdo: u16,
    sdi: u16,
};

const I2cLogicCh = struct {
    scl: u16,
    sda: u16,
};

/// Captures per-board digital bus transitions and audio samples into shared lab recorders.
pub const RecorderTap = struct {
    name: []const u8 = "",
    board: ?*ra8_board.board.Board = null,
    logic_rec: ?*lab.logic.LogicRecorder = null,
    audio_ring: ?*lab.audio_ring.AudioRing = null,

    spi_frames_seen: [2]u32 = .{ 0, 0 },
    riic_sent_seen: [3]u32 = .{ 0, 0, 0 },
    riic_rx_seen: [3]u32 = .{ 0, 0, 0 },
    dac_outputs_seen: [2]u32 = .{ 0, 0 },

    gpio_buf: [128]GpioChangeEvent = undefined,
    gpio_len: usize = 0,

    gpio_channels: [gpio.port_count][16]?u16 = @splat(@splat(null)),
    sci_channels: [sci.channels]?u16 = @splat(null),
    spi_channels: [2]?SpiLogicCh = .{ null, null },
    i2c_channels: [3]?I2cLogicCh = .{ null, null, null },

    pub fn attach(
        self: *RecorderTap,
        name: []const u8,
        board: *ra8_board.board.Board,
        rec: *lab.logic.LogicRecorder,
        audio: *lab.audio_ring.AudioRing,
    ) void {
        self.name = name;
        self.board = board;
        self.logic_rec = rec;
        self.audio_ring = audio;
        board.pins.observeEvents(.{ .context = self, .changedFn = onGpioChanged });
        board.audio.channels[0].addListener(.{ .context = self, .sample = onSsie0Sample }) catch |err| {
            std.log.warn("cluster ssie0 listener full: {s}", .{@errorName(err)});
        };
        board.audio.channels[1].addListener(.{ .context = self, .sample = onSsie1Sample }) catch |err| {
            std.log.warn("cluster ssie1 listener full: {s}", .{@errorName(err)});
        };
    }

    pub fn detach(self: *RecorderTap) void {
        const board = self.board orelse return;
        board.pins.event_tap = null;
        _ = board.audio.channels[0].removeListener(.{ .context = self, .sample = onSsie0Sample });
        _ = board.audio.channels[1].removeListener(.{ .context = self, .sample = onSsie1Sample });
        self.board = null;
    }

    pub fn flush(self: *RecorderTap, allocator: std.mem.Allocator, now_ns: u64) !void {
        try self.flushGpio(allocator);
        try self.flushSpi(allocator, now_ns);
        try self.flushRiic(allocator, now_ns);
        self.flushDac();
    }

    pub fn recordUnroutedSci(
        self: *RecorderTap,
        allocator: std.mem.Allocator,
        channel: usize,
        ts_ns: u64,
        byte: u8,
    ) !void {
        const rec = self.logic_rec orelse return;
        if (channel >= sci.channels) return;
        const ch = self.sci_channels[channel] orelse blk: {
            var label: [32]u8 = undefined;
            const ch_name = std.fmt.bufPrint(&label, "{s}_SCI{d}_TX", .{ self.name, channel }) catch return;
            const id = rec.addChannel(ch_name, .uart, 1, 1) catch return;
            self.sci_channels[channel] = id;
            break :blk id;
        };
        try rec.recordUartByte(allocator, ts_ns, default_uart_bit_ns, ch, byte);
    }

    fn flushGpio(self: *RecorderTap, allocator: std.mem.Allocator) !void {
        const rec = self.logic_rec orelse return;
        const count = self.gpio_len;
        self.gpio_len = 0;
        for (self.gpio_buf[0..count]) |ev| {
            if (ev.port >= gpio.port_count) continue;
            try self.flushGpioPort(allocator, rec, ev);
        }
    }

    fn flushGpioPort(
        self: *RecorderTap,
        allocator: std.mem.Allocator,
        rec: *lab.logic.LogicRecorder,
        ev: GpioChangeEvent,
    ) !void {
        var pin: u4 = 0;
        while (true) {
            const bit = @as(u16, 1) << pin;
            if ((ev.changed & bit) != 0) {
                try self.recordGpioPin(allocator, rec, ev.port, pin, (ev.levels & bit) != 0, ev.ts_ns);
            }
            if (pin == 15) break;
            pin += 1;
        }
    }

    fn recordGpioPin(
        self: *RecorderTap,
        allocator: std.mem.Allocator,
        rec: *lab.logic.LogicRecorder,
        port: u8,
        pin: u4,
        high: bool,
        ts_ns: u64,
    ) !void {
        const ch = self.gpio_channels[port][pin] orelse blk: {
            var label: [32]u8 = undefined;
            const ch_name = std.fmt.bufPrint(&label, "{s}_P{d:0>2}_{d:0>2}", .{ self.name, port, pin }) catch return;
            const id = rec.addChannel(ch_name, .gpio, 1, 0) catch return;
            self.gpio_channels[port][pin] = id;
            break :blk id;
        };
        try rec.recordPin(allocator, ts_ns, ch, high);
    }

    fn flushSpi(self: *RecorderTap, allocator: std.mem.Allocator, now_ns: u64) !void {
        const rec = self.logic_rec orelse return;
        const board = self.board orelse return;
        for (&board.spi.channels, 0..) |*ch, idx| {
            if (ch.frames == self.spi_frames_seen[idx]) continue;
            self.spi_frames_seen[idx] = ch.frames;
            const ids = self.ensureSpiLogic(rec, idx) orelse continue;
            try codecs.recordSpiByte(
                rec,
                allocator,
                now_ns,
                default_bus_half_ns,
                ids.sck,
                ids.sdo,
                ids.sdi,
                @truncate(ch.last),
                @truncate(ch.rx),
            );
        }
    }

    fn ensureSpiLogic(self: *RecorderTap, rec: *lab.logic.LogicRecorder, idx: usize) ?SpiLogicCh {
        if (self.spi_channels[idx]) |ids| return ids;
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        const sck_n = std.fmt.bufPrint(&b1, "{s}_SPI{d}_SCK", .{ self.name, idx }) catch return null;
        const sdo_n = std.fmt.bufPrint(&b2, "{s}_SPI{d}_SDO", .{ self.name, idx }) catch return null;
        const sdi_n = std.fmt.bufPrint(&b3, "{s}_SPI{d}_SDI", .{ self.name, idx }) catch return null;
        const sck = rec.addChannel(sck_n, .spi, 1, 0) catch return null;
        const sdo = rec.addChannel(sdo_n, .spi, 1, 0) catch return null;
        const sdi = rec.addChannel(sdi_n, .spi, 1, 0) catch return null;
        const ids: SpiLogicCh = .{ .sck = sck, .sdo = sdo, .sdi = sdi };
        self.spi_channels[idx] = ids;
        return ids;
    }

    fn flushRiic(self: *RecorderTap, allocator: std.mem.Allocator, now_ns: u64) !void {
        const rec = self.logic_rec orelse return;
        const board = self.board orelse return;
        for (&board.wire.controller.channels, 0..) |*ch, idx| {
            if (ch.sent == self.riic_sent_seen[idx] and ch.received == self.riic_rx_seen[idx]) continue;
            self.riic_sent_seen[idx] = ch.sent;
            self.riic_rx_seen[idx] = ch.received;
            const ids = self.ensureI2cLogic(rec, idx) orelse continue;
            const addr_byte: u8 = (@as(u8, ch.target_7b) << 1) | @intFromBool(ch.reading);
            try codecs.recordI2cByte(
                rec,
                allocator,
                now_ns,
                default_bus_half_ns,
                ids.scl,
                ids.sda,
                addr_byte,
                ch.acked,
            );
        }
    }

    fn ensureI2cLogic(self: *RecorderTap, rec: *lab.logic.LogicRecorder, idx: usize) ?I2cLogicCh {
        if (self.i2c_channels[idx]) |ids| return ids;
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        const scl_n = std.fmt.bufPrint(&b1, "{s}_I2C{d}_SCL", .{ self.name, idx }) catch return null;
        const sda_n = std.fmt.bufPrint(&b2, "{s}_I2C{d}_SDA", .{ self.name, idx }) catch return null;
        const scl = rec.addChannel(scl_n, .i2c, 1, 1) catch return null;
        const sda = rec.addChannel(sda_n, .i2c, 1, 1) catch return null;
        const ids: I2cLogicCh = .{ .scl = scl, .sda = sda };
        self.i2c_channels[idx] = ids;
        return ids;
    }

    fn flushDac(self: *RecorderTap) void {
        const ring = self.audio_ring orelse return;
        const board = self.board orelse return;
        for (&board.analog.channels, 0..) |*ch, idx| {
            const delta = ch.outputs -% self.dac_outputs_seen[idx];
            if (delta == 0) continue;
            self.dac_outputs_seen[idx] = ch.outputs;
            const code = ch.code();
            var n: u32 = @min(delta, 64);
            while (n > 0) : (n -= 1) {
                ring.pushDacCode(code);
            }
        }
    }

    fn onGpioChanged(ctx: *anyopaque, port: u8, levels: u16, changed: u16, _: gpio.Gpio.EventOrigin) void {
        const self: *RecorderTap = @ptrCast(@alignCast(ctx));
        const board = self.board orelse return;
        if (changed == 0 or self.gpio_len >= self.gpio_buf.len) return;
        self.gpio_buf[self.gpio_len] = .{
            .port = port,
            .levels = levels,
            .changed = changed,
            .ts_ns = board.time.base.now(),
        };
        self.gpio_len += 1;
    }

    fn onSsie0Sample(ctx: *anyopaque, word: u32) void {
        const self: *RecorderTap = @ptrCast(@alignCast(ctx));
        self.pushSsie(0, word);
    }

    fn onSsie1Sample(ctx: *anyopaque, word: u32) void {
        const self: *RecorderTap = @ptrCast(@alignCast(ctx));
        self.pushSsie(1, word);
    }

    fn pushSsie(self: *RecorderTap, idx: usize, word: u32) void {
        const ring = self.audio_ring orelse return;
        const board = self.board orelse return;
        const shape = ssie.tap.shape(board.audio.channels[idx].ssicr) orelse return;
        ring.pushSsieWord(shape.data_bits, shape.right_justified, word);
    }
};
