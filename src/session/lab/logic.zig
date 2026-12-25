//! Deterministic pin and bus transition recorder (RA8EMU-1454, ADR 0004 D20).
//!
//! Captures timestamped GPIO, SPI, I2C, UART, PWM, and GLCDC signal transitions
//! in pure memory with zero host file I/O. Feeds VCD export, Sigrok `.sr`
//! export, and the `lab_logic_snapshot` (`0x01AD`) RPC handler.
const std = @import("std");

const max_channels: usize = 64;
pub const schema_version: u32 = 1;

const BusKind = enum(u8) {
    gpio = 0,
    spi = 1,
    i2c = 2,
    uart = 3,
    pwm = 4,
    glcdc = 5,

    pub fn label(self: BusKind) []const u8 {
        return switch (self) {
            .gpio => "gpio",
            .spi => "spi",
            .i2c => "i2c",
            .uart => "uart",
            .pwm => "pwm",
            .glcdc => "glcdc",
        };
    }
};

pub const Channel = struct {
    id: u16,
    kind: BusKind,
    width: u8 = 1,
    name_buf: [32]u8 = @splat(0),
    name_len: u8 = 0,
    initial_value: u32 = 0,
    last_value: u32 = 0,
    has_value: bool = false,

    pub fn name(self: *const Channel) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const Transition = struct {
    timestamp_ns: u64,
    channel_id: u16,
    value: u32,
};

const SnapshotStats = struct {
    total_events: u64,
    returned_events: u32,
    truncated: bool,
    now_ns: u64,
};

pub const LogicRecorder = struct {
    channels: [max_channels]Channel = undefined,
    channel_count: usize = 0,
    transitions: std.ArrayListUnmanaged(Transition) = .empty,
    max_events: usize = 0,
    total_recorded: u64 = 0,
    last_ts_ns: u64 = 0,

    pub fn deinit(self: *LogicRecorder, allocator: std.mem.Allocator) void {
        self.transitions.deinit(allocator);
        self.channel_count = 0;
        self.total_recorded = 0;
        self.last_ts_ns = 0;
    }

    pub fn reset(self: *LogicRecorder) void {
        self.transitions.clearRetainingCapacity();
        self.total_recorded = 0;
        self.last_ts_ns = 0;
        for (self.channels[0..self.channel_count]) |*ch| {
            ch.last_value = ch.initial_value;
            ch.has_value = false;
        }
    }

    pub fn addChannel(
        self: *LogicRecorder,
        name: []const u8,
        kind: BusKind,
        width: u8,
        initial_value: u32,
    ) error{ TooManyChannels, InvalidWidth }!u16 {
        if (self.channel_count >= max_channels) return error.TooManyChannels;
        if (width == 0 or width > 32) return error.InvalidWidth;
        const id: u16 = @intCast(self.channel_count);
        var ch: Channel = .{
            .id = id,
            .kind = kind,
            .width = width,
            .initial_value = maskWidth(initial_value, width),
            .last_value = maskWidth(initial_value, width),
        };
        const n = @min(name.len, ch.name_buf.len);
        @memcpy(ch.name_buf[0..n], name[0..n]);
        ch.name_len = @intCast(n);
        self.channels[self.channel_count] = ch;
        self.channel_count += 1;
        return id;
    }

    pub fn channelSlice(self: *const LogicRecorder) []const Channel {
        return self.channels[0..self.channel_count];
    }

    /// Record a signal value at `timestamp_ns`, deduplicating unchanged values.
    pub fn recordValue(
        self: *LogicRecorder,
        allocator: std.mem.Allocator,
        timestamp_ns: u64,
        channel_id: u16,
        raw_value: u32,
    ) !void {
        if (channel_id >= self.channel_count) return error.InvalidChannel;
        const ch = &self.channels[channel_id];
        const value = maskWidth(raw_value, ch.width);
        if (ch.has_value and ch.last_value == value) return;
        const ts = @max(timestamp_ns, self.last_ts_ns);
        ch.last_value = value;
        ch.has_value = true;
        self.last_ts_ns = ts;
        self.total_recorded += 1;
        if (self.max_events > 0 and self.transitions.items.len >= self.max_events) {
            _ = self.transitions.orderedRemove(0);
        }
        try self.transitions.append(allocator, .{
            .timestamp_ns = ts,
            .channel_id = channel_id,
            .value = value,
        });
    }

    pub fn recordPin(
        self: *LogicRecorder,
        allocator: std.mem.Allocator,
        timestamp_ns: u64,
        channel_id: u16,
        high: bool,
    ) !void {
        try self.recordValue(allocator, timestamp_ns, channel_id, @intFromBool(high));
    }

    /// Record a UART 8N1 byte waveform (start bit + 8 LSB-first data bits + stop bit).
    pub fn recordUartByte(
        self: *LogicRecorder,
        allocator: std.mem.Allocator,
        start_ns: u64,
        bit_ns: u64,
        channel_id: u16,
        byte: u8,
    ) !void {
        const step = @max(bit_ns, 1);
        try self.recordPin(allocator, start_ns, channel_id, false);
        var bit_idx: u4 = 0;
        while (bit_idx < 8) : (bit_idx += 1) {
            const level = ((byte >> @intCast(bit_idx)) & 1) != 0;
            try self.recordPin(allocator, start_ns +| (step *| (@as(u64, bit_idx) + 1)), channel_id, level);
        }
        try self.recordPin(allocator, start_ns +| (step *| 9), channel_id, true);
    }

    /// Record an 8-bit SPI Mode-0 transfer on `(sck, sdo, sdi, cs)` channels.
    fn recordSpiByte(
        self: *LogicRecorder,
        allocator: std.mem.Allocator,
        start_ns: u64,
        half_period_ns: u64,
        sck: u16,
        sdo: u16,
        sdi: u16,
        tx_byte: u8,
        rx_byte: u8,
    ) !void {
        const half = @max(half_period_ns, 1);
        var bit_idx: u4 = 0;
        while (bit_idx < 8) : (bit_idx += 1) {
            const shift: u3 = @intCast(7 - bit_idx);
            const t_rise = start_ns +| (@as(u64, bit_idx) * 2 *| half);
            try self.recordPin(allocator, t_rise, sdo, ((tx_byte >> shift) & 1) != 0);
            try self.recordPin(allocator, t_rise, sdi, ((rx_byte >> shift) & 1) != 0);
            try self.recordPin(allocator, t_rise, sck, true);
            try self.recordPin(allocator, t_rise +| half, sck, false);
        }
    }

    /// Record one I2C byte + ACK bit on `(scl, sda)`.
    fn recordI2cByte(
        self: *LogicRecorder,
        allocator: std.mem.Allocator,
        start_ns: u64,
        half_period_ns: u64,
        scl: u16,
        sda: u16,
        byte: u8,
        ack: bool,
    ) !void {
        const half = @max(half_period_ns, 1);
        var idx: u4 = 0;
        while (idx < 9) : (idx += 1) {
            const t = start_ns +| (@as(u64, idx) * 2 *| half);
            const sda_val = if (idx < 8) ((byte >> @intCast(7 - idx)) & 1) != 0 else !ack;
            try self.recordPin(allocator, t, sda, sda_val);
            try self.recordPin(allocator, t +| (half / 2), scl, true);
            try self.recordPin(allocator, t +| half, scl, false);
        }
    }

    /// Record a GLCDC sync pulse (VSYNC, HSYNC, DE).
    fn recordGlcdcSync(
        self: *LogicRecorder,
        allocator: std.mem.Allocator,
        timestamp_ns: u64,
        vsync_ch: u16,
        hsync_ch: u16,
        de_ch: u16,
        vsync: bool,
        hsync: bool,
        de: bool,
    ) !void {
        try self.recordPin(allocator, timestamp_ns, vsync_ch, vsync);
        try self.recordPin(allocator, timestamp_ns, hsync_ch, hsync);
        try self.recordPin(allocator, timestamp_ns, de_ch, de);
    }

    /// Write a compact JSON snapshot for RPC `lab_logic_snapshot` (`0x01AD`).
    pub fn writeSnapshotJson(
        self: *const LogicRecorder,
        out: *std.Io.Writer,
        since_ns: u64,
        until_ns: u64,
        max_out: u32,
    ) !SnapshotStats {
        const limit: usize = if (max_out == 0) 4096 else max_out;
        var matched: usize = 0;
        var truncated = false;
        try out.print("{{\"schema_version\":{d},\"now_ns\":{d},\"total_events\":{d},\"channels\":[", .{
            schema_version, self.last_ts_ns, self.total_recorded,
        });
        for (self.channelSlice(), 0..) |*ch, idx| {
            if (idx != 0) try out.writeByte(',');
            try writeChannelJson(out, ch);
        }
        try out.writeAll("],\"transitions\":[");
        for (self.transitions.items) |ev| {
            if (ev.timestamp_ns < since_ns) continue;
            if (until_ns != 0 and ev.timestamp_ns > until_ns) break;
            if (matched >= limit) {
                truncated = true;
                break;
            }
            if (matched != 0) try out.writeByte(',');
            try out.print("[{d},{d},{d}]", .{ ev.timestamp_ns, ev.channel_id, ev.value });
            matched += 1;
        }
        try out.print("],\"truncated\":{s}}}", .{if (truncated) "true" else "false"});
        return .{
            .total_events = self.total_recorded,
            .returned_events = @intCast(matched),
            .truncated = truncated,
            .now_ns = self.last_ts_ns,
        };
    }
};

fn maskWidth(val: u32, width: u8) u32 {
    if (width >= 32) return val;
    const shift: u5 = @intCast(width);
    return val & ((@as(u32, 1) << shift) - 1);
}

fn writeChannelJson(out: *std.Io.Writer, ch: *const Channel) !void {
    try out.print("{{\"id\":{d},\"name\":", .{ch.id});
    try writeJsonStr(out, ch.name());
    try out.print(",\"kind\":\"{s}\",\"width\":{d},\"initial\":{d}}}", .{
        ch.kind.label(), ch.width, ch.initial_value,
    });
}

fn writeJsonStr(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeByte('"');
    for (text) |c| {
        switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            '\t' => try out.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try out.print("\\u{x:0>4}", .{c});
                } else {
                    try out.writeByte(c);
                }
            },
        }
    }
    try out.writeByte('"');
}

