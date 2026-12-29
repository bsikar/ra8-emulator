//! GPT: 14-channel 32-bit PWM timer bank at 0x4032_2000.
//!
//!   GTSTR (+0x04)  software start (channel bitmask)
//!   GTSTP (+0x08)  software stop (channel bitmask)
//!   GTCLR (+0x0C)  software clear (channel bitmask)
//!   GTCR  (+0x2C)  CST bit 0 gates count; TPCS/MD select divider and mode
//!   GTST  (+0x3C)  status; TCFPO bit 6 overflow (write-0-to-clear)
//!   GTCNT (+0x48)  counter
//!   GTPR  (+0x64)  period (0 wraps at 0xFFFF)
//!
//! Arithmetic uses wide sums so GTPR = 0xFFFF_FFFF still overflows, and reduces
//! modulo period so GTCNT never exceeds GTPR. Uninterpreted registers are
//! shadowed per channel with byte-lane merging. Sub-modules handle divider
//! (`clock.zig`), compare match (`compare.zig`), mode (`mode.zig`), buffered
//! reload (`buffer.zig`), and GTWP write protection (`lock.zig`).
//!
//! Only channel 0 overflow raises an IRQ (one event per advance chunk);
//! GTINTAD masking is not modelled.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

const buf = @import("buffer.zig");

pub const buffer = buf;
const ch = @import("channel.zig");

pub const channel = ch;
const clk = @import("clock.zig");
pub const compare = @import("compare.zig");
const lk = @import("lock.zig");
const md = @import("mode.zig");
const prd = @import("period.zig");
const win = @import("window.zig");

pub const period = prd;
pub const sync = @import("sync.zig");

/// The PWM output delay generator: pdg.zig.
pub const ops = @import("ops.zig");
pub const pdg = @import("pdg.zig");
const periph = @import("../registry.zig");
pub const poeg_link = @import("poeg_link.zig");
const poeg_mod = @import("../poeg.zig");
pub const sched = @import("sched.zig");

/// The compare pair, reached as `gpt.match` the way the other split blocks in
/// this tree re-export their halves.
pub const match = compare;

/// The count source, reached as `gpt.clock` the same way.
pub const clock = clk;

/// The counter mode, reached as `gpt.mode`.
pub const mode = md;

/// The compare buffers, reached as `gpt.buffers`.
pub const buffers = buf;

/// The write protection, reached as `gpt.protection`.
pub const protection = lk;

/// The channel window's addressing, reached as `gpt.window`.
pub const window = win;

/// One channel, reached as `gpt.Channel` the way it was when it lived here.
pub const Channel = ch.Channel;

/// GPT geometry (ra8_hal/regs/gpt.zig).
pub const win_base: u32 = 0x4032_2000;
pub const stride: u32 = ch.stride;
pub const channels: usize = 14;
pub const win_span: u32 = stride * @as(u32, channels);

/// Where each register this model interprets sits in a channel, re-exported
/// from the window so callers reach it as `gpt.off` the way they always did.
pub const off = win.off;

/// GTPR and its buffer GTPBR live in src/chip/periph/gpt/period.zig.
pub const periods = prd;

/// GTCR's count-start bit and GTST's status bits, re-exported from the
/// channel that interprets them.
pub const control = ch.control;
pub const status = ch.status;

/// GPT per-channel ELC/ICU event IDs (RA8D2 HUM Table 14.5; GPT0 OVF keeps 0x0C1).
pub const event = struct {
    pub const gpt0_overflow: u16 = 0x0C1;
    const hum_base: u16 = 0x181;
    const hum_stride: u16 = 9;

    pub fn compareA(index: usize) u16 {
        return hum_base + @as(u16, @intCast(index)) * hum_stride;
    }

    pub fn compareB(index: usize) u16 {
        return hum_base + @as(u16, @intCast(index)) * hum_stride + 1;
    }

    pub fn overflow(index: usize) u16 {
        if (index == 0) return gpt0_overflow;
        return hum_base + @as(u16, @intCast(index)) * hum_stride + 6;
    }

    pub fn underflow(index: usize) u16 {
        return hum_base + @as(u16, @intCast(index)) * hum_stride + 7;
    }
};

