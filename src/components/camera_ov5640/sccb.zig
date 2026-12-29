//! The OV5640 camera sensor's SCCB side, 7-bit address 0x3C.
//!
//! SCCB is I2C with a 16-bit big-endian register pointer and no auto-increment:
//! every transfer names its register. Models chip ID, system control (0x3008
//! SW reset and standby), output resolution (0x3808..0x380B), output format
//! (0x4300), ISP mux (0x501F), and test pattern control (0x503D).
const std = @import("std");

const bus = @import("ra8_chip").periph.riic.bus;

pub const address: u7 = 0x3C;

/// The registers this model carries (OV5640 datasheet Ch 4).
pub const reg = struct {
    pub const sys_ctrl0: u16 = 0x3008;
    pub const id_high: u16 = 0x300A;
    pub const id_low: u16 = 0x300B;
    pub const out_w_high: u16 = 0x3808;
    pub const out_w_low: u16 = 0x3809;
    pub const out_h_high: u16 = 0x380A;
    pub const out_h_low: u16 = 0x380B;
    pub const format: u16 = 0x4300;
    pub const isp_mux: u16 = 0x501F;
    pub const test_pattern: u16 = 0x503D;
    /// Chip ID 0x5640, split the way the two registers serve it.
    pub const id_high_value: u8 = 0x56;
    pub const id_low_value: u8 = 0x40;
    pub const pointer_bytes: u8 = 2;
};

/// System control register (0x3008) bits.
pub const sys_ctrl = struct {
    pub const sw_reset: u8 = 0x80;
    pub const standby: u8 = 0x40;
    pub const default_value: u8 = 0x02;
};

/// Pre-ISP test pattern register (0x503D) bits.
pub const test_mode = struct {
    pub const enable: u8 = 0x80;
};

pub const Sensor = struct {
    pointer: u16 = 0,
    pointer_bytes: u8 = 0,
    sys_ctrl0: u8 = sys_ctrl.default_value,
    out_w_high: u8 = 0,
    out_w_low: u8 = 0,
    out_h_high: u8 = 0,
    out_h_low: u8 = 0,
    format: u8 = 0,
    isp_mux: u8 = 0,
    test_pattern: u8 = 0,
    /// Writes that landed in a register this model carries.
    writes: u32 = 0,
    /// Software resets triggered through 0x3008 bit 7.
    resets: u32 = 0,
    /// Writes to a register this model does not carry.
    unmodelled: u32 = 0,
    /// Chip-ID bytes served, so a run can say the probe happened.
    id_reads: u32 = 0,

    pub fn quiet(self: *const Sensor) bool {
        return self.writes == 0 and self.resets == 0 and self.unmodelled == 0 and self.id_reads == 0;
    }

    pub fn isStandby(self: *const Sensor) bool {
        return self.sys_ctrl0 & sys_ctrl.standby != 0;
    }

    pub fn testPatternEnabled(self: *const Sensor) bool {
        return self.test_pattern & test_mode.enable != 0;
    }

    pub fn outputWidth(self: *const Sensor) u16 {
        return (@as(u16, self.out_w_high & 0x0F) << 8) | self.out_w_low;
    }

    pub fn outputHeight(self: *const Sensor) u16 {
        return (@as(u16, self.out_h_high & 0x0F) << 8) | self.out_h_low;
    }

    pub fn write(self: *Sensor, byte: u8) void {
        if (self.pointer_bytes < reg.pointer_bytes) {
            if (self.pointer_bytes == 0) self.pointer = 0;
            self.pointer = (self.pointer << 8) | byte;
            self.pointer_bytes += 1;
            return;
        }
        switch (self.pointer) {
            reg.sys_ctrl0 => self.writeSysCtrl0(byte),
            reg.out_w_high => self.out_w_high = byte & 0x0F,
            reg.out_w_low => self.out_w_low = byte,
            reg.out_h_high => self.out_h_high = byte & 0x0F,
            reg.out_h_low => self.out_h_low = byte,
            reg.format => self.format = byte,
            reg.isp_mux => self.isp_mux = byte,
            reg.test_pattern => self.test_pattern = byte,
            else => {
                self.unmodelled += 1;
                return;
            },
        }
        self.writes += 1;
    }

    fn writeSysCtrl0(self: *Sensor, byte: u8) void {
        if (byte & sys_ctrl.sw_reset != 0) {
            self.out_w_high = 0;
            self.out_w_low = 0;
            self.out_h_high = 0;
            self.out_h_low = 0;
            self.format = 0;
            self.isp_mux = 0;
            self.test_pattern = 0;
            self.sys_ctrl0 = byte & ~sys_ctrl.sw_reset;
            self.resets +|= 1;
            return;
        }
        self.sys_ctrl0 = byte;
    }

    /// One byte per read: SCCB has no auto-increment, so a driver that wants
    /// the next register sends its pointer again.
    pub fn read(self: *Sensor, into: []u8) usize {
        if (into.len == 0) return 0;
        into[0] = switch (self.pointer) {
            reg.sys_ctrl0 => self.sys_ctrl0,
            reg.id_high => blk: {
                self.id_reads += 1;
                break :blk reg.id_high_value;
            },
            reg.id_low => blk: {
                self.id_reads += 1;
                break :blk reg.id_low_value;
            },
            reg.out_w_high => self.out_w_high,
            reg.out_w_low => self.out_w_low,
            reg.out_h_high => self.out_h_high,
            reg.out_h_low => self.out_h_low,
            reg.format => self.format,
            reg.isp_mux => self.isp_mux,
            reg.test_pattern => self.test_pattern,
            else => 0,
        };
        return 1;
    }

    pub fn stop(self: *Sensor) void {
        self.pointer_bytes = 0;
    }

    pub fn device(self: *Sensor) bus.Device {
        return .{
            .address = address,
            .context = self,
            .writeFn = writeThunk,
            .readFn = readThunk,
            .stopFn = stopThunk,
        };
    }
};

