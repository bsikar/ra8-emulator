//! SSIE (I2S) serial sound interface: SSIE0 at 0x4025_D000, SSIE1 at +0x100.
//!
//! Transmit path uses a 32-stage FIFO (`fifo.zig`): SSIFSR.TDE clears while
//! non-empty, TDC reports occupancy, and overflow drops are counted. SSIFTDR
//! requires full 32-bit writes (narrow accesses are refused and counted).
//! Stores with SSICR.TEN = 0 stage samples until TEN rises.
//!
//! SSISR is computed read-only (writes ignored). SSIFCR.SSIRST rising edge
//! empties the TX FIFO and clears REN/TEN while preserving mode bits
//! (`reset.zig`). Receive flags/data (SSIFRDR/RDC = 0) and write-0-to-clear on
//! SSIFSR are not modelled.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

const audio_tap = @import("tap.zig");
pub const fifo = @import("fifo.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const soft_reset = @import("reset.zig");

/// The staging FIFO, reached as `ssie.stage` the way the other split blocks
/// in this tree re-export their halves.
pub const stage = fifo;

/// The SSIRST rule, reached as `ssie.reset` the same way.
pub const reset = soft_reset;

/// The shifted-out sample listener and SSICR's stream shape (RA8EMU-648).
pub const tap = audio_tap;

/// SSIE geometry. The Non-secure alias is folded onto this base by the bus.
pub const win_base: u32 = 0x4025_D000;
pub const channel_stride: u32 = 0x100;
pub const channel_count: usize = 2;
pub const win_span: u32 = channel_stride * @as(u32, channel_count);

/// SSIE ICU event IDs (HUM Table 14.5).
pub const event = struct {
    pub const ssi0_txi: u16 = 0x0B3;
    pub const ssi0_rxi: u16 = 0x0B4;
    pub const ssi0_int: u16 = 0x0B6;
    pub const ssi1_txi_rxi: u16 = 0x0B9;
    pub const ssi1_int: u16 = 0x0BA;
};

pub const Due = Bounded(u16, 6);

/// The registers this model interprets. Everything else in the window is
/// shadow.
pub const off_ssicr: u32 = 0x00;
const off_ssisr: u32 = 0x04;
const off_ssifcr: u32 = 0x10;
const off_ssifsr: u32 = 0x14;
pub const off_ssiftdr: u32 = 0x18;
const off_ssifrdr: u32 = 0x1C;

/// The fields dev's own masks name.
pub const field = struct {
    /// SSICR.REN, the receiver enable.
    const ren: u32 = 0x0000_0001;
    /// SSICR.TEN, the transmitter enable.
    pub const ten: u32 = 0x0000_0002;
    /// SSISR.IIRQ, the idle flag the driver waits on before enabling.
    const iirq: u32 = 0x0200_0000;
    /// SSIFSR.TDE, transmit FIFO empty.
    const tde: u32 = fifo.status.tde;
    /// SSICR.IIEN, idle interrupt enable.
    pub const iien: u32 = 0x0200_0000;
    /// SSIFCR.RIE and TIE, receive/transmit FIFO interrupt enables.
    pub const rie: u32 = 0x0000_0004;
    pub const tie: u32 = 0x0000_0008;
};

const pending_bit = struct {
    const txi: u8 = 1 << 0;
    const rxi: u8 = 1 << 1;
    const idle: u8 = 1 << 2;
};

/// Stages in the transmit FIFO, from the part's own header.
pub const tx_depth: usize = fifo.depth.stages;

/// Words of a channel's window this model shadows rather than interprets.
const shadow_words: usize = channel_stride / 4;

/// One SSIE channel: its control state, the samples queued behind it, and
/// what the run should be told about the stream it was given.
pub const Channel = struct {
    /// SSICR. Only REN and TEN are read; the rest rides along untouched.
    ssicr: u32 = 0,
    shadow: [shadow_words]u32 = @splat(0),
    /// Samples written while the transmitter was off, oldest first.
    tx: fifo.Stage = .{},
    /// Samples shifted out with TEN set.
    transmitted: u32 = 0,
    /// The last sample shifted out.
    last: u32 = 0,
    /// Stores to SSIFTDR that did not name the whole register.
    narrow_writes: u32 = 0,
    /// SSIRST pulses the channel took.
    resets: u32 = 0,
    /// Hears every sample shifted out (`--audio-out`).
    listener: ?audio_tap.Tap = null,
    /// Optional receive sample supplier read from SSIFRDR while REN is set.
    rx_source: ?audio_tap.RxSource = null,
    pending_events: u8 = 0,

    pub fn transmitting(self: *const Channel) bool {
        return self.ssicr & field.ten != 0;
    }

    pub fn receiving(self: *const Channel) bool {
        return self.ssicr & field.ren != 0;
    }

    fn receive(self: *Channel) u32 {
        if (!self.receiving()) return 0;
        const src = self.rx_source orelse return 0;
        return src.next();
    }

    /// IIRQ asserts while neither direction is enabled. The driver reads it
    /// before setting REN/TEN and refuses to start without it.
    pub fn idle(self: *const Channel) bool {
        return self.ssicr & (field.ren | field.ten) == 0;
    }

    pub fn quiet(self: *const Channel) bool {
        return self.ssicr == 0 and self.transmitted == 0 and
            self.narrow_writes == 0 and self.resets == 0 and self.tx.quiet();
    }

    /// Samples still waiting behind a transmitter that never came on.
    pub fn staged(self: *const Channel) usize {
        return self.tx.held;
    }

    /// Samples a full FIFO refused.
    pub fn dropped(self: *const Channel) u32 {
        return self.tx.overruns;
    }

    /// Samples a FIFO reset threw away before they were shifted out.
    pub fn discarded(self: *const Channel) u32 {
        return self.tx.discarded;
    }

    /// Stores to SSIFTDR too narrow to carry a sample.
    pub fn refused(self: *const Channel) u32 {
        return self.narrow_writes;
    }

    /// Software resets the channel was put through.
    pub fn resetCount(self: *const Channel) u32 {
        return self.resets;
    }

    /// A store to SSIFTDR. Only an access that names the whole register
    /// carries a sample: the register is 32 bits wide and the stage behind it
    /// takes a word, so a narrower store has part of one and staging it would
    /// put a sample on the stream that firmware never wrote. The refusal is
    /// about the register's own width and not about SSICR.DWL, which this
    /// model does not read: a short sample still sits in a 32-bit SSIFTDR.
    fn store(self: *Channel, lane: u32, width: u3, value: u32) void {
        if (lane != 0 or width < 4) {
            self.narrow_writes +%= 1;
            return;
        }
        self.push(value);
    }

    /// Take a sample. With the transmitter on it goes out; with it off the
    /// FIFO holds it, because staging ahead of the enable is how a driver
    /// starts a stream without a gap, and a full FIFO is an overrun rather
    /// than one more sample on the wire.
    fn push(self: *Channel, sample: u32) void {
        if (self.transmitting()) return self.shift(sample);
        _ = self.tx.push(sample);
    }

    fn shift(self: *Channel, sample: u32) void {
        self.last = sample;
        self.transmitted +%= 1;
        if (self.listener) |heard| heard.call(sample);
        if (self.shadow[off_ssifcr / 4] & field.tie != 0) self.pending_events |= pending_bit.txi;
    }

    /// Enabling the transmitter starts shifting whatever the FIFO already
    /// holds, oldest first.
    fn drain(self: *Channel) void {
        for (self.tx.pending()) |sample| {
            self.shift(sample);
        }
        self.tx.clear();
    }

    fn status(self: *const Channel) u32 {
        return if (self.idle()) field.iirq else 0;
    }

    /// SSIFSR: the empty flag a driver gates its first store on, and the
    /// count it does flow control with after that.
    fn fifoStatus(self: *const Channel) u32 {
        const empty: u32 = if (self.tx.empty()) field.tde else 0;
        return empty | fifo.transmitCount(self.tx.held);
    }

    /// A write to SSIFCR. A FIFO reset bit going up empties the FIFO it
    /// names, and SSIRST going up resets the channel; the word itself stays
    /// in the shadow either way, because the driver writes these bits back
    /// to zero itself and reads SSIFCR back in between.
    fn fifoControl(self: *Channel, before: u32, after: u32) void {
        if (fifo.asserted(before, after) & fifo.reset.transmit != 0) self.tx.flush();
        if (soft_reset.asserted(before, after)) self.softReset();
        const risen = after & ~before;
        if (risen & field.tie != 0 and self.tx.empty()) self.pending_events |= pending_bit.txi;
        if (risen & field.rie != 0 and self.receiving()) self.pending_events |= pending_bit.rxi;
    }

    /// SSIRST. The channel comes back idle with nothing staged: the transmit
    /// FIFO is emptied, and REN and TEN go down while the mode bits above
    /// them ride through, which is what ra8_hal/ssie.zig states as the
    /// post-condition of the recovery call that does nothing else.
    fn softReset(self: *Channel) void {
        self.resets +%= 1;
        self.tx.flush();
        self.ssicr = soft_reset.control(self.ssicr);
        if (self.ssicr & field.iien != 0) self.pending_events |= pending_bit.idle;
    }
};

pub const Ssie = struct {
    channels: [channel_count]Channel = @splat(Channel{}),

    pub fn init() Ssie {
        return .{};
    }

    pub fn quiet(self: *const Ssie) bool {
        for (&self.channels) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    pub fn read(self: *Ssie, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const index = offset / channel_stride;
        if (index >= channel_count) return 0;
        const unit = &self.channels[index];
        const inner = offset % channel_stride;
        const byte = inner % 4;
        return switch (inner & ~@as(u32, 3)) {
            off_ssicr => lanes.part(unit.ssicr, byte, width),
            off_ssisr => lanes.part(unit.status(), byte, width),
            off_ssifsr => lanes.part(unit.fifoStatus(), byte, width),
            // Write-only transmit port; receive port reads from optional rx_source.
            off_ssiftdr => 0,
            off_ssifrdr => lanes.part(unit.receive(), byte, width),
            else => lanes.part(unit.shadow[inner / 4], byte, width),
        };
    }

    pub fn write(self: *Ssie, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const index = offset / channel_stride;
        if (index >= channel_count) return;
        const unit = &self.channels[index];
        const inner = offset % channel_stride;
        const byte = inner % 4;
        switch (inner & ~@as(u32, 3)) {
            off_ssicr => control(unit, lanes.merge(unit.ssicr, byte, width, value)),
            off_ssifcr => {
                const word = inner / 4;
                const before = unit.shadow[word];
                unit.shadow[word] = lanes.merge(before, byte, width, value);
                unit.fifoControl(before, unit.shadow[word]);
            },
            off_ssiftdr => unit.store(byte, width, value),
            // Status, and a status register does not take a store.
            off_ssisr, off_ssifsr => {},
            else => {
                const word = inner / 4;
                unit.shadow[word] = lanes.merge(unit.shadow[word], byte, width, value);
            },
        }
    }

    pub fn dueEvents(self: *Ssie) Due {
        var due = Due{};
        const m0 = self.channels[0].pending_events;
        self.channels[0].pending_events = 0;
        if (m0 & pending_bit.txi != 0) due.appendAssumeCapacity(event.ssi0_txi);
        if (m0 & pending_bit.rxi != 0) due.appendAssumeCapacity(event.ssi0_rxi);
        if (m0 & pending_bit.idle != 0) due.appendAssumeCapacity(event.ssi0_int);
        const m1 = self.channels[1].pending_events;
        self.channels[1].pending_events = 0;
        if (m1 & (pending_bit.txi | pending_bit.rxi) != 0) due.appendAssumeCapacity(event.ssi1_txi_rxi);
        if (m1 & pending_bit.idle != 0) due.appendAssumeCapacity(event.ssi1_int);
        return due;
    }

    pub fn block(self: *Ssie) periph.Block {
        return .{
            .name = "SSIE",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// Take a new SSICR. The transmitter coming on is the edge that matters:
/// everything staged behind it starts moving.
fn control(unit: *Channel, value: u32) void {
    const was_tx = unit.transmitting();
    const was_rx = unit.receiving();
    const was_idle_irq = unit.idle() and (unit.ssicr & field.iien != 0);
    unit.ssicr = value;
    const fcr = unit.shadow[off_ssifcr / 4];
    if (!was_tx and unit.transmitting()) {
        unit.drain();
        if (fcr & field.tie != 0 and unit.tx.empty()) unit.pending_events |= pending_bit.txi;
    }
    if (!was_rx and unit.receiving() and fcr & field.rie != 0) unit.pending_events |= pending_bit.rxi;
    if (!was_idle_irq and unit.idle() and (unit.ssicr & field.iien != 0)) {
        unit.pending_events |= pending_bit.idle;
    }
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Ssie = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Ssie = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The base address of one channel, so a test or a later slice does not do
/// the arithmetic itself.
pub fn channelAddress(index: usize) u32 {
    return win_base + @as(u32, @intCast(index)) * channel_stride;
}

const ssie = @This();

const ch0 = ssie.channelAddress(0);

const ch1 = ssie.channelAddress(1);

fn test_unit() ssie.Ssie {
    return ssie.Ssie.init();
}

/// Start the transmitter the way a driver does: read SSISR for the idle
/// flag, then set TEN.
fn startTx(block: *ssie.Ssie, base: u32) !void {
    try std.testing.expect(block.read(base + ssie.off_ssisr, 4) & ssie.field.iirq != 0);
    block.write(base + ssie.off_ssicr, 4, ssie.field.ten);
}

test "a fresh channel is idle, empty and quiet" {
    var block = test_unit();
    try std.testing.expectEqual(ssie.field.iirq, block.read(ch0 + ssie.off_ssisr, 4));
    try std.testing.expectEqual(ssie.field.tde, block.read(ch0 + ssie.off_ssifsr, 4));
    try std.testing.expect(block.quiet());
}

test "IIRQ drops once either direction is enabled, and comes back" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ren);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssisr, 4));
    block.write(ch0 + ssie.off_ssicr, 4, 0);
    try std.testing.expectEqual(ssie.field.iirq, block.read(ch0 + ssie.off_ssisr, 4));
}

test "a sample written with TEN set is transmitted" {
    var block = test_unit();
    try startTx(&block, ch0);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), block.channels[0].last);
    try std.testing.expectEqual(@as(usize, 0), block.channels[0].staged());
}

