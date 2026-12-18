//! SSIE: the I2S serial sound interface, and the transmit FIFO that decides
//! when a sample written to it is actually on the wire.
//!
//! SSIE0 sits at 0x4025_D000 and SSIE1 0x100 above it (ra8_ssie_regs.h). A
//! driver brings a channel up by checking SSISR.IIRQ, programming SSICR and
//! SSIFCR, setting TEN, and then storing one sample per SSIFTDR write. There
//! is no audio clock and no I2S frame here: what a headless run can observe
//! is that handshake and the sample stream it produces, which is what the
//! `ssie_audio_loop` example is worth checking.
//!
//! Ported from board_periph_ssie.c on dev, with three things that model does
//! not do.
//!
//! THE TRANSMIT FIFO IS REAL, NOT A HOLE IN THE FLOOR. dev pins SSIFSR.TDE
//! set and drops every SSIFTDR store straight into a tally, so the register
//! never fills, never stalls, and never loses anything. Here it is a FIFO of
//! the part's own depth: TDE reads clear while it holds a sample, TDC reports
//! how many, and a store past the last stage is dropped and counted rather
//! than silently becoming a transmitted sample.
//!
//! A SAMPLE IS TRANSMITTED WHEN THE TRANSMITTER IS ON. dev counts every
//! SSIFTDR store whatever SSICR says, so an image whose TEN never took
//! reports a stream it never shifted out. Here a store with TEN clear stages
//! the sample, exactly as silicon fills the FIFO ahead of the enable, and
//! setting TEN drains what is staged; a run that never sets it reports the
//! samples as staged, which is the failure the tally was meant to catch.
//!
//! SSISR IS STATUS, NOT A SHADOW. dev stores a write to SSISR into the same
//! flat register array that its read path then ignores, so firmware can
//! neither set a flag nor clear one and cannot tell which happened. Here the
//! register is computed on read and a write to it changes nothing.
//!
//! THE FIFO ITSELF lives in src/chip/periph/ssie/fifo.zig: the part's 32 stages,
//! SSIFSR's TDC count, and the SSIFCR resets that empty it. That file carries
//! the register fields and what is deliberately left alone in them.
//!
//! SSIFTDR IS A DATA PORT, NOT A BAG OF ADDRESSABLE LANES. A sample is one
//! 32-bit register write, and the stage behind it moves whole. dev, and this
//! model until now, clocked a sample on ANY store landing anywhere in the
//! register and built it out of the lanes that store named, so a driver
//! pushing one sample in two halfword stores staged TWO samples, each
//! carrying half the word with the other half zero, and a byte store to the
//! three bytes above the register staged a sample made of a byte. Here an
//! access narrower than the register carries no sample: it is refused and
//! counted, and the FIFO keeps what it already had. SSICR, SSIFCR and the
//! shadow are untouched by this: their lanes really are the bits a narrow
//! store names, which is what step 5 of fw/real/ssie.c does to SSICR.
//!
//! SSIFCR.SSIRST IS A COMMAND, NOT A STORED BIT. Bit 16 of SSIFCR is the
//! module's own software reset, the one HUM Table 46.9 is named after, and
//! both dev and this model until now merged it into the shadow and did
//! nothing else with it. The driver leans on it twice: at bring-up, and on
//! every error recovery, where ra8_ssie_start_recovery pulses it and then
//! does nothing but clear the SSISR error flags by hand. So a channel that
//! underran kept its transmitter on and kept the samples staged behind it,
//! and the run shifted out a stream the part would have thrown away. Worse,
//! SSICR.TEN stayed set, so SSISR.IIRQ read low forever and ra8_ssie_start
//! answered k_ra8_err_busy at the idle check on every later attempt to
//! restart the channel. Here the rising edge empties the transmit FIFO and
//! takes REN and TEN down, leaving the mode bits above them alone, which is
//! what ra8_ssie.h states as the post-condition of that call. The rule and
//! its evidence live in src/chip/periph/ssie/reset.zig.
//!
//! NOT MODELLED, AND NOT GUESSED: SSIFSR's receive flags, and the write-0-to
//! -clear the header describes for RDF and TDE. TDE is computed from what the
//! FIFO is holding rather than latched, so a store to SSIFSR still changes
//! nothing; latching it would need the clear rule stated somewhere in one of
//! these trees, and it is not. The rest of the window is shadowed so a
//! read-modify-write survives, and never read. There is no receive source, so
//! SSIFRDR reads zero and RDC reads zero, as they do on dev.

const std = @import("std");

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
    pub const ren: u32 = 0x0000_0001;
    /// SSICR.TEN, the transmitter enable.
    pub const ten: u32 = 0x0000_0002;
    /// SSISR.IIRQ, the idle flag the driver waits on before enabling.
    pub const iirq: u32 = 0x0200_0000;
    /// SSIFSR.TDE, transmit FIFO empty.
    pub const tde: u32 = fifo.status.tde;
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

    pub fn transmitting(self: *const Channel) bool {
        return self.ssicr & field.ten != 0;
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
    }

    /// SSIRST. The channel comes back idle with nothing staged: the transmit
    /// FIFO is emptied, and REN and TEN go down while the mode bits above
    /// them ride through, which is what ra8_ssie.h states as the
    /// post-condition of the recovery call that does nothing else.
    fn softReset(self: *Channel) void {
        self.resets +%= 1;
        self.tx.flush();
        self.ssicr = soft_reset.control(self.ssicr);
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
            // Write-only port, and no receive source behind the other one.
            off_ssiftdr, off_ssifrdr => 0,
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
    const was = unit.transmitting();
    unit.ssicr = value;
    if (!was and unit.transmitting()) unit.drain();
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

test {
    _ = audio_tap;
    _ = fifo;
    _ = soft_reset;
}