pub const step_per_tick: u32 = ch.step_per_tick;
pub const default_period: u32 = ch.default_period;

/// Up to 4 events (OVF, UDF, CCMPA, CCMPB) per channel per boundary.
pub const Due = Bounded(u16, channels * 4);

pub const Gpt = struct {
    channels: [channels]Channel = @splat(.{}),
    /// Kept for snapshot layout compatibility; per-channel flags live on each channel.
    pending: bool = false,
    /// What the bank's three action registers did. See sync.zig.
    sync: sync.Sync = .{},
    /// Attached POEG unit for live output-disable status (skipped by snapshots).
    poeg: ?*const poeg_mod.Poeg = null,

    pub fn init() Gpt {
        return .{};
    }

    pub fn attachPoeg(self: *Gpt, unit: *const poeg_mod.Poeg) void {
        self.poeg = unit;
    }

    pub fn poegDisabledMask(self: *const Gpt) u4 {
        return if (self.poeg) |unit| unit.disabledMask() else 0;
    }

    pub fn outputState(self: *const Gpt, index: usize) poeg_link.OutputState {
        if (index >= channels) return .{};
        return poeg_link.evaluate(&self.channels[index].shadow, self.poegDisabledMask());
    }

    /// Dispatch an ELC GPT event (`0..7` = `ELC_GPTA..ELC_GPTH`) to all channels.
    pub fn triggerElc(self: *Gpt, elc_slot: u3) u32 {
        var acted: u32 = 0;
        for (&self.channels) |*chan| {
            if (poeg_link.applyElc(chan, elc_slot)) acted += 1;
        }
        return acted;
    }

    pub fn tick(self: *Gpt) void {
        for (&self.channels) |*chan| {
            _ = chan.tick();
        }
    }

    pub fn dueEvents(self: *Gpt) Due {
        var due = Due{};
        self.pending = false;
        for (&self.channels, 0..) |*chan, index| {
            const flags = chan.pending_events;
            if (flags == 0) continue;
            chan.pending_events = 0;
            if (flags & ch.pending_bit.ovf != 0) due.appendAssumeCapacity(event.overflow(index));
            if (flags & ch.pending_bit.udf != 0) due.appendAssumeCapacity(event.underflow(index));
            if (flags & ch.pending_bit.cmpa != 0) due.appendAssumeCapacity(event.compareA(index));
            if (flags & ch.pending_bit.cmpb != 0) due.appendAssumeCapacity(event.compareB(index));
        }
        return due;
    }

    pub fn quiet(self: *const Gpt) bool {
        if (!self.sync.quiet()) return false;
        for (self.channels) |chan| {
            if (!chan.quiet()) return false;
        }
        return true;
    }

    pub fn read(self: *Gpt, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const chan_index = offset / stride;
        const chan = &self.channels[chan_index];
        const local = offset % stride;
        if (local == off.gtcnt) chan.sampleRead();
        var value: u32 = 0;
        var index: u32 = 0;
        while (index < width and local + index < stride) : (index += 1) {
            const at = local + index;
            var byte = chan.readByte(at);
            if (at == off.gtst + 3 and self.outputState(chan_index).group_disabled) {
                byte |= @truncate(poeg_link.field.gtst_odf >> 24);
            }
            const shift: u5 = @intCast(index * 8);
            value |= @as(u32, byte) << shift;
        }
        return value;
    }

    pub fn write(self: *Gpt, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const chan = &self.channels[offset / stride];
        const local = offset % stride;
        // GTWP takes the whole access at once, so the key is judged on the
        // word the store leaves behind rather than on a byte of it.
        if (local < lk.off.gtwp + 4) {
            chan.guard.store(local - lk.off.gtwp, width, value);
            return;
        }
        // One store, one refusal: the protection turns the access away, not
        // each of its byte lanes.
        if (!chan.guard.admits(local, win.protected(local))) return;
        // The bits are chan-indexed, so the access acts on the channels it
        // names rather than on the window it came through.
        if (sync.which(local)) |action| {
            const bits = sync.carried(local - sync.base(action), width, value);
            sync.dispatch(&self.sync, action, bits, offset / stride, &self.channels);
            return;
        }
        var index: u32 = 0;
        while (index < width and local + index < stride) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            chan.writeByte(local + index, @truncate(value >> shift));
        }
    }

    pub fn block(self: *Gpt) periph.Block {
        return .{
            .name = "GPT",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// RA8E1 implements `GPT32` channels `0..5` and `GPT16` channels `10..13`
    /// (`R01UH1129EJ0110` section 21.1); channels `6..9` do not exist.
    pub fn blocksRa8e1(self: *Gpt) [2]periph.Block {
        return .{
            .{
                .name = "GPT 0..5",
                .base = win_base,
                .size = 6 * stride,
                .context = self,
                .readFn = readThunk,
                .writeFn = writeThunk,
            },
            .{
                .name = "GPT 10..13",
                .base = win_base + 10 * stride,
                .size = 4 * stride,
                .context = self,
                .readFn = readThunk,
                .writeFn = writeThunk,
            },
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Gpt = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Gpt = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const gpt = @This();

const ch0 = gpt.win_base;

const ch1 = gpt.win_base + gpt.stride;

fn started(unit: *gpt.Gpt, base: u32, t_period: u32) void {
    unit.write(base + gpt.off.gtpr, 4, t_period);
    // CSTRTn is channel-indexed, so starting this channel means naming its
    // own bit, whichever window the store goes through.
    const index = (base - gpt.win_base) / gpt.stride;
    unit.write(base + gpt.off.gtstr, 4, @as(u32, 1) << @intCast(index));
}

test "a reset channel is stopped, empty and silent" {
    var unit = gpt.Gpt.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + gpt.off.gtcnt, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + gpt.off.gtcr, 4));
    try std.testing.expect(unit.quiet());
}

test "GTSTR starts the count and GTSTP stops it" {
    var unit = gpt.Gpt.init();
    started(&unit, ch0, 0xFFFF);
    try std.testing.expect(unit.read(ch0 + gpt.off.gtcr, 4) & gpt.control.cst != 0);
    unit.write(ch0 + gpt.off.gtstp, 4, 1);
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + gpt.off.gtcr, 4) & gpt.control.cst);
}