fn writeThunk(context: *anyopaque, byte: u8) void {
    const self: *Sensor = @ptrCast(@alignCast(context));
    self.write(byte);
}

fn readThunk(context: *anyopaque, into: []u8) usize {
    const self: *Sensor = @ptrCast(@alignCast(context));
    return self.read(into);
}

fn stopThunk(context: *anyopaque) void {
    const self: *Sensor = @ptrCast(@alignCast(context));
    self.stop();
}

fn point(sensor: *Sensor, register: u16) void {
    sensor.write(@truncate(register >> 8));
    sensor.write(@truncate(register));
}

test "the chip id pair answers 0x56 0x40" {
    var sensor = Sensor{};
    var buffer: [1]u8 = undefined;
    point(&sensor, reg.id_high);
    try std.testing.expectEqual(@as(usize, 1), sensor.read(buffer[0..]));
    try std.testing.expectEqual(reg.id_high_value, buffer[0]);
    sensor.stop();
    point(&sensor, reg.id_low);
    try std.testing.expectEqual(@as(usize, 1), sensor.read(buffer[0..]));
    try std.testing.expectEqual(reg.id_low_value, buffer[0]);
    try std.testing.expectEqual(@as(u32, 2), sensor.id_reads);
}

test "the pointer arrives high byte first" {
    var sensor = Sensor{};
    point(&sensor, reg.format);
    try std.testing.expectEqual(reg.format, sensor.pointer);
}

test "a configuration register reads back what was written" {
    var sensor = Sensor{};
    point(&sensor, reg.format);
    sensor.write(0x61);
    var buffer: [1]u8 = undefined;
    _ = sensor.read(buffer[0..]);
    try std.testing.expectEqual(@as(u8, 0x61), buffer[0]);
    try std.testing.expectEqual(@as(u32, 1), sensor.writes);
}

test "all three verified registers are latched apart" {
    var sensor = Sensor{};
    point(&sensor, reg.format);
    sensor.write(0x61);
    sensor.stop();
    point(&sensor, reg.isp_mux);
    sensor.write(0x01);
    sensor.stop();
    point(&sensor, reg.test_pattern);
    sensor.write(0x80);
    try std.testing.expectEqual(@as(u8, 0x61), sensor.format);
    try std.testing.expectEqual(@as(u8, 0x01), sensor.isp_mux);
    try std.testing.expectEqual(@as(u8, 0x80), sensor.test_pattern);
    try std.testing.expectEqual(@as(u32, 3), sensor.writes);
}

test "a write to a register this model does not carry is counted apart" {
    var sensor = Sensor{};
    point(&sensor, 0x300E);
    sensor.write(0x42);
    try std.testing.expectEqual(@as(u32, 0), sensor.writes);
    try std.testing.expectEqual(@as(u32, 1), sensor.unmodelled);
    var buffer: [1]u8 = undefined;
    _ = sensor.read(buffer[0..]);
    try std.testing.expectEqual(@as(u8, 0), buffer[0]);
}

test "0x3008 SW reset self-clears and standby plus 0x3808..0x380B resolution work" {
    var sensor = Sensor{};
    point(&sensor, reg.out_w_high);
    sensor.write(0x02);
    sensor.stop();
    point(&sensor, reg.out_w_low);
    sensor.write(0x80);
    sensor.stop();
    point(&sensor, reg.out_h_high);
    sensor.write(0x01);
    sensor.stop();
    point(&sensor, reg.out_h_low);
    sensor.write(0xE0);
    sensor.stop();
    try std.testing.expectEqual(@as(u16, 640), sensor.outputWidth());
    try std.testing.expectEqual(@as(u16, 480), sensor.outputHeight());

    point(&sensor, reg.sys_ctrl0);
    sensor.write(sys_ctrl.standby | sys_ctrl.default_value);
    sensor.stop();
    try std.testing.expect(sensor.isStandby());

    point(&sensor, reg.format);
    sensor.write(0x61);
    sensor.stop();
    point(&sensor, reg.sys_ctrl0);
    sensor.write(sys_ctrl.sw_reset | sys_ctrl.default_value);
    sensor.stop();
    try std.testing.expectEqual(@as(u32, 1), sensor.resets);
    try std.testing.expectEqual(sys_ctrl.default_value, sensor.sys_ctrl0);
    try std.testing.expect(!sensor.isStandby());
    try std.testing.expectEqual(@as(u8, 0), sensor.format);
    try std.testing.expectEqual(@as(u16, 0), sensor.outputWidth());
}

test "SCCB has no auto-increment: a second read serves the same register" {
    var sensor = Sensor{};
    point(&sensor, reg.id_high);
    var buffer: [1]u8 = undefined;
    _ = sensor.read(buffer[0..]);
    try std.testing.expectEqual(@as(u8, 0x56), buffer[0]);
    _ = sensor.read(buffer[0..]);
    try std.testing.expectEqual(@as(u8, 0x56), buffer[0]);
}

test "a stop means the next transfer names a fresh register" {
    var sensor = Sensor{};
    point(&sensor, reg.format);
    sensor.write(0x61);
    sensor.stop();
    try std.testing.expectEqual(@as(u8, 0), sensor.pointer_bytes);
    point(&sensor, reg.test_pattern);
    sensor.write(0x80);
    try std.testing.expectEqual(@as(u8, 0x61), sensor.format);
    try std.testing.expectEqual(@as(u8, 0x80), sensor.test_pattern);
}

test "an empty buffer is served nothing" {
    var sensor = Sensor{};
    var buffer: [0]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), sensor.read(buffer[0..]));
}