test "a sample written with TEN clear is staged, not transmitted" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x0AAA);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(usize, 1), block.channels[0].staged());
}

test "TDE reads clear while the FIFO holds a sample" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssiftdr, 4, 1);
    const held = block.read(ch0 + ssie.off_ssifsr, 4);
    try std.testing.expectEqual(@as(u32, 0), held & ssie.field.tde);
    try startTx(&block, ch0);
    try std.testing.expectEqual(ssie.field.tde, block.read(ch0 + ssie.off_ssifsr, 4));
}

test "SSIFSR reports how many stages the FIFO is holding" {
    var block = test_unit();
    const tdc = ssie.stage.status.tdc_mask;
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssifsr, 4) & tdc);
    for (0..5) |i| {
        block.write(ch0 + ssie.off_ssiftdr, 4, @intCast(i));
    }
    try std.testing.expectEqual(
        ssie.stage.transmitCount(5),
        block.read(ch0 + ssie.off_ssifsr, 4) & tdc,
    );
}

test "a full FIFO reports the depth, so a driver stops writing" {
    var block = test_unit();
    for (0..ssie.tx_depth + 4) |i| {
        block.write(ch0 + ssie.off_ssiftdr, 4, @intCast(i));
    }
    try std.testing.expectEqual(
        ssie.stage.transmitCount(ssie.tx_depth),
        block.read(ch0 + ssie.off_ssifsr, 4) & ssie.stage.status.tdc_mask,
    );
}

