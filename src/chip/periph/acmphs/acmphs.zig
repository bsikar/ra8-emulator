//! ACMPHS: the six high-speed analog comparators at 0x4023_6000 (stride 0x100,
//! HUM Ch 56).
//!
//!   CMPCTL   (+0x00, 8b)  CINV, COE, CSTEN, CEG[1:0], CDFS[1:0], HCMPON
//!   CMPSEL0  (+0x04, 8b)  plus-input selection
//!   CMPSEL1  (+0x08, 8b)  minus-input (reference) selection
//!   CMPMON   (+0x0C, 8b)  output monitor, read-only, derived from comparison
//!   CPIOC    (+0x10, 8b)  output polarity / pin control
//!   CPINTCTL (+0x40, 8b)  interrupt control
//!   CPMSKCTL (+0x44, 8b)  interrupt mask control (bit 0 = mask)
//!
//! Each channel compares its analog plus and reference inputs (with optional
//! DAC_B channel 0/1 loopback), derives read-only CMPMON, and raises edge-
//! qualified ICU/ELC events on CEG[1:0] transitions when unmasked.
const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;
const dac = @import("../dac/dac.zig");
pub const output = @import("output.zig");
const periph = @import("../registry.zig");

/// ACMPHS geometry. The bus folds the Non-secure alias onto this base.
pub const win_base: u32 = 0x4023_6000;
pub const stride: u32 = 0x100;
pub const channel_count: usize = 6;
pub const win_span: u32 = stride * @as(u32, channel_count);

/// Base ICU/ELC event number for ACMPHS0..5 (`0x08E..0x093`).
pub const event_base: u16 = 0x08E;

/// CMPSEL1 internal DAC_B reference encodings (HUM Ch 56).
pub const ref_sel = struct {
    pub const dac0: u8 = 0x04;
    pub const dac1: u8 = 0x08;
};

/// CPMSKCTL bit 0 masks interrupt / ELC event generation when set.
const mask_irq_bit: u8 = 0x01;

/// Default analog reference rail (mV) for converting 12-bit DAC_B codes.
pub const default_vref_mv: u16 = 3300;

/// Events raised across all six channels during a boundary.
pub const Due = Bounded(u16, channel_count);

/// The monitor rule, re-exported so callers reach it through this block.
pub const monitor = output;

pub const off = struct {
    pub const cmpctl: u32 = 0x00;
    pub const cmpsel0: u32 = 0x04;
    pub const cmpsel1: u32 = 0x08;
    pub const cmpmon: u32 = 0x0C;
    pub const cpioc: u32 = 0x10;
    pub const cpintctl: u32 = 0x40;
    pub const cpmskctl: u32 = 0x44;
};

/// ICU/ELC event number for ACMPHS `channel` (0..5).
pub fn eventFor(channel: usize) u16 {
    return event_base + @as(u16, @intCast(channel));
}

