//! The ST LSM6DSO 6-DoF IMU on the carrier's I2C line, 7-bit address 0x6B
//! (the 6DOF IMU 12 Click ties SA0 high).
//!
//! The part is a register file behind an eight-bit pointer: a transfer names
//! its start register in the first write byte, then config bytes land or a
//! burst read serves from there, auto-incrementing when CTRL3_C.IF_INC is set.
//! A driver probes WHO_AM_I, sets an output data rate, then reads the gyro,
//! accelerometer, and temperature blocks.
const std = @import("std");

const bus = @import("ra8_chip").periph.riic.bus;

pub const address: u7 = 0x6B;

/// The registers a driver names, and the end of the map (DS12140 Rev 4,
/// register map Table 21: the part's own space stops at 0x7F).
pub const reg = struct {
    pub const who_am_i: u8 = 0x0F;
    pub const ctrl1_xl: u8 = 0x10;
    pub const ctrl2_g: u8 = 0x11;
    pub const ctrl3_c: u8 = 0x12;
    pub const status: u8 = 0x1E;
    pub const out_temp_l: u8 = 0x20;
    pub const out_temp_h: u8 = 0x21;
    pub const outx_l_g: u8 = 0x22;
    pub const outx_l_a: u8 = 0x28;
    pub const outz_l_a: u8 = 0x2C;
    pub const count: usize = 0x80;
};

/// CTRL3_C control bits (DS12140 Section 9.14).
pub const ctrl3 = struct {
    pub const sw_reset: u8 = 0x01;
    pub const if_inc: u8 = 0x04;
};

/// What a probe reads back to know the part is there.
pub const identity: u8 = 0x6C;

/// The output blocks, and which control register starts each. An output
/// data rate of zero is power-down, so the high nibble deciding it is the
/// whole of "has this been started".
pub const output = struct {
    pub const temp_first: u8 = 0x20;
    pub const temp_last: u8 = 0x21;
    pub const gyro_first: u8 = 0x22;
    pub const gyro_last: u8 = 0x27;
    pub const accel_first: u8 = 0x28;
    pub const accel_last: u8 = 0x2D;
    pub const odr_shift: u3 = 4;
};

/// STATUS_REG's data-ready bits (XLDA, GDA, TDA).
pub const ready = struct {
    pub const accel: u8 = 0x01;
    pub const gyro: u8 = 0x02;
    pub const temp: u8 = 0x04;
};

/// The synthetic samples the register file comes up holding: about +1 g on
/// accelerometer Z at +-2 g full scale, a small steady rate on gyroscope X,
/// and 25 C (0 LSB) on temperature.
pub const seed = struct {
    pub const accel_z: u16 = 0x4000;
    pub const gyro_x: u16 = 0x0100;
    pub const temp: u16 = 0x0000;
};

fn defaultRegisters() [reg.count]u8 {
    var reset = @as([reg.count]u8, @splat(0));
    reset[reg.who_am_i] = identity;
    reset[reg.ctrl3_c] = ctrl3.if_inc;
    reset[reg.out_temp_l] = @truncate(seed.temp);
    reset[reg.out_temp_h] = @truncate(seed.temp >> 8);
    reset[reg.outz_l_a] = @truncate(seed.accel_z);
    reset[reg.outz_l_a + 1] = @truncate(seed.accel_z >> 8);
    reset[reg.outx_l_g] = @truncate(seed.gyro_x);
    reset[reg.outx_l_g + 1] = @truncate(seed.gyro_x >> 8);
    return reset;
}