test "a TFRST pulse empties the transmit FIFO" {
    var block = test_unit();
    for (0..3) |i| {
        block.write(ch0 + ssie.off_ssiftdr, 4, @intCast(i));
    }
    try std.testing.expectEqual(@as(usize, 3), block.channels[0].staged());
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.stage.reset.both);
    try std.testing.expectEqual(@as(usize, 0), block.channels[0].staged());
    try std.testing.expectEqual(@as(u32, 3), block.channels[0].discarded());
    try std.testing.expectEqual(ssie.field.tde, block.read(ch0 + ssie.off_ssifsr, 4));
}

test "SSIFCR still reads back what was written, reset bits included" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssifcr, 4, 0x0000_0033);
    try std.testing.expectEqual(@as(u32, 0x0000_0033), block.read(ch0 + ssie.off_ssifcr, 4));
}

test "a reset bit left set does not re-empty the FIFO on a later store" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.stage.reset.both);
    for (0..2) |i| {
        block.write(ch0 + ssie.off_ssiftdr, 4, @intCast(i));
    }
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.stage.reset.both | 0x40);
    try std.testing.expectEqual(@as(usize, 2), block.channels[0].staged());
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].discarded());
}

test "a receive FIFO reset alone leaves the transmit stages alone" {
    var block = test_unit();
    for (0..2) |i| {
        block.write(ch0 + ssie.off_ssiftdr, 4, @intCast(i));
    }
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.stage.reset.receive);
    try std.testing.expectEqual(@as(usize, 2), block.channels[0].staged());
}