/// One comparator channel: registers, analog inputs, optional DAC_B loopback,
/// and edge-detection state.
pub const Channel = struct {
    cmpctl: u8 = 0,
    cmpsel0: u8 = 0,
    cmpsel1: u8 = 0,
    cpioc: u8 = 0,
    cpintctl: u8 = 0,
    cpmskctl: u8 = 0,
    shadow: [stride]u8 = @splat(0),
    /// Injected analog plus-input voltage (mV).
    plus_mv: u16 = 0,
    /// Injected analog reference-input voltage (mV).
    minus_mv: u16 = 0,
    /// Optional explicit DAC_B channel (0 or 1) routed to plus/minus input.
    dac_plus: ?u1 = null,
    dac_minus: ?u1 = null,
    /// Resolved voltages last evaluated (including active DAC_B loopback).
    effective_plus_mv: u16 = 0,
    effective_minus_mv: u16 = 0,
    was_operating: bool = false,
    last_level: u8 = 0,
    pending_event: bool = false,
    /// Matching output edges raised as ICU/ELC events.
    edges: u32 = 0,
    /// Reads of CMPMON while the comparator was operating.
    polls: u32 = 0,
    /// Reads of CMPMON with HCMPON clear, which monitor nothing.
    dark_polls: u32 = 0,
    /// Stores aimed at CMPMON, which is read-only.
    refused: u32 = 0,

    pub fn quiet(self: *const Channel) bool {
        return self.polls == 0 and self.dark_polls == 0 and self.refused == 0 and
            self.edges == 0 and self.cmpctl == 0;
    }

    pub fn operating(self: *const Channel) bool {
        return output.operating(self.cmpctl);
    }

    pub fn inverted(self: *const Channel) bool {
        return output.inverted(self.cmpctl);
    }

    pub fn driving(self: *const Channel) bool {
        return output.driving(self.cmpctl);
    }

    pub fn edge(self: *const Channel) output.Edge {
        return output.Edge.of(self.cmpctl);
    }

    /// CMPMON as firmware reads it, counting what kind of read it was.
    pub fn level(self: *Channel) u8 {
        if (self.operating()) self.polls +%= 1 else self.dark_polls +%= 1;
        return output.monitorFor(self.cmpctl, self.effective_plus_mv, self.effective_minus_mv);
    }

    fn evaluate(self: *Channel, plus_mv: u16, minus_mv: u16) void {
        self.effective_plus_mv = plus_mv;
        self.effective_minus_mv = minus_mv;
        if (!self.operating()) {
            self.was_operating = false;
            self.last_level = 0;
            return;
        }
        const now = output.monitorFor(self.cmpctl, plus_mv, minus_mv);
        if (self.was_operating and (self.cpmskctl & mask_irq_bit) == 0) {
            if (output.edgeMatches(self.edge(), self.last_level, now)) {
                self.pending_event = true;
                self.edges +%= 1;
            }
        }
        self.was_operating = true;
        self.last_level = now;
    }

    fn readByte(self: *Channel, local: u32) u8 {
        return switch (local) {
            off.cmpctl => self.cmpctl,
            off.cmpsel0 => self.cmpsel0,
            off.cmpsel1 => self.cmpsel1,
            off.cmpmon => self.level(),
            off.cpioc => self.cpioc,
            off.cpintctl => self.cpintctl,
            off.cpmskctl => self.cpmskctl,
            else => self.shadow[local],
        };
    }

    fn writeByte(self: *Channel, local: u32, byte: u8) bool {
        switch (local) {
            off.cmpctl => {
                self.cmpctl = byte;
                return true;
            },
            off.cmpsel0 => {
                self.cmpsel0 = byte;
                return true;
            },
            off.cmpsel1 => {
                self.cmpsel1 = byte;
                return true;
            },
            // Read-only: the comparator owns this one.
            off.cmpmon => self.refused +%= 1,
            off.cpioc => self.cpioc = byte,
            off.cpintctl => self.cpintctl = byte,
            off.cpmskctl => self.cpmskctl = byte,
            else => self.shadow[local] = byte,
        }
        return false;
    }
};