pub const Imu = struct {
    registers: [reg.count]u8 = defaultRegisters(),
    /// Where the pointer stands, and whether this transfer has named it.
    pointer: u8 = 0,
    pointed: bool = false,
    rejected: bool = false,
    /// Bursts the controller drained, and config bytes that landed.
    reads: u32 = 0,
    writes: u32 = 0,
    /// Software resets carried out via CTRL3_C.SW_RESET.
    resets: u32 = 0,
    /// Stores into a register the part owns: WHO_AM_I, STATUS_REG and the
    /// output blocks (temperature, gyro, accel).
    read_only: u32 = 0,
    /// A pointer byte naming a register past the end of the map.
    bad_pointer: u32 = 0,
    /// Bytes asked for past the end of the map.
    past_end: u32 = 0,
    /// Output reads taken with that half of the part still in power-down.
    unstarted: u32 = 0,

    pub fn quiet(self: *const Imu) bool {
        return self.reads == 0 and self.writes == 0 and self.resets == 0 and
            self.read_only == 0 and self.bad_pointer == 0 and self.past_end == 0 and
            self.unstarted == 0;
    }

    pub fn accelRunning(self: *const Imu) bool {
        return self.registers[reg.ctrl1_xl] >> output.odr_shift != 0;
    }

    pub fn gyroRunning(self: *const Imu) bool {
        return self.registers[reg.ctrl2_g] >> output.odr_shift != 0;
    }

    pub fn autoIncrement(self: *const Imu) bool {
        return self.registers[reg.ctrl3_c] & ctrl3.if_inc != 0;
    }

    /// Inject raw 16-bit little-endian accelerometer samples (X, Y, Z).
    pub fn setAccel(self: *Imu, x: i16, y: i16, z: i16) void {
        self.putSample(reg.outx_l_a, x);
        self.putSample(reg.outx_l_a + 2, y);
        self.putSample(reg.outx_l_a + 4, z);
    }

    /// Inject raw 16-bit little-endian gyroscope samples (X, Y, Z).
    pub fn setGyro(self: *Imu, x: i16, y: i16, z: i16) void {
        self.putSample(reg.outx_l_g, x);
        self.putSample(reg.outx_l_g + 2, y);
        self.putSample(reg.outx_l_g + 4, z);
    }

    /// Inject a raw 16-bit little-endian temperature sample (256 LSB/C, 0 = 25 C).
    pub fn setTemp(self: *Imu, raw: i16) void {
        self.putSample(reg.out_temp_l, raw);
    }

    fn putSample(self: *Imu, at: u8, sample: i16) void {
        const bits: u16 = @bitCast(sample);
        self.registers[at] = @truncate(bits);
        self.registers[at + 1] = @truncate(bits >> 8);
    }

    /// The pointer first, then payload. A pointer past the map is refused
    /// outright, so the bytes behind it land nowhere either.
    pub fn write(self: *Imu, byte: u8) void {
        if (self.rejected) return;
        if (!self.pointed) {
            if (byte >= reg.count) {
                self.bad_pointer +|= 1;
                self.rejected = true;
                return;
            }
            self.pointer = byte;
            self.pointed = true;
            return;
        }
        self.land(byte);
    }

    fn land(self: *Imu, byte: u8) void {
        if (self.pointer >= reg.count) {
            self.past_end +|= 1;
            return;
        }
        if (self.pointer == reg.ctrl3_c and byte & ctrl3.sw_reset != 0) {
            self.registers = defaultRegisters();
            self.resets +|= 1;
            self.writes +|= 1;
        } else if (owned(self.pointer)) {
            self.read_only +|= 1;
        } else {
            self.registers[self.pointer] = byte;
            self.writes +|= 1;
        }
        if (self.autoIncrement()) self.pointer += 1;
    }

    /// Serve from the pointer on. A block whose half of the part was never
    /// started answers nothing at all, and a burst that reaches the end of
    /// the map stops there rather than running on into zeros.
    pub fn read(self: *Imu, into: []u8) usize {
        if (self.pointer >= reg.count) {
            self.past_end +|= 1;
            return 0;
        }
        if (self.gated()) return 0;
        if (!self.autoIncrement()) {
            if (into.len == 0) return 0;
            const byte = self.value(self.pointer);
            @memset(into, byte);
            self.reads +|= 1;
            return into.len;
        }
        var served: usize = 0;
        while (served < into.len) : (served += 1) {
            const at = @as(usize, self.pointer) + served;
            if (at >= reg.count) {
                self.past_end +|= 1;
                break;
            }
            into[served] = self.value(@intCast(at));
        }
        if (served == 0) return 0;
        self.pointer = @intCast(@min(@as(usize, self.pointer) + served, reg.count - 1));
        self.reads +|= 1;
        return served;
    }

    fn value(self: *const Imu, at: u8) u8 {
        if (at == reg.status) return self.statusByte();
        return self.registers[at];
    }

    fn statusByte(self: *const Imu) u8 {
        var bits: u8 = 0;
        if (self.accelRunning()) bits |= ready.accel;
        if (self.gyroRunning()) bits |= ready.gyro;
        if (self.accelRunning() or self.gyroRunning()) bits |= ready.temp;
        return bits;
    }

    fn gated(self: *Imu) bool {
        const at = self.pointer;
        if (at >= output.temp_first and at <= output.temp_last and
            !self.accelRunning() and !self.gyroRunning())
        {
            self.unstarted +|= 1;
            return true;
        }
        if (at >= output.gyro_first and at <= output.gyro_last and !self.gyroRunning()) {
            self.unstarted +|= 1;
            return true;
        }
        if (at >= output.accel_first and at <= output.accel_last and !self.accelRunning()) {
            self.unstarted +|= 1;
            return true;
        }
        return false;
    }

    /// The transfer ended, so the next one names its own register.
    pub fn stop(self: *Imu) void {
        self.pointed = false;
        self.rejected = false;
    }

    pub fn device(self: *Imu) bus.Device {
        return .{
            .address = address,
            .context = self,
            .writeFn = writeThunk,
            .readFn = readThunk,
            .stopFn = stopThunk,
        };
    }
};