test "logic recorder deduplicates transitions and produces valid snapshot JSON" {
    const alloc = std.testing.allocator;
    var rec: LogicRecorder = .{};
    defer rec.deinit(alloc);

    const p0 = try rec.addChannel("P000", .gpio, 1, 0);
    const tx = try rec.addChannel("UART0_TX", .uart, 1, 1);
    const pwm = try rec.addChannel("GPT0_PWM", .pwm, 1, 0);

    try rec.recordPin(alloc, 100, p0, true);
    try rec.recordPin(alloc, 150, p0, true);
    try rec.recordPin(alloc, 200, p0, false);
    try rec.recordUartByte(alloc, 300, 100, tx, 0x55);
    try rec.recordPin(alloc, 1500, pwm, true);

    try std.testing.expect(rec.transitions.items.len >= 12);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const stats = try rec.writeSnapshotJson(&out.writer, 0, 0, 64);
    try std.testing.expect(!stats.truncated);
    try std.testing.expectEqual(@as(u64, rec.transitions.items.len), stats.total_events);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schema_version").?.integer);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.object.get("channels").?.array.items.len);
}

test "logic recorder records SPI, I2C, and GLCDC bus helpers deterministically" {
    const alloc = std.testing.allocator;
    var rec: LogicRecorder = .{};
    defer rec.deinit(alloc);

    const sck = try rec.addChannel("SPI0_SCK", .spi, 1, 0);
    const sdo = try rec.addChannel("SPI0_SDO", .spi, 1, 0);
    const sdi = try rec.addChannel("SPI0_SDI", .spi, 1, 0);
    const scl = try rec.addChannel("I2C0_SCL", .i2c, 1, 1);
    const sda = try rec.addChannel("I2C0_SDA", .i2c, 1, 1);
    const vsync = try rec.addChannel("GLCDC_VS", .glcdc, 1, 0);
    const hsync = try rec.addChannel("GLCDC_HS", .glcdc, 1, 0);
    const de = try rec.addChannel("GLCDC_DE", .glcdc, 1, 0);

    try rec.recordSpiByte(alloc, 10, 50, sck, sdo, sdi, 0xA5, 0x3C);
    try rec.recordI2cByte(alloc, 1000, 100, scl, sda, 0x68, true);
    try rec.recordGlcdcSync(alloc, 3000, vsync, hsync, de, true, false, true);

    try std.testing.expectEqual(@as(u64, 3000), rec.last_ts_ns);
    try std.testing.expect(rec.total_recorded > 20);
}

test "recordUartByte saturates timestamps near maxInt(u64) without overflow" {
    var rec: LogicRecorder = .{};
    defer rec.deinit(std.testing.allocator);
    const ch = try rec.addChannel("TX", .uart, 1, 1);
    try rec.recordUartByte(std.testing.allocator, std.math.maxInt(u64) - 2, 100, ch, 0x55);
    try std.testing.expectEqual(std.math.maxInt(u64), rec.last_ts_ns);
}
