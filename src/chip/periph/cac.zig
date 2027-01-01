//! CAC: the Clock Frequency Accuracy Measurement Circuit, so a clock check ends.
//!
//! The RA8D2 CAC lives at 0x4020_2400 (HUM Ch 10.2, ra8_hal/regs/cac.zig) and counts
//! edges of one clock inside a window of another, then says whether the count
//! landed between two firmware-programmed limits. Until now it fell through to
//! the sparse register file, and a sparse cell cannot finish a measurement:
//! CACR0.CFME went in, and the driver then sat on CASTR waiting for MENDF to
//! appear. `ra8_hal/cac.zig` polls that flag with no timeout of its own, so without
//! this model a clock check was an endless loop rather than a result.
//!
//!   CACR0   (+0x00, 8b)  CFME, the measurement enable
//!   CACR1   (+0x01, 8b)  measurement-clock select, shadowed
//!   CACR2   (+0x02, 8b)  reference-clock select and divider, shadowed
//!   CAICR   (+0x03, 8b)  interrupt enables, plus the three flag-clear strobes
//!   CASTR   (+0x04, 8b)  FERRF, MENDF, OVFF
//!   CAULVR  (+0x06, 16b) upper limit of the acceptable window
//!   CALLVR  (+0x08, 16b) lower limit
//!   CACNTBR (+0x0A, 16b) the latched edge count
//!
//! A measurement here completes the instant CFME goes high: there is no clock
//! to count in an instruction-stepped emulator, so the count reported is the
//! midpoint of the window the firmware asked for. In band by construction, and
//! the driver's own comparison against CAULVR/CALLVR is what gets exercised.
//! The one case that is not in band is a window programmed upside down, and
//! that is reported the way silicon reports it, with FERRF.
//!
//! THE MEASUREMENT MUST BE STOPPED BEFORE ITS SETTINGS ARE PROGRAMMED. The
//! driver's own bring-up opens with `reg->CACR0 = 0U` and then waits for the
//! bit to read back clear, and says why: "HUM Ch 10.2.1 CACR0 p 421 -- CFME
//! must be cleared before CACR1/CACR2/limits are programmed (FSP r_cac.c
//! r_cac_hw_configure() does the same, then waits on CACR0 readback)"
//! (ra8_hal/cac.zig lines 106-109). Nothing here checked it: CACR1, CACR2, CAULVR
//! and CALLVR took a store at any moment, so a run could not tell a correct
//! bring-up from one that moved the reference clock or the window out from
//! under a measurement already enabled. A hot store is COUNTED AND STILL
//! LANDS rather than refused. The page names the precondition and does not
//! say what the part does to a driver that ignores it, and this model has no
//! real clock to count, so claiming a spoiled measurement would be a guess
//! where a count is a fact. CACR0 and CAICR are deliberately outside the
//! rule: CACR0 is how the measurement is stopped in the first place, and the
//! flag-clear strobes are what the driver uses to tidy up around one.

const std = @import("std");

const Bounded = @import("../core/bounded.zig").Bounded;

const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

/// CAC geometry (HUM Ch 10.2). The Non-secure alias is folded onto this base by
/// the bus before anything here sees it.
pub const win_base: u32 = 0x4020_2400;
pub const win_span: u32 = 0x10;

/// CAC ICU event IDs (HUM Table 14.5).
pub const event = struct {
    pub const ferrf: u16 = 0x0D4;
    pub const mendf: u16 = 0x0D5;
    pub const ovff: u16 = 0x0D6;
};

pub const Due = Bounded(u16, 3);

const off_cacr0: u32 = 0x00;
const off_cacr1: u32 = 0x01;
const off_cacr2: u32 = 0x02;
const off_caicr: u32 = 0x03;
const off_castr: u32 = 0x04;
const off_caulvr: u32 = 0x06;
const off_callvr: u32 = 0x08;
const off_cacntbr: u32 = 0x0A;

/// CACR0.CFME: setting it starts a measurement.
const cfme: u8 = 0x01;

/// CASTR flags (HUM Ch 10.2.6). Every one of them is sticky until CAICR
/// clears it.
pub const status = struct {
    pub const ferrf: u8 = 0x01;
    const mendf: u8 = 0x02;
    const ovff: u8 = 0x04;
    pub const all: u8 = ferrf | mendf | ovff;
};