test "setting TEN drains what is staged, oldest first" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x11);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x22);
    try startTx(&block, ch0);
    try std.testing.expectEqual(@as(u32, 2), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 0x22), block.channels[0].last);
    try std.testing.expectEqual(@as(usize, 0), block.channels[0].staged());
}

test "a store past the last stage is dropped, not transmitted" {
    var block = test_unit();
    for (0..ssie.tx_depth + 3) |i| {
        block.write(ch0 + ssie.off_ssiftdr, 4, @intCast(i));
    }
    try std.testing.expectEqual(ssie.tx_depth, block.channels[0].staged());
    try std.testing.expectEqual(@as(u32, 3), block.channels[0].dropped());
    try startTx(&block, ch0);
    try std.testing.expectEqual(@as(u32, ssie.tx_depth), block.channels[0].transmitted);
}

test "a byte store to TEN leaves the rest of SSICR where it was" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssicr, 4, 0x5A5A_5A00);
    block.write(ch0 + ssie.off_ssicr, 1, ssie.field.ten);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5A02), block.read(ch0 + ssie.off_ssicr, 4));
    try std.testing.expect(block.channels[0].transmitting());
}

test "a store to SSISR changes nothing a read can see" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssisr, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(ssie.field.iirq, block.read(ch0 + ssie.off_ssisr, 4));
    try startTx(&block, ch0);
    block.write(ch0 + ssie.off_ssisr, 4, ssie.field.iirq);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssisr, 4));
}