test "GTCLR clears the count without stopping it" {
    var unit = gpt.Gpt.init();
    started(&unit, ch0, 0xFFFF);
    unit.tick();
    unit.write(ch0 + gpt.off.gtclr, 4, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.read(ch0 + gpt.off.gtcnt, 4));
    try std.testing.expect(unit.channels[0].running());
}

test "a wrap past the period latches TCFPO and raises the GPT0 event" {
    var unit = gpt.Gpt.init();
    started(&unit, ch0, 0x8000);
    // Two boundaries: one step of 0x4001 is still inside an 0x8000 period.
    unit.tick();
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].overflows);
    try std.testing.expect(unit.read(ch0 + gpt.off.gtst, 4) & gpt.status.tcfpo != 0);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(gpt.event.gpt0_overflow, due.get(0));
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "several wraps in one boundary are one interrupt" {
    var unit = gpt.Gpt.init();
    started(&unit, ch0, 0x0100);
    unit.tick();
    try std.testing.expect(unit.channels[0].overflows > 1);
    try std.testing.expectEqual(@as(usize, 1), unit.dueEvents().len);
}

test "channels beyond zero raise their per-channel overflow and compare-match events" {
    var unit = gpt.Gpt.init();
    unit.write(ch1 + gpt.compare.off.gtccra, 4, 0x2000);
    unit.write(ch1 + gpt.compare.off.gtccrb, 4, 0x6000);
    started(&unit, ch1, 0x8000);
    unit.tick();
    const first = unit.dueEvents();
    try std.testing.expectEqualSlices(u16, &.{gpt.event.compareA(1)}, first.constSlice());
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.channels[1].overflows);
    const second = unit.dueEvents();
    try std.testing.expectEqualSlices(u16, &.{ gpt.event.overflow(1), gpt.event.compareB(1) }, second.constSlice());
}