/// Registers the part writes and the host only reads.
fn owned(at: u8) bool {
    if (at == reg.who_am_i or at == reg.status) return true;
    return at >= output.temp_first and at <= output.accel_last;
}

fn writeThunk(context: *anyopaque, byte: u8) void {
    const self: *Imu = @ptrCast(@alignCast(context));
    self.write(byte);
}

fn readThunk(context: *anyopaque, into: []u8) usize {
    const self: *Imu = @ptrCast(@alignCast(context));
    return self.read(into);
}

fn stopThunk(context: *anyopaque) void {
    const self: *Imu = @ptrCast(@alignCast(context));
    self.stop();
}

fn start(imu: *Imu) void {
    imu.write(reg.ctrl1_xl);
    imu.write(0x40);
    imu.stop();
    imu.write(reg.ctrl2_g);
    imu.write(0x40);
    imu.stop();
}

test "who am i reads the part's identity" {
    var imu = Imu{};
    imu.write(reg.who_am_i);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), imu.read(buffer[0..]));
    try std.testing.expectEqual(identity, buffer[0]);
}

test "a control write lands and the pointer auto-increments" {
    var imu = Imu{};
    imu.write(reg.ctrl1_xl);
    imu.write(0x40);
    imu.write(0x4C);
    try std.testing.expectEqual(@as(u8, 0x40), imu.registers[reg.ctrl1_xl]);
    try std.testing.expectEqual(@as(u8, 0x4C), imu.registers[reg.ctrl2_g]);
    try std.testing.expectEqual(@as(u32, 2), imu.writes);
}

test "a store over who am i is refused, the part keeps its identity" {
    var imu = Imu{};
    imu.write(reg.who_am_i);
    imu.write(0x6B);
    try std.testing.expectEqual(identity, imu.registers[reg.who_am_i]);
    try std.testing.expectEqual(@as(u32, 1), imu.read_only);
    try std.testing.expectEqual(@as(u32, 0), imu.writes);
}

test "a store into an output register is refused" {
    var imu = Imu{};
    imu.write(reg.outx_l_g);
    imu.write(0xFF);
    imu.write(0xFF);
    try std.testing.expectEqual(@as(u32, 2), imu.read_only);
    try std.testing.expectEqual(@as(u8, 0x00), imu.registers[reg.outx_l_g]);
}

test "a gyro read with the part in power-down answers nothing" {
    var imu = Imu{};
    imu.write(reg.outx_l_g);
    var buffer: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), imu.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 1), imu.unstarted);
    try std.testing.expectEqual(@as(u32, 0), imu.reads);
}