pub const Acmphs = struct {
    channels: [channel_count]Channel = @splat(Channel{}),
    /// Reference rail (mV) for converting 12-bit DAC_B codes.
    vref_mv: u16 = default_vref_mv,
    /// Latched DAC_B channel outputs (mV) updated by `syncDac`.
    dac_mv: [dac.channel_count]u16 = @splat(0),
    dac_driving: [dac.channel_count]bool = @splat(false),

    pub fn init() Acmphs {
        return .{};
    }

    pub fn quiet(self: *const Acmphs) bool {
        for (&self.channels) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    /// Set both analog inputs (mV) on `channel` and re-evaluate CMPMON/edges.
    pub fn setInputs(self: *Acmphs, channel: usize, plus_mv: u16, minus_mv: u16) void {
        if (channel >= channel_count) return;
        self.channels[channel].plus_mv = plus_mv;
        self.channels[channel].minus_mv = minus_mv;
        self.evaluateChannel(channel);
    }

    /// Set analog plus-input voltage (mV) on `channel` and re-evaluate.
    pub fn setPlusMv(self: *Acmphs, channel: usize, plus_mv: u16) void {
        if (channel >= channel_count) return;
        self.channels[channel].plus_mv = plus_mv;
        self.evaluateChannel(channel);
    }

    /// Set analog reference-input voltage (mV) on `channel` and re-evaluate.
    pub fn setMinusMv(self: *Acmphs, channel: usize, minus_mv: u16) void {
        if (channel >= channel_count) return;
        self.channels[channel].minus_mv = minus_mv;
        self.evaluateChannel(channel);
    }

    /// Bind optional DAC_B channel 0/1 loopback onto `channel`'s plus/minus inputs.
    pub fn setDacLoopback(self: *Acmphs, channel: usize, plus_dac: ?u1, minus_dac: ?u1) void {
        if (channel >= channel_count) return;
        self.channels[channel].dac_plus = plus_dac;
        self.channels[channel].dac_minus = minus_dac;
        self.evaluateChannel(channel);
    }

    /// Sample live DAC_B outputs and re-evaluate any channel using DAC loopback.
    pub fn syncDac(self: *Acmphs, unit: *const dac.Dac) void {
        var changed = false;
        for (0..dac.channel_count) |i| {
            const driving = unit.channels[i].driving();
            const mv: u16 = if (driving) dacCodeToMv(unit.channels[i].code(), self.vref_mv) else 0;
            if (self.dac_driving[i] != driving or self.dac_mv[i] != mv) {
                self.dac_driving[i] = driving;
                self.dac_mv[i] = mv;
                changed = true;
            }
        }
        if (!changed) return;
        for (0..channel_count) |ch| {
            self.evaluateChannel(ch);
        }
    }

    /// Drain pending edge-triggered ICU/ELC events across all six channels.
    pub fn dueEvents(self: *Acmphs) Due {
        var due = Due{};
        for (&self.channels, 0..) |*unit, i| {
            if (!unit.pending_event) continue;
            unit.pending_event = false;
            due.append(eventFor(i)) catch break;
        }
        return due;
    }

    fn resolvePlus(self: *const Acmphs, unit: *const Channel) u16 {
        if (unit.dac_plus) |d| {
            if (self.dac_driving[d]) return self.dac_mv[d];
        }
        return unit.plus_mv;
    }

    fn resolveMinus(self: *const Acmphs, unit: *const Channel) u16 {
        if (unit.dac_minus) |d| {
            if (self.dac_driving[d]) return self.dac_mv[d];
        }
        if (unit.cmpsel1 == ref_sel.dac0 and self.dac_driving[0]) return self.dac_mv[0];
        if (unit.cmpsel1 == ref_sel.dac1 and self.dac_driving[1]) return self.dac_mv[1];
        return unit.minus_mv;
    }

    fn evaluateChannel(self: *Acmphs, channel: usize) void {
        const unit = &self.channels[channel];
        unit.evaluate(self.resolvePlus(unit), self.resolveMinus(unit));
    }

    pub fn read(self: *Acmphs, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const unit = &self.channels[offset / stride];
        const local = offset % stride;
        const count: u32 = @min(@as(u32, width), 4);
        var value: u32 = 0;
        var index: u32 = 0;
        while (index < count and local + index < stride) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            value |= @as(u32, unit.readByte(local + index)) << shift;
        }
        return value;
    }

    pub fn write(self: *Acmphs, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const ch = offset / stride;
        const unit = &self.channels[ch];
        const local = offset % stride;
        const count: u32 = @min(@as(u32, width), 4);
        var dirty = false;
        var index: u32 = 0;
        while (index < count and local + index < stride) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            if (unit.writeByte(local + index, @truncate(value >> shift))) dirty = true;
        }
        if (dirty) self.evaluateChannel(ch);
    }

    pub fn block(self: *Acmphs) periph.Block {
        return .{
            .name = "ACMPHS",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn dacCodeToMv(code: u16, vref_mv: u16) u16 {
    return @intCast((@as(u32, code) * vref_mv) / 4095);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Acmphs = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Acmphs = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one channel's register window.
pub fn channelAddress(channel: usize) u32 {
    return win_base + @as(u32, @intCast(channel)) * stride;
}

const acmphs = @This();

fn ctl(unit: usize) u32 {
    return acmphs.channelAddress(unit) + acmphs.off.cmpctl;
}

fn mon(unit: usize) u32 {
    return acmphs.channelAddress(unit) + acmphs.off.cmpmon;
}

test "an untouched block stays out of the report" {
    var block = acmphs.Acmphs.init();
    try std.testing.expect(block.quiet());
}

test "CMPCTL reads back what firmware wrote" {
    var block = acmphs.Acmphs.init();
    const value = output.mask.hcmpon | output.mask.cinv | output.mask.coe;
    block.write(ctl(0), 1, value);
    try std.testing.expectEqual(@as(u32, value), block.read(ctl(0), 1));
}

test "CMPMON is read-only and the store is counted" {
    var block = acmphs.Acmphs.init();
    block.write(ctl(1), 1, output.mask.hcmpon);
    block.write(mon(1), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 1), block.channels[1].refused);
    try std.testing.expectEqual(@as(u32, 0), block.read(mon(1), 1));
}

test "a channel with HCMPON clear monitors nothing and the poll is counted dark" {
    var block = acmphs.Acmphs.init();
    try std.testing.expectEqual(@as(u32, 0), block.read(mon(2), 1));
    try std.testing.expectEqual(@as(u32, 1), block.channels[2].dark_polls);
    try std.testing.expectEqual(@as(u32, 0), block.channels[2].polls);
}

test "an operating inverted channel reads high" {
    var block = acmphs.Acmphs.init();
    block.write(ctl(3), 1, output.mask.hcmpon | output.mask.cinv);
    try std.testing.expectEqual(@as(u32, output.cmpmon), block.read(mon(3), 1));
    try std.testing.expectEqual(@as(u32, 1), block.channels[3].polls);
}

test "analog input comparison drives CMPMON and edge-qualified ICU/ELC events" {
    var block = acmphs.Acmphs.init();
    block.setInputs(0, 1000, 1650);
    // Rising edge (CEG=1 << 3) + operating.
    block.write(ctl(0), 1, output.mask.hcmpon | (1 << 3));
    try std.testing.expectEqual(@as(u32, 0), block.read(mon(0), 1));
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);

    // Crossing above reference raises rising edge event once.
    block.setPlusMv(0, 2000);
    try std.testing.expectEqual(@as(u32, output.cmpmon), block.read(mon(0), 1));
    const due = block.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(acmphs.eventFor(0), due.constSlice()[0]);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);

    // Falling back does not fire a rising-edge-only channel.
    block.setPlusMv(0, 1000);
    try std.testing.expectEqual(@as(u32, 0), block.read(mon(0), 1));
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);

    // Masking via CPMSKCTL bit 0 suppresses the next rising edge.
    block.write(acmphs.channelAddress(0) + acmphs.off.cpmskctl, 1, 0x01);
    block.setPlusMv(0, 2500);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);
}