test "a byte store one in from GTSTR names the upper channels" {
    var unit = gpt.Gpt.init();
    unit.write(ch0 + gpt.off.gtstr + 1, 1, 0xFF);
    // Lane 1 carries bits 8..15, so channel 0 is untouched and 8..13 start.
    try std.testing.expect(!unit.channels[0].running());
    try std.testing.expect(unit.channels[8].running());
    try std.testing.expect(unit.channels[13].running());
    try std.testing.expectEqual(@as(u32, 6), unit.sync.acted);
    // Bits 14 and 15 name channels this bank does not carry.
    try std.testing.expectEqual(@as(u32, 2), unit.sync.absent);
}

test "one store starts three channels on the same edge" {
    var unit = gpt.Gpt.init();
    // What ra8_gpt_three_phase_open does: one masked GTSTR store through the
    // U channel's window for U, V and W.
    unit.write(ch0 + gpt.off.gtstr, 4, 0b111);
    try std.testing.expect(unit.channels[0].running());
    try std.testing.expect(unit.channels[1].running());
    try std.testing.expect(unit.channels[2].running());
    try std.testing.expectEqual(@as(u32, 1), unit.sync.together);
    // And the close path stops the same three with one GTSTP store.
    unit.write(ch0 + gpt.off.gtstp, 4, 0b111);
    try std.testing.expect(!unit.channels[0].running());
    try std.testing.expect(!unit.channels[1].running());
    try std.testing.expect(!unit.channels[2].running());
    try std.testing.expectEqual(@as(u32, 2), unit.sync.together);
}

test "a block answers on its own window and nowhere else" {
    var unit = gpt.Gpt.init();
    const block = unit.block();
    try std.testing.expect(block.covers(gpt.win_base));
    try std.testing.expect(block.covers(gpt.win_base + gpt.win_span - 1));
    try std.testing.expect(!block.covers(gpt.win_base + gpt.win_span));
}

test {
    _ = buf;
    _ = ch;
    _ = clk;
    _ = compare;
    _ = lk;
    _ = md;
    _ = ops;
    _ = pdg;
    _ = poeg_link;
    _ = prd;
    _ = sched;
    _ = sync;
    _ = win;
}

test "attached POEG disables matching GPT channels and sets live GTST.ODF" {
    var shutoff = poeg_mod.Poeg.init();
    var unit = gpt.Gpt.init();
    unit.attachPoeg(&shutoff);
    // Channel 0 -> POEG group 0 (OADF = Hi-Z); channel 1 -> POEG group 2 (OADF = low).
    unit.write(ch0 + poeg_link.off.gtior, 4, @as(u32, 1) << poeg_link.field.oadf_shift);
    unit.write(ch1 + poeg_link.off.gtior, 4, @as(u32, 2) << poeg_link.field.oadf_shift);
    unit.write(ch1 + poeg_link.off.gtintad, 4, @as(u32, 2) << poeg_link.field.grp_shift);

    try std.testing.expect(!unit.outputState(0).outputDisabled());
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch0 + gpt.off.gtst, 4) & poeg_link.field.gtst_odf);

    shutoff.write(poeg_mod.groupAddress(0), 4, poeg_mod.field.ssf);
    try std.testing.expect(unit.outputState(0).outputDisabled());
    try std.testing.expectEqual(poeg_link.DisableMode.hi_z, unit.outputState(0).disable_mode_a);
    try std.testing.expect(!unit.outputState(1).outputDisabled());
    try std.testing.expect((unit.read(ch0 + gpt.off.gtst, 4) & poeg_link.field.gtst_odf) != 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(ch1 + gpt.off.gtst, 4) & poeg_link.field.gtst_odf);
}