test "the same read answers once the gyro has an output data rate" {
    var imu = Imu{};
    start(&imu);
    imu.write(reg.outx_l_g);
    var buffer: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), imu.read(buffer[0..]));
    try std.testing.expectEqual(@as(u8, @truncate(seed.gyro_x)), buffer[0]);
    try std.testing.expectEqual(@as(u32, 0), imu.unstarted);
    try std.testing.expectEqual(@as(u32, 1), imu.reads);
}

test "an accelerometer read is gated on its own control register" {
    var imu = Imu{};
    imu.write(reg.ctrl2_g);
    imu.write(0x40);
    imu.stop();
    imu.write(reg.outz_l_a);
    var buffer: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), imu.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 1), imu.unstarted);
}

test "status reports data ready for whichever half is running plus TDA" {
    var imu = Imu{};
    var buffer: [1]u8 = undefined;
    imu.write(reg.status);
    try std.testing.expectEqual(@as(usize, 1), imu.read(buffer[0..]));
    try std.testing.expectEqual(@as(u8, 0), buffer[0]);
    imu.stop();
    start(&imu);
    imu.write(reg.status);
    _ = imu.read(buffer[0..]);
    try std.testing.expectEqual(ready.accel | ready.gyro | ready.temp, buffer[0]);
}

test "status is the part's to write" {
    var imu = Imu{};
    imu.write(reg.status);
    imu.write(0x03);
    try std.testing.expectEqual(@as(u32, 1), imu.read_only);
}

test "a pointer past the map is refused and the payload behind it lands nowhere" {
    var imu = Imu{};
    imu.write(0x80);
    try std.testing.expectEqual(@as(u32, 1), imu.bad_pointer);
    try std.testing.expect(!imu.pointed);
    imu.write(0xAA);
    try std.testing.expectEqual(@as(u32, 0), imu.writes);
}

test "a burst stops at the end of the map instead of serving zeros" {
    var imu = Imu{};
    imu.write(0x7E);
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), imu.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 1), imu.past_end);
}

test "the accelerometer seed is the sample dev came up holding" {
    var imu = Imu{};
    start(&imu);
    imu.write(reg.outz_l_a);
    var buffer: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), imu.read(buffer[0..]));
    const value = @as(u16, buffer[1]) << 8 | buffer[0];
    try std.testing.expectEqual(seed.accel_z, value);
}

test "a stop re-arms the pointer capture" {
    var imu = Imu{};
    imu.write(reg.ctrl1_xl);
    imu.stop();
    imu.write(reg.ctrl2_g);
    imu.write(0x40);
    try std.testing.expectEqual(@as(u8, 0x40), imu.registers[reg.ctrl2_g]);
}

test "a part nobody touched is quiet" {
    var imu = Imu{};
    try std.testing.expect(imu.quiet());
    imu.write(reg.who_am_i);
    imu.write(0x00);
    try std.testing.expect(!imu.quiet());
}

test "the device seam answers at the part's address" {
    var imu = Imu{};
    const device = imu.device();
    try std.testing.expectEqual(address, device.address);
    device.write(reg.who_am_i);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), device.read(buffer[0..]));
    try std.testing.expectEqual(identity, buffer[0]);
    device.stop();
    try std.testing.expect(!imu.pointed);
}

test "in-range payload after bad pointer does not re-arm pointer until stop" {
    var imu = Imu{};
    imu.write(0x80);
    imu.write(reg.ctrl1_xl);
    imu.write(0x40);
    try std.testing.expectEqual(@as(u32, 1), imu.bad_pointer);
    try std.testing.expectEqual(@as(u32, 0), imu.writes);
    try std.testing.expectEqual(@as(u8, 0), imu.registers[reg.ctrl1_xl]);
    imu.stop();
    imu.write(reg.ctrl1_xl);
    imu.write(0x40);
    try std.testing.expectEqual(@as(u8, 0x40), imu.registers[reg.ctrl1_xl]);
}