test "DAC_B loopback feeds comparator reference via CMPSEL1 or explicit binding" {
    var block = acmphs.Acmphs.init();
    var dac_unit = dac.Dac.init();
    // Enable DAC0 (DACEN=1) and drive mid-scale (2048 -> ~1650 mV).
    dac_unit.write(dac.win_base + dac.off_dacr0, 4, dac.field.dacen);
    dac_unit.write(dac.win_base + dac.off_dadr, 2, 2048);

    // Select internal DAC0 reference via CMPSEL1 = ref_sel.dac0 and both-edge IRQ.
    block.write(acmphs.channelAddress(1) + acmphs.off.cmpsel1, 1, acmphs.ref_sel.dac0);
    block.setPlusMv(1, 2000);
    block.syncDac(&dac_unit);
    block.write(ctl(1), 1, output.mask.hcmpon | (3 << 3));
    try std.testing.expectEqual(@as(u32, output.cmpmon), block.read(mon(1), 1));

    // Raising DAC0 above 2000 mV (code 3500 -> ~2820 mV) flips CMPMON low and triggers event.
    dac_unit.write(dac.win_base + dac.off_dadr, 2, 3500);
    block.syncDac(&dac_unit);
    try std.testing.expectEqual(@as(u32, 0), block.read(mon(1), 1));
    const due = block.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(acmphs.eventFor(1), due.constSlice()[0]);
}

test "the input selects read back per channel" {
    var block = acmphs.Acmphs.init();
    const base = acmphs.channelAddress(4);
    block.write(base + acmphs.off.cmpsel0, 1, 0x05);
    block.write(base + acmphs.off.cmpsel1, 1, 0x0B);
    try std.testing.expectEqual(@as(u32, 0x05), block.read(base + acmphs.off.cmpsel0, 1));
    try std.testing.expectEqual(@as(u32, 0x0B), block.read(base + acmphs.off.cmpsel1, 1));
    try std.testing.expectEqual(@as(u32, 0), block.read(acmphs.channelAddress(5) + acmphs.off.cmpsel0, 1));
}

test "the interrupt registers are stored and read back" {
    var block = acmphs.Acmphs.init();
    const base = acmphs.channelAddress(0);
    block.write(base + acmphs.off.cpintctl, 1, 0x03);
    block.write(base + acmphs.off.cpmskctl, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x03), block.read(base + acmphs.off.cpintctl, 1));
    try std.testing.expectEqual(@as(u32, 0x01), block.read(base + acmphs.off.cpmskctl, 1));
}

test "an unnamed offset in the window is shadowed" {
    var block = acmphs.Acmphs.init();
    const base = acmphs.channelAddress(0);
    block.write(base + 0x20, 1, 0x77);
    try std.testing.expectEqual(@as(u32, 0x77), block.read(base + 0x20, 1));
}

test "a word read of CMPCTL puts it in the low byte" {
    var block = acmphs.Acmphs.init();
    block.write(ctl(0), 1, output.mask.hcmpon);
    try std.testing.expectEqual(@as(u32, output.mask.hcmpon), block.read(ctl(0), 4));
}

test "a read-modify-write of CMPCTL keeps the enable and adds the polarity" {
    var block = acmphs.Acmphs.init();
    block.write(ctl(0), 1, output.mask.hcmpon);
    const current: u8 = @truncate(block.read(ctl(0), 1));
    block.write(ctl(0), 1, current | output.mask.cinv);
    try std.testing.expect(block.channels[0].operating());
    try std.testing.expect(block.channels[0].inverted());
}

test "channels do not share state" {
    var block = acmphs.Acmphs.init();
    block.write(ctl(0), 1, output.mask.hcmpon);
    try std.testing.expect(block.channels[0].operating());
    try std.testing.expect(!block.channels[1].operating());
}

test "oversized access widths clamp to four bytes without shift overflow" {
    var block = acmphs.Acmphs.init();
    block.write(ctl(0), 7, output.mask.hcmpon);
    try std.testing.expectEqual(@as(u32, output.mask.hcmpon), block.read(ctl(0), 7));
}

test {
    _ = output;
}
