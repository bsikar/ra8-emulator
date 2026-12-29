//! The MAX17048-class fuel gauge on the carrier's I2C line, 7-bit address
//! 0x36, and the battery state the run gives it.
//!
//! The part is a file of big-endian sixteen-bit registers behind a byte
//! pointer: a transfer names a register, then a word goes down high byte
//! first or a word comes back. A battery monitor reads VCELL, SOC and CRATE
//! and reports a percentage and a direction from them.
const std = @import("std");

const bus = @import("ra8_chip").periph.riic.bus;

pub const address: u7 = 0x36;

/// The registers this part has, and the end of the mapped word space
/// (MAX17048/MAX17049 datasheet Rev 4, Table 2).
pub const reg = struct {
    pub const vcell: u8 = 0x02;
    pub const soc: u8 = 0x04;
    pub const mode: u8 = 0x06;
    pub const version: u8 = 0x08;
    pub const hibrt: u8 = 0x0A;
    pub const config: u8 = 0x0C;
    pub const valrt: u8 = 0x14;
    pub const crate: u8 = 0x16;
    pub const vreset: u8 = 0x18;
    pub const status: u8 = 0x1A;
    pub const command: u8 = 0xFE;
    pub const count: usize = 0x1C;
    pub const word_bytes: usize = 2;
};

/// Power-on reset defaults from MAX17048 datasheet Table 2.
pub const defaults = struct {
    pub const hibrt: u16 = 0x8030;
    pub const config: u16 = 0x971C;
    pub const valrt: u16 = 0x00FF;
    pub const vreset: u16 = 0x9600;
    pub const status: u16 = status_bits.ri;
};

/// STATUS (0x1A) register bit masks: bits [13:8] are write-0-to-clear (W0C),
/// bit 14 (EnVR) is read/write.
pub const status_bits = struct {
    pub const ri: u16 = 0x0100;
    pub const vh: u16 = 0x0200;
    pub const vl: u16 = 0x0400;
    pub const vr: u16 = 0x0800;
    pub const hd: u16 = 0x1000;
    pub const sc: u16 = 0x2000;
    pub const envr: u16 = 0x4000;
    pub const w0c_mask: u16 = ri | vh | vl | vr | hd | sc;
};

/// What the gauge reports about the cell. VCELL uses 78.125 uV/LSB, SOC's high
/// byte is integer percent, CRATE is signed at 0.208 %/hr.
pub const cell = struct {
    pub const default_soc: u8 = 72;
    pub const full: u8 = 100;
    pub const vcell_empty: u16 = 0x9A00;
    pub const vcell_step: u16 = 0x0080;
    pub const vcell: u16 = vcell_empty + @as(u16, default_soc) * vcell_step;
    pub const version: u16 = 0x0012;
    pub const crate_magnitude: i16 = 0x0018;
    pub const percent_shift: u4 = 8;

    pub fn vcellForSoc(soc_pct: u8) u16 {
        return vcell_empty + @as(u16, @min(soc_pct, full)) * vcell_step;
    }
};

/// The word a driver puts in CMD to power-on-reset the gauge.
pub const power_on_reset: u16 = 0x5400;

pub const Error = error{SocOutOfRange};

/// What the run says is in the battery. Set before the board moves, read
/// back through the register file.
pub const Battery = struct {
    soc_pct: u8 = cell.default_soc,
    charging: bool = false,
};