test "writing the last valid register succeeds cleanly and only an extra byte counts past_end" {
    var imu = Imu{};
    imu.write(reg.count - 1);
    imu.write(0x33);
    try std.testing.expectEqual(@as(u8, 0x33), imu.registers[reg.count - 1]);
    try std.testing.expectEqual(@as(u32, 1), imu.writes);
    try std.testing.expectEqual(@as(u32, 0), imu.past_end);
    imu.write(0x44);
    try std.testing.expectEqual(@as(u8, 0x33), imu.registers[reg.count - 1]);
    try std.testing.expectEqual(@as(u32, 1), imu.writes);
    try std.testing.expectEqual(@as(u32, 1), imu.past_end);
}

test "CTRL3_C SW_RESET self-clears and restores defaults including IF_INC" {
    var imu = Imu{};
    try std.testing.expectEqual(ctrl3.if_inc, imu.registers[reg.ctrl3_c]);
    start(&imu);
    imu.write(reg.ctrl3_c);
    imu.write(ctrl3.sw_reset);
    imu.stop();
    try std.testing.expectEqual(@as(u32, 1), imu.resets);
    try std.testing.expectEqual(ctrl3.if_inc, imu.registers[reg.ctrl3_c]);
    try std.testing.expectEqual(@as(u8, 0), imu.registers[reg.ctrl1_xl]);
    try std.testing.expectEqual(identity, imu.registers[reg.who_am_i]);
}

test "clearing CTRL3_C.IF_INC disables pointer auto-increment on writes and reads" {
    var imu = Imu{};
    imu.write(reg.ctrl3_c);
    imu.write(0x00);
    imu.stop();
    imu.write(reg.ctrl1_xl);
    imu.write(0x10);
    imu.write(0x40);
    imu.stop();
    try std.testing.expectEqual(@as(u8, 0x40), imu.registers[reg.ctrl1_xl]);
    try std.testing.expectEqual(@as(u8, 0x00), imu.registers[reg.ctrl2_g]);
    imu.write(reg.who_am_i);
    var buf: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), imu.read(&buf));
    try std.testing.expectEqualSlices(u8, &.{ identity, identity, identity }, &buf);
}

test "OUT_TEMP registers are read-only and sample injection updates accel, gyro, and temp" {
    var imu = Imu{};
    imu.write(reg.out_temp_l);
    imu.write(0xAA);
    imu.write(0xBB);
    imu.stop();
    try std.testing.expectEqual(@as(u32, 2), imu.read_only);
    try std.testing.expectEqual(@as(u8, 0), imu.registers[reg.out_temp_l]);

    imu.setTemp(512);
    imu.setAccel(-100, 200, -300);
    imu.setGyro(10, -20, 30);
    start(&imu);
    var temp_buf: [2]u8 = undefined;
    imu.write(reg.out_temp_l);
    try std.testing.expectEqual(@as(usize, 2), imu.read(&temp_buf));
    try std.testing.expectEqual(@as(i16, 512), std.mem.readInt(i16, &temp_buf, .little));
    imu.stop();

    var accel_buf: [6]u8 = undefined;
    imu.write(reg.outx_l_a);
    try std.testing.expectEqual(@as(usize, 6), imu.read(&accel_buf));
    try std.testing.expectEqual(@as(i16, -100), std.mem.readInt(i16, accel_buf[0..2], .little));
    try std.testing.expectEqual(@as(i16, 200), std.mem.readInt(i16, accel_buf[2..4], .little));
    try std.testing.expectEqual(@as(i16, -300), std.mem.readInt(i16, accel_buf[4..6], .little));
    imu.stop();

    var gyro_buf: [6]u8 = undefined;
    imu.write(reg.outx_l_g);
    try std.testing.expectEqual(@as(usize, 6), imu.read(&gyro_buf));
    try std.testing.expectEqual(@as(i16, 10), std.mem.readInt(i16, gyro_buf[0..2], .little));
    try std.testing.expectEqual(@as(i16, -20), std.mem.readInt(i16, gyro_buf[2..4], .little));
    try std.testing.expectEqual(@as(i16, 30), std.mem.readInt(i16, gyro_buf[4..6], .little));
}