test "an unmodelled register reads back what was written to it" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssifcr, 4, 0x0000_0033);
    try std.testing.expectEqual(@as(u32, 0x0000_0033), block.read(ch0 + ssie.off_ssifcr, 4));
    block.write(ch0 + ssie.off_ssifcr, 1, 0x44);
    try std.testing.expectEqual(@as(u32, 0x0000_0044), block.read(ch0 + ssie.off_ssifcr, 4));
}

test "the receive port has no source behind it" {
    var block = test_unit();
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssifrdr, 4));
}

test "the channels are separate" {
    var block = test_unit();
    try startTx(&block, ch1);
    block.write(ch1 + ssie.off_ssiftdr, 4, 0x77);
    try std.testing.expectEqual(@as(u32, 1), block.channels[1].transmitted);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].transmitted);
    try std.testing.expect(block.channels[0].quiet());
    try std.testing.expect(!block.quiet());
}

test "a channel outside the window is not decoded" {
    var block = test_unit();
    block.write(ssie.win_base + ssie.win_span, 4, 0xFFFF);
    try std.testing.expect(block.quiet());
}

test "a halfword store to SSIFTDR stages nothing" {
    var block = test_unit();
    try startTx(&block, ch0);
    block.write(ch0 + ssie.off_ssiftdr, 2, 0x5678);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].last);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].refused());
}

test "one sample pushed in two halfword stores becomes no samples" {
    var block = test_unit();
    try startTx(&block, ch0);
    block.write(ch0 + ssie.off_ssiftdr, 2, 0x5678);
    block.write(ch0 + ssie.off_ssiftdr + 2, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 2), block.channels[0].refused());
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), block.channels[0].last);
}

test "a byte store above the register carries no sample either" {
    var block = test_unit();
    try startTx(&block, ch0);
    block.write(ch0 + ssie.off_ssiftdr + 3, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].refused());
}