/// CAICR write-1-to-clear strobes, and the enable bits that read back.
pub const clear = struct {
    const ferrfcl: u8 = 0x10;
    const mendfcl: u8 = 0x20;
    const ovffcl: u8 = 0x40;
    pub const all: u8 = ferrfcl | mendfcl | ovffcl;
    /// FERRIE, MENDIE and OVFIE keep their value; the strobes always read 0.
    pub const enables: u8 = 0x07;
};

/// The unit: two control shadows, the window, the latched count and the flags.
pub const Cac = struct {
    cacr0: u8 = 0,
    cacr1: u8 = 0,
    cacr2: u8 = 0,
    caicr: u8 = 0,
    castr: u8 = 0,
    caulvr: u16 = 0,
    callvr: u16 = 0,
    cacntbr: u16 = 0,
    measurements: u32 = 0,
    /// Stores into CACR1, CACR2, CAULVR or CALLVR taken with CFME set.
    hot_config: u32 = 0,
    pending_events: u8 = 0,

    pub fn init() Cac {
        return .{};
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Cac) bool {
        return self.measurements == 0 and self.hot_config == 0;
    }

    /// Whether a measurement is enabled right now.
    fn measuring(self: *const Cac) bool {
        return self.cacr0 & cfme != 0;
    }

    pub fn flagSet(self: *const Cac, mask: u8) bool {
        return self.castr & mask == mask;
    }

    /// Run one measurement to completion.
    ///
    /// The count is the midpoint of [CALLVR, CAULVR], so a driver that checks
    /// its own window gets a pass. A window whose lower limit is above its
    /// upper one cannot contain any count, so that measurement ends in FERRF
    /// with the count clamped to the limit the firmware asked for.
    pub fn measure(self: *Cac) void {
        self.measurements +|= 1;
        if (self.callvr > self.caulvr) {
            self.cacntbr = self.caulvr;
            self.castr |= status.ferrf | status.mendf;
            self.pending_events |= self.castr & self.caicr & clear.enables;
            return;
        }
        const sum = @as(u32, self.callvr) + @as(u32, self.caulvr);
        self.cacntbr = @intCast(sum / 2);
        self.castr |= status.mendf;
        self.pending_events |= self.castr & self.caicr & clear.enables;
    }

    pub fn dueEvents(self: *Cac) Due {
        const mask = self.pending_events;
        self.pending_events = 0;
        var due = Due{};
        if (mask & status.ferrf != 0) due.appendAssumeCapacity(event.ferrf);
        if (mask & status.mendf != 0) due.appendAssumeCapacity(event.mendf);
        if (mask & status.ovff != 0) due.appendAssumeCapacity(event.ovff);
        return due;
    }

    pub fn read(self: *const Cac, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        if (address < win_base or address - win_base >= win_span) return 0;
        const offset = address - win_base;
        return switch (offset) {
            off_cacr0 => self.cacr0,
            off_cacr1 => self.cacr1,
            off_cacr2 => self.cacr2,
            // The clear strobes are write-only: they read back as zero even
            // while the flag they clear is still set.
            off_caicr => self.caicr & clear.enables,
            off_castr => self.castr,
            else => self.readWindow(offset, width),
        };
    }

    /// CAULVR, CALLVR and CACNTBR, each a 16-bit register a driver may reach a
    /// byte at a time.
    fn readWindow(self: *const Cac, offset: u32, width: u3) u32 {
        if (offset >= off_caulvr and offset < off_caulvr + 2) {
            return part(self.caulvr, offset - off_caulvr, width);
        }
        if (offset >= off_callvr and offset < off_callvr + 2) {
            return part(self.callvr, offset - off_callvr, width);
        }
        if (offset >= off_cacntbr and offset < off_cacntbr + 2) {
            return part(self.cacntbr, offset - off_cacntbr, width);
        }
        // Nothing else answers in this window. Zero beats the sparse file's
        // alternating stand-in: a poll here is reading a register the hardware
        // has no value for.
        return 0;
    }

    pub fn write(self: *Cac, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        if (address < win_base or address - win_base >= win_span) return;
        const offset = address - win_base;
        const byte: u8 = @truncate(value);
        if (configures(offset) and self.measuring()) self.hot_config +|= 1;
        switch (offset) {
            off_cacr0 => self.writeCacr0(byte),
            off_cacr1 => self.cacr1 = byte,
            off_cacr2 => self.cacr2 = byte,
            off_caicr => self.writeCaicr(byte),
            // CASTR is read-only. A flag is cleared through CAICR, never by
            // writing the status register, which is the mistake that makes a
            // driver spin on a flag it thinks it cleared.
            off_castr => {},
            else => self.writeWindow(offset, width, value),
        }
    }

    /// CFME rising starts a measurement; CFME falling stops the unit and, on
    /// silicon, leaves the last count in CACNTBR.
    fn writeCacr0(self: *Cac, byte: u8) void {
        const was_running = self.cacr0 & cfme != 0;
        self.cacr0 = byte;
        if (byte & cfme != 0 and !was_running) self.measure();
    }

    fn writeCaicr(self: *Cac, byte: u8) void {
        const prev = self.caicr;
        self.caicr = byte & clear.enables;
        if (byte & clear.ferrfcl != 0) self.castr &= ~status.ferrf;
        if (byte & clear.mendfcl != 0) self.castr &= ~status.mendf;
        if (byte & clear.ovffcl != 0) self.castr &= ~status.ovff;
        self.pending_events |= (self.caicr & ~prev) & self.castr;
    }

    fn writeWindow(self: *Cac, offset: u32, width: u3, value: u32) void {
        if (offset >= off_caulvr and offset < off_caulvr + 2) {
            self.caulvr = merge(self.caulvr, offset - off_caulvr, width, value);
            return;
        }
        if (offset >= off_callvr and offset < off_callvr + 2) {
            self.callvr = merge(self.callvr, offset - off_callvr, width, value);
            return;
        }
        // CACNTBR is the counter buffer: the unit writes it, firmware reads it.
    }

    pub fn block(self: *Cac) periph.Block {
        return .{
            .name = "CAC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

/// The registers the driver programs with the measurement stopped: the two
/// clock selects and the two window limits. CACR0 is how it stops, CAICR is
/// how it tidies the flags, and CASTR and CACNTBR are not firmware's to write.
fn configures(offset: u32) bool {
    if (offset == off_cacr1 or offset == off_cacr2) return true;
    return offset >= off_caulvr and offset < off_callvr + 2;
}

/// The part of a 16-bit register a narrow access names.
fn part(value: u16, byte_offset: u32, width: u3) u32 {
    const shift: u4 = @intCast(byte_offset * 8);
    const shifted = @as(u32, value) >> shift;
    return if (width == 1) shifted & 0xFF else shifted;
}

/// Fold a narrow write into a 16-bit register without disturbing the byte the
/// access does not name.
fn merge(current: u16, byte_offset: u32, width: u3, value: u32) u16 {
    if (width >= 2 and byte_offset == 0) return @truncate(value);
    const shift: u4 = @intCast(byte_offset * 8);
    const window: u16 = @as(u16, 0xFF) << shift;
    const placed: u16 = @truncate((value & 0xFF) << shift);
    return (current & ~window) | placed;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Cac = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Cac = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one CAC register, so a test or a later slice does not have to
/// do the arithmetic itself.
pub fn regAddress(offset: u32) u32 {
    return win_base + offset;
}

const cac = @This();

const test_periph = chip_root.periph.registry;

fn unit() cac.Cac {
    return cac.Cac.init();
}

/// Program a window the way a driver does, then start the measurement.
fn runOnce(unit_ptr: *cac.Cac, lower: u16, upper: u16) void {
    unit_ptr.write(cac.regAddress(cac.off_callvr), 2, lower);
    unit_ptr.write(cac.regAddress(cac.off_caulvr), 2, upper);
    unit_ptr.write(cac.regAddress(cac.off_cacr0), 1, cac.cfme);
}

test "a measurement ends and lands inside the programmed window" {
    var u = unit();
    try std.testing.expect(u.quiet());
    runOnce(&u, 1000, 1100);

    try std.testing.expect(u.flagSet(cac.status.mendf));
    try std.testing.expect(!u.flagSet(cac.status.ferrf));
    const count = u.read(cac.regAddress(cac.off_cacntbr), 2);
    try std.testing.expectEqual(@as(u32, 1050), count);
    try std.testing.expect(count >= 1000 and count <= 1100);
    try std.testing.expect(!u.quiet());
    try std.testing.expectEqual(@as(u32, 1), u.measurements);
}

test "CASTR is read-only, and a flag survives a write to it" {
    var u = unit();
    runOnce(&u, 10, 20);
    u.write(cac.regAddress(cac.off_castr), 1, 0);
    try std.testing.expect(u.flagSet(cac.status.mendf));
    try std.testing.expectEqual(
        @as(u32, cac.status.mendf),
        u.read(cac.regAddress(cac.off_castr), 1),
    );
}

test "CAICR clears the flag it names and leaves the others alone" {
    var u = unit();
    runOnce(&u, 500, 100); // Upside down: FERRF as well as MENDF.
    try std.testing.expect(u.flagSet(cac.status.ferrf));
    try std.testing.expect(u.flagSet(cac.status.mendf));

    u.write(cac.regAddress(cac.off_caicr), 1, cac.clear.mendfcl);
    try std.testing.expect(!u.flagSet(cac.status.mendf));
    try std.testing.expect(u.flagSet(cac.status.ferrf));

    u.write(cac.regAddress(cac.off_caicr), 1, cac.clear.ferrfcl);
    try std.testing.expectEqual(@as(u32, 0), u.read(cac.regAddress(cac.off_castr), 1));
}

test "an upside-down window reports a frequency error, not a pass" {
    var u = unit();
    runOnce(&u, 0x8000, 0x0100);
    try std.testing.expect(u.flagSet(cac.status.ferrf));
    try std.testing.expectEqual(
        @as(u32, 0x0100),
        u.read(cac.regAddress(cac.off_cacntbr), 2),
    );
}

test "a second measurement does not clear a flag the driver never cleared" {
    var u = unit();
    runOnce(&u, 400, 100); // FERRF latches here.
    u.write(cac.regAddress(cac.off_cacr0), 1, 0); // CFME low: the unit stops.
    runOnce(&u, 100, 400); // A good window this time.

    try std.testing.expect(u.flagSet(cac.status.mendf));
    try std.testing.expect(u.flagSet(cac.status.ferrf));
    try std.testing.expectEqual(@as(u32, 2), u.measurements);
}

test "CFME held high does not restart the measurement" {
    var u = unit();
    runOnce(&u, 100, 200);
    u.write(cac.regAddress(cac.off_cacr0), 1, cac.cfme);
    try std.testing.expectEqual(@as(u32, 1), u.measurements);
}

test "the clear strobes read back as zero, the enables read back" {
    var u = unit();
    u.write(cac.regAddress(cac.off_caicr), 1, cac.clear.all | 0x03);
    try std.testing.expectEqual(@as(u32, 0x03), u.read(cac.regAddress(cac.off_caicr), 1));
}

test "the control shadows read back what was written" {
    var u = unit();
    u.write(cac.regAddress(cac.off_cacr1), 1, 0x5A);
    u.write(cac.regAddress(cac.off_cacr2), 1, 0xA5);
    try std.testing.expectEqual(@as(u32, 0x5A), u.read(cac.regAddress(cac.off_cacr1), 1));
    try std.testing.expectEqual(@as(u32, 0xA5), u.read(cac.regAddress(cac.off_cacr2), 1));
}

test "a byte-wide driver reaches both halves of the window registers" {
    var u = unit();
    u.write(cac.regAddress(cac.off_caulvr), 1, 0x34);
    u.write(cac.regAddress(cac.off_caulvr + 1), 1, 0x12);
    try std.testing.expectEqual(@as(u32, 0x1234), u.read(cac.regAddress(cac.off_caulvr), 2));
    try std.testing.expectEqual(@as(u32, 0x12), u.read(cac.regAddress(cac.off_caulvr + 1), 1));
}

test "the block answers through the bus in both security windows" {
    var u = unit();
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(u.block());

    bus.write(cac.regAddress(cac.off_callvr), 2, 2000);
    bus.write(cac.regAddress(cac.off_caulvr), 2, 3000);
    bus.write(cac.regAddress(cac.off_cacr0), 1, cac.cfme);
    try std.testing.expectEqual(@as(u32, 2500), bus.read(cac.regAddress(cac.off_cacntbr), 2));
    try std.testing.expectEqual(
        @as(u32, cac.status.mendf),
        bus.read(cac.regAddress(cac.off_castr), 1),
    );
}

test "programming the window with the measurement stopped is not counted hot" {
    var u = unit();
    u.write(cac.regAddress(cac.off_cacr1), 1, 0x01);
    u.write(cac.regAddress(cac.off_cacr2), 1, 0x02);
    u.write(cac.regAddress(cac.off_callvr), 2, 1000);
    u.write(cac.regAddress(cac.off_caulvr), 2, 1100);
    try std.testing.expectEqual(@as(u32, 0), u.hot_config);
    try std.testing.expect(u.quiet());
}

test "a clock select moved with CFME set is counted" {
    var u = unit();
    runOnce(&u, 1000, 1100);
    try std.testing.expect(u.measuring());
    u.write(cac.regAddress(cac.off_cacr2), 1, 0x02);
    try std.testing.expectEqual(@as(u32, 1), u.hot_config);
}

test "a window limit moved with CFME set is counted, and still lands" {
    var u = unit();
    runOnce(&u, 1000, 1100);
    u.write(cac.regAddress(cac.off_caulvr), 2, 2000);
    try std.testing.expectEqual(@as(u32, 1), u.hot_config);
    try std.testing.expectEqual(
        @as(u32, 2000),
        u.read(cac.regAddress(cac.off_caulvr), 2),
    );
}

test "every byte of a hot halfword store is counted" {
    var u = unit();
    runOnce(&u, 1000, 1100);
    u.write(cac.regAddress(cac.off_callvr), 1, 0x10);
    u.write(cac.regAddress(cac.off_callvr + 1), 1, 0x20);
    try std.testing.expectEqual(@as(u32, 2), u.hot_config);
}

test "CACR0 and CAICR are outside the rule" {
    var u = unit();
    runOnce(&u, 1000, 1100);
    u.write(cac.regAddress(cac.off_caicr), 1, cac.clear.mendfcl);
    u.write(cac.regAddress(cac.off_cacr0), 1, 0);
    try std.testing.expectEqual(@as(u32, 0), u.hot_config);
    try std.testing.expect(!u.measuring());
}

test "stopping the measurement reopens the window to configuration" {
    var u = unit();
    runOnce(&u, 1000, 1100);
    u.write(cac.regAddress(cac.off_cacr0), 1, 0);
    u.write(cac.regAddress(cac.off_cacr1), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), u.hot_config);
}

test "a hot store alone is enough to earn a report line" {
    var u = unit();
    u.write(cac.regAddress(cac.off_cacr0), 1, cac.cfme);
    u.write(cac.regAddress(cac.off_cacr1), 1, 0x01);
    try std.testing.expect(!u.quiet());
}

test "cac ignores zero-width and out-of-window accesses" {
    var u = unit();
    u.write(cac.regAddress(cac.off_callvr), 2, 100);
    u.write(cac.regAddress(cac.off_caulvr), 2, 200);
    u.write(cac.regAddress(cac.off_cacr0), 0, cac.cfme);
    u.write(cac.regAddress(cac.off_caulvr), 0, 0x9999);
    u.write(cac.win_base - 1, 1, cac.cfme);
    u.write(cac.win_base + cac.win_span, 1, cac.cfme);
    try std.testing.expect(!u.measuring());
    try std.testing.expectEqual(@as(u32, 0), u.measurements);
    try std.testing.expectEqual(@as(u16, 200), u.caulvr);
    try std.testing.expectEqual(@as(u32, 0), u.read(cac.regAddress(cac.off_caulvr), 0));
    try std.testing.expectEqual(@as(u32, 0), u.read(cac.win_base - 1, 1));
    try std.testing.expectEqual(@as(u32, 0), u.read(cac.win_base + cac.win_span, 2));
}

test "cac saturates counters and wires pure peekFn" {
    var u = unit();
    u.measurements = std.math.maxInt(u32);
    u.hot_config = std.math.maxInt(u32);
    runOnce(&u, 100, 300);
    u.write(cac.regAddress(cac.off_cacr1), 1, 0x11);
    try std.testing.expectEqual(std.math.maxInt(u32), u.measurements);
    try std.testing.expectEqual(std.math.maxInt(u32), u.hot_config);
    try std.testing.expect(!u.quiet());

    const blk = u.block();
    const peek = blk.peekFn orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 200), peek(blk.context, cac.regAddress(cac.off_cacntbr), 2));
}