pub const Gauge = struct {
    registers: [reg.count]u8 = @splat(0),
    battery: Battery = .{},
    /// Where the pointer stands, whether this transfer named it, whether an
    /// invalid pointer rejected the rest of the transfer, and the high byte of
    /// a word that has not landed yet.
    pointer: u8 = 0,
    pointed: bool = false,
    rejected: bool = false,
    high: ?u8 = null,
    /// Words the monitor read, and words that landed in a writable register.
    reads: u32 = 0,
    writes: u32 = 0,
    /// Stores into a register the gauge measures for itself.
    read_only: u32 = 0,
    /// A pointer landing inside a word rather than on one.
    misaligned: u32 = 0,
    /// A pointer naming a register this part does not have.
    unmapped: u32 = 0,
    /// Power-on-reset commands carried out.
    resets: u32 = 0,
    /// Transfers that ended holding half a word, which the gauge never saw.
    torn: u32 = 0,

    /// Lay the register file down from the battery state.
    pub fn init(battery: Battery) Error!Gauge {
        var gauge = Gauge{};
        try gauge.setBattery(battery);
        return gauge;
    }

    /// The part as it comes up when plugged in: a default battery behind a
    /// seeded register file, not the zeroed file `.{}` leaves.
    pub fn powerOn() Gauge {
        comptime std.debug.assert((Battery{}).soc_pct <= cell.full);
        var gauge = Gauge{};
        gauge.seed();
        return gauge;
    }

    pub fn quiet(self: *const Gauge) bool {
        return self.reads == 0 and self.writes == 0 and self.read_only == 0 and
            self.misaligned == 0 and self.unmapped == 0 and self.resets == 0 and
            self.torn == 0;
    }

    /// A state-of-charge over full is refused rather than quietly clamped.
    pub fn setBattery(self: *Gauge, battery: Battery) Error!void {
        if (battery.soc_pct > cell.full) return Error.SocOutOfRange;
        self.battery = battery;
        self.seed();
    }

    fn seed(self: *Gauge) void {
        self.registers = @splat(0);
        self.put(reg.vcell, cell.vcellForSoc(self.battery.soc_pct));
        self.put(reg.soc, @as(u16, self.battery.soc_pct) << cell.percent_shift);
        self.put(reg.version, cell.version);
        self.put(reg.hibrt, defaults.hibrt);
        self.put(reg.config, defaults.config);
        self.put(reg.valrt, defaults.valrt);
        const rate = if (self.battery.charging) cell.crate_magnitude else -cell.crate_magnitude;
        self.put(reg.crate, @bitCast(rate));
        self.put(reg.vreset, defaults.vreset);
        self.put(reg.status, defaults.status);
    }

    fn put(self: *Gauge, at: u8, value: u16) void {
        self.registers[at] = @truncate(value >> cell.percent_shift);
        self.registers[at + 1] = @truncate(value);
    }

    pub fn word(self: *const Gauge, at: u8) u16 {
        return (@as(u16, self.registers[at]) << cell.percent_shift) | self.registers[at + 1];
    }

    /// The pointer first, then the word high byte first.
    pub fn write(self: *Gauge, byte: u8) void {
        if (self.rejected) return;
        if (!self.pointed) {
            self.point(byte);
            return;
        }
        const high = self.high orelse {
            self.high = byte;
            return;
        };
        self.high = null;
        self.land((@as(u16, high) << cell.percent_shift) | byte);
    }

    fn point(self: *Gauge, at: u8) void {
        if (at == reg.command) {
            self.pointer = at;
            self.pointed = true;
            return;
        }
        if (at % reg.word_bytes != 0) {
            self.misaligned += 1;
            self.rejected = true;
            return;
        }
        if (at >= reg.count) {
            self.unmapped += 1;
            self.rejected = true;
            return;
        }
        self.pointer = at;
        self.pointed = true;
    }

    fn land(self: *Gauge, value: u16) void {
        if (self.pointer == reg.command) {
            if (value == power_on_reset) {
                self.seed();
                self.resets += 1;
            }
            return;
        }
        if (self.pointer == reg.status) {
            const current = self.word(reg.status);
            const next = (current & value & status_bits.w0c_mask) | (value & status_bits.envr);
            self.put(reg.status, next);
            self.writes += 1;
            self.advance();
            return;
        }
        if (owned(self.pointer)) {
            self.read_only += 1;
        } else {
            self.put(self.pointer, value);
            self.writes += 1;
        }
        self.advance();
    }

    fn advance(self: *Gauge) void {
        if (@as(usize, self.pointer) + reg.word_bytes >= reg.count) {
            self.pointed = false;
            return;
        }
        self.pointer += @intCast(reg.word_bytes);
    }

    /// Serve whole words from the pointer on. The command register is
    /// write-only, and a burst that reaches the end of the map stops there.
    pub fn read(self: *Gauge, into: []u8) usize {
        if (self.pointer == reg.command) {
            self.unmapped += 1;
            return 0;
        }
        var served: usize = 0;
        while (served < into.len) : (served += 1) {
            const at = @as(usize, self.pointer) + served;
            if (at >= reg.count) break;
            into[served] = self.registers[at];
        }
        if (served == 0) return 0;
        self.reads += 1;
        self.pointer = @intCast(@min(@as(usize, self.pointer) + served, reg.count - reg.word_bytes));
        return served;
    }

    /// A transfer ended. A word the controller only half wrote is lost with
    /// it, the way it is lost on the wire.
    pub fn stop(self: *Gauge) void {
        if (self.high != null) {
            self.torn += 1;
            self.high = null;
        }
        self.pointed = false;
        self.rejected = false;
    }

    pub fn device(self: *Gauge) bus.Device {
        return .{
            .address = address,
            .context = self,
            .writeFn = writeThunk,
            .readFn = readThunk,
            .stopFn = stopThunk,
        };
    }
};