test "a refused store leaves the staged FIFO exactly as it was" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x0000_1111);
    block.write(ch0 + ssie.off_ssiftdr, 1, 0x22);
    try std.testing.expectEqual(@as(usize, 1), block.channels[0].staged());
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].refused());
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssifsr, 4) & ssie.field.tde);
    try startTx(&block, ch0);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 0x0000_1111), block.channels[0].last);
}

test "a narrow store to SSICR is still folded into the lanes it names" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssicr, 4, 0x5A5A_5A00);
    block.write(ch0 + ssie.off_ssicr, 1, ssie.field.ten);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5A02), block.read(ch0 + ssie.off_ssicr, 4));
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].refused());
}

test "a refused store alone is enough to report the channel" {
    var block = test_unit();
    try std.testing.expect(block.channels[0].quiet());
    block.write(ch0 + ssie.off_ssiftdr, 2, 0x99);
    try std.testing.expect(!block.channels[0].quiet());
    try std.testing.expect(!block.quiet());
}

test "SSIRST empties the transmit FIFO and takes the enables down" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ten | 0x0000_0040);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0xAAAA_AAAA);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].transmitted);
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst);
    // The mode bit above the enables rides through; REN and TEN do not.
    try std.testing.expectEqual(@as(u32, 0x0000_0040), block.channels[0].ssicr);
    try std.testing.expect(!block.channels[0].transmitting());
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].resetCount());
}

test "a reset throws away what was staged behind a transmitter that never came on" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x1111_1111);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x2222_2222);
    try std.testing.expectEqual(@as(usize, 2), block.channels[0].staged());
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst);
    try std.testing.expectEqual(@as(usize, 0), block.channels[0].staged());
    try std.testing.expectEqual(@as(u32, 2), block.channels[0].discarded());
    // Nothing left to drain, so enabling the transmitter shifts nothing out.
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ten);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].transmitted);
}

test "IIRQ comes back after a reset, so the driver's idle check passes" {
    var block = test_unit();
    try startTx(&block, ch0);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssisr, 4));
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst);
    try std.testing.expectEqual(ssie.field.iirq, block.read(ch0 + ssie.off_ssisr, 4));
}

test "SSIRST reads back what firmware wrote and only resets on the rising edge" {
    var block = test_unit();
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst);
    try std.testing.expectEqual(ssie.reset.mask.ssirst, block.read(ch0 + ssie.off_ssifcr, 4));
    // The bit is held, so another SSIFCR field arriving on top of it is not a
    // second reset.
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst | 0x0000_000C);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].resetCount());
    block.write(ch0 + ssie.off_ssifcr, 4, 0);
    block.write(ch0 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst);
    try std.testing.expectEqual(@as(u32, 2), block.channels[0].resetCount());
}

test "a reset on one channel leaves the other running" {
    var block = test_unit();
    try startTx(&block, ch0);
    try startTx(&block, ch1);
    block.write(ch1 + ssie.off_ssifcr, 4, ssie.reset.mask.ssirst);
    try std.testing.expect(block.channels[0].transmitting());
    try std.testing.expect(!block.channels[1].transmitting());
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].resetCount());
}

test "a halfword store to the top of SSIFCR carries SSIRST" {
    var block = test_unit();
    try startTx(&block, ch0);
    // SSIRST is bit 16, so it rides in the upper halfword at +2.
    block.write(ch0 + ssie.off_ssifcr + 2, 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].resetCount());
    try std.testing.expect(!block.channels[0].transmitting());
}

test "an attached rx_source supplies SSIFRDR words only while REN is enabled" {
    const FakeRx = struct {
        seq: u32 = 0x1000_0001,
        fn next(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const out = self.seq;
            self.seq +%= 1;
            return out;
        }
    };
    var rx: FakeRx = .{};
    var block = test_unit();
    block.channels[0].rx_source = .{ .context = &rx, .nextFn = FakeRx.next };
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + ssie.off_ssifrdr, 4));
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ren);
    try std.testing.expectEqual(@as(u32, 0x1000_0001), block.read(ch0 + ssie.off_ssifrdr, 4));
    try std.testing.expectEqual(@as(u32, 0x1000_0002), block.read(ch0 + ssie.off_ssifrdr, 4));
}

test {
    _ = audio_tap;
    _ = fifo;
    _ = soft_reset;
}