/// Registers the gauge measures for itself: the host only reads these.
fn owned(at: u8) bool {
    return at == reg.vcell or at == reg.soc or at == reg.version or at == reg.crate;
}

fn writeThunk(context: *anyopaque, byte: u8) void {
    const self: *Gauge = @ptrCast(@alignCast(context));
    self.write(byte);
}

fn readThunk(context: *anyopaque, into: []u8) usize {
    const self: *Gauge = @ptrCast(@alignCast(context));
    return self.read(into);
}

fn stopThunk(context: *anyopaque) void {
    const self: *Gauge = @ptrCast(@alignCast(context));
    self.stop();
}

fn gaugeAt(soc: u8, charging: bool) !Gauge {
    return Gauge.init(.{ .soc_pct = soc, .charging = charging });
}

test "the state-of-charge register carries the percent the run asked for" {
    var gauge = try gaugeAt(64, false);
    try std.testing.expectEqual(@as(u16, 64) << 8, gauge.word(reg.soc));
}

test "a percent over full is refused, not clamped" {
    try std.testing.expectError(Error.SocOutOfRange, gaugeAt(120, false));
}

test "the charge rate carries the direction" {
    var charging = try gaugeAt(50, true);
    var flat = try gaugeAt(50, false);
    const up: i16 = @bitCast(charging.word(reg.crate));
    const down: i16 = @bitCast(flat.word(reg.crate));
    try std.testing.expect(up > 0);
    try std.testing.expect(down < 0);
}

test "a read serves the register the pointer names" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.version);
    var buffer: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), gauge.read(buffer[0..]));
    const value = @as(u16, buffer[0]) << 8 | buffer[1];
    try std.testing.expectEqual(cell.version, value);
    try std.testing.expectEqual(@as(u32, 1), gauge.reads);
}

test "a read walks on through the following registers" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.vcell);
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), gauge.read(buffer[0..]));
    const soc = @as(u16, buffer[2]) << 8 | buffer[3];
    try std.testing.expectEqual(@as(u16, 72) << 8, soc);
}

test "a pointer inside a word is refused" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.soc + 1);
    try std.testing.expectEqual(@as(u32, 1), gauge.misaligned);
    try std.testing.expect(!gauge.pointed);
}

test "a register the part does not have is refused" {
    var gauge = try gaugeAt(72, false);
    gauge.write(0x40);
    try std.testing.expectEqual(@as(u32, 1), gauge.unmapped);
    try std.testing.expect(!gauge.pointed);
}

test "a store over the state-of-charge is refused" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.soc);
    gauge.write(0x63);
    gauge.write(0x00);
    try std.testing.expectEqual(@as(u32, 1), gauge.read_only);
    try std.testing.expectEqual(@as(u16, 72) << 8, gauge.word(reg.soc));
}

test "a store into config lands" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.config);
    gauge.write(0x98);
    gauge.write(0x1E);
    try std.testing.expectEqual(@as(u16, 0x981E), gauge.word(reg.config));
    try std.testing.expectEqual(@as(u32, 1), gauge.writes);
}

test "a half-written word is lost at stop rather than landing" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.config);
    gauge.write(0x12);
    gauge.stop();
    try std.testing.expectEqual(@as(u32, 1), gauge.torn);
    try std.testing.expectEqual(defaults.config, gauge.word(reg.config));
}

test "the power-on-reset command lays the file down again with POR defaults" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.config);
    gauge.write(0x12);
    gauge.write(0x34);
    gauge.stop();
    gauge.write(reg.command);
    gauge.write(@truncate(power_on_reset >> 8));
    gauge.write(@truncate(power_on_reset));
    try std.testing.expectEqual(@as(u32, 1), gauge.resets);
    try std.testing.expectEqual(defaults.config, gauge.word(reg.config));
    try std.testing.expectEqual(defaults.hibrt, gauge.word(reg.hibrt));
    try std.testing.expectEqual(defaults.valrt, gauge.word(reg.valrt));
    try std.testing.expectEqual(defaults.vreset, gauge.word(reg.vreset));
    try std.testing.expectEqual(defaults.status, gauge.word(reg.status));
    try std.testing.expectEqual(@as(u16, 72) << 8, gauge.word(reg.soc));
}

test "a command word that is not the reset does nothing" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.command);
    gauge.write(0x00);
    gauge.write(0x01);
    try std.testing.expectEqual(@as(u32, 0), gauge.resets);
    try std.testing.expectEqual(@as(u32, 0), gauge.writes);
}

test "the command register answers nothing to a read" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.command);
    var buffer: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), gauge.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 1), gauge.unmapped);
}

test "a burst stops at the end of the mapped space" {
    var gauge = try gaugeAt(72, false);
    gauge.write(reg.status);
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), gauge.read(buffer[0..]));
}

test "a gauge nobody read is quiet" {
    var gauge = try gaugeAt(72, false);
    try std.testing.expect(gauge.quiet());
    gauge.write(reg.soc);
    var buffer: [2]u8 = undefined;
    _ = gauge.read(buffer[0..]);
    try std.testing.expect(!gauge.quiet());
}

test "the device seam answers at the part's address" {
    var gauge = try gaugeAt(72, false);
    const device = gauge.device();
    try std.testing.expectEqual(address, device.address);
    device.write(reg.soc);
    var buffer: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), device.read(buffer[0..]));
    try std.testing.expectEqual(@as(u8, 72), buffer[0]);
    device.stop();
}

test "a later battery state re-lays the register file and updates VCELL" {
    var gauge = try gaugeAt(72, false);
    const v72 = gauge.word(reg.vcell);
    try gauge.setBattery(.{ .soc_pct = 9, .charging = true });
    try std.testing.expectEqual(@as(u16, 9) << 8, gauge.word(reg.soc));
    try std.testing.expect(gauge.word(reg.vcell) < v72);
    try std.testing.expectEqual(cell.vcellForSoc(9), gauge.word(reg.vcell));
    const rate: i16 = @bitCast(gauge.word(reg.crate));
    try std.testing.expect(rate > 0);
}

test "STATUS register supports W0C clearing of POR RI and alert flags" {
    var gauge = try gaugeAt(72, false);
    try std.testing.expectEqual(status_bits.ri, gauge.word(reg.status));
    // Writing 1s to W0C bits does not set them and keeps RI intact, while EnVR is R/W.
    gauge.write(reg.status);
    gauge.write(0xFF);
    gauge.write(0xFF);
    gauge.stop();
    try std.testing.expectEqual(status_bits.ri | status_bits.envr, gauge.word(reg.status));
    try std.testing.expectEqual(@as(u32, 0), gauge.read_only);
    // Writing 0 clears RI and EnVR.
    gauge.write(reg.status);
    gauge.write(0x00);
    gauge.write(0x00);
    gauge.stop();
    try std.testing.expectEqual(@as(u16, 0x0000), gauge.word(reg.status));
}

test "bad pointer rejects remaining bytes in the same transfer until stop" {
    var gauge = try gaugeAt(72, false);
    gauge.write(0x40);
    gauge.write(reg.config);
    gauge.write(0x11);
    gauge.write(0x22);
    try std.testing.expectEqual(@as(u32, 1), gauge.unmapped);
    try std.testing.expectEqual(@as(u32, 0), gauge.writes);
    try std.testing.expectEqual(defaults.config, gauge.word(reg.config));
    gauge.stop();
    gauge.write(reg.config);
    gauge.write(0x11);
    gauge.write(0x22);
    gauge.stop();
    try std.testing.expectEqual(@as(u16, 0x1122), gauge.word(reg.config));
}
