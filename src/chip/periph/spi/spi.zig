//! SPI_B controller: SPI0 at 0x4035_C000, SPI1 at 0x4035_C100.
//!
//! SPDR transfers require SPCR.SPE = 1; disabled stores are refused and counted.
//! Reads consume the received frame (clearing SPRF/SPDRF; empty reads are
//! refused and counted). Completing a frame raises CENDF (cleared via SPSRC).
//! Narrow writes merge byte lanes.
//!
//! `frame.zig` applies SPCMD0.SPB width and LSBF bit order and rejects partial
//! SPDR accesses. Loopback ties take priority over an attached wire device
//! (one device per channel, MSB-first). `enable_lock.zig` drops SPCR2 writes
//! while SPCR.SPE = 1; SPCMD0 remains writable.
//!
//! Bit-rate dividers (SPBR/BRDV), chip select (SPSSR), and framing/overrun/
//! parity errors are not modelled.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

pub const enable_lock = @import("enable_lock.zig");
const frames = @import("frame.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

/// The byte-lane arithmetic every register window here shares.
const part = lanes.part;
const merge = lanes.merge;

/// The width and bit order of a frame, read out of SPCMD0.
pub const frame = frames;

/// SPI_B geometry. The Non-secure alias is folded onto this base by the bus.
pub const win_base: u32 = 0x4035_C000;
pub const channel_stride: u32 = 0x100;
pub const channel_count: usize = 2;
pub const win_span: u32 = channel_stride * @as(u32, channel_count);

/// The registers this model interprets. Everything else in the window is
/// shadow.
const off_spdr: u32 = 0x00;
const off_spcr: u32 = 0x08;
const off_spcr2: u32 = 0x0C;
const off_spsr: u32 = 0x50;
const off_spsrc: u32 = 0x68;

/// The fields dev's own masks name.
/// SPI_B per-channel ICU events (HUM Table 14.5: SPI0 = 0x318, stride 5).
pub const event = struct {
    pub const base: u16 = 0x318;
    pub const stride: u16 = 5;

    pub fn rxi(ch: usize) u16 {
        return base + @as(u16, @intCast(ch)) * stride;
    }
    pub fn txi(ch: usize) u16 {
        return base + @as(u16, @intCast(ch)) * stride + 1;
    }
    pub fn idle(ch: usize) u16 {
        return base + @as(u16, @intCast(ch)) * stride + 2;
    }
    pub fn tei(ch: usize) u16 {
        return base + @as(u16, @intCast(ch)) * stride + 4;
    }
};

pub const Due = Bounded(u16, channel_count * 4);

const ev_bit = struct {
    const rxi: u8 = 1 << 0;
    const txi: u8 = 1 << 1;
    const idle: u8 = 1 << 2;
    const tei: u8 = 1 << 3;
};

pub const field = struct {
    /// SPCR.SPE, the function enable that starts the channel.
    const spe: u32 = 0x0000_0001;
    /// SPCR interrupt enables (HUM Ch 31.2 / ra8_hal/regs/spi.zig).
    pub const sprie: u32 = 0x0002_0000;
    pub const spiie: u32 = 0x0004_0000;
    pub const sptie: u32 = 0x0010_0000;
    pub const cendie: u32 = 0x0020_0000;
    /// SPCR2.SPLP, the inverting internal tie (rx = ~tx).
    const splp: u32 = 0x0001_0000;
    /// SPCR2.SPLP2, the non-inverting internal tie (rx = tx).
    const splp2: u32 = 0x0002_0000;
    /// SPSR.SPDRF, receive data ready.
    const spdrf: u32 = 0x0080_0000;
    /// SPSR.SPTEF, transmit buffer empty.
    const sptef: u32 = 0x2000_0000;
    /// SPSR.CENDF, communication end.
    const cendf: u32 = 0x4000_0000;
    /// SPSR.SPRF, receive buffer full.
    const sprf: u32 = 0x8000_0000;
};

/// Something on the other end of the line: one frame out, one frame back.
/// The SD card is the first of them; a display controller is the other one
/// dev drives this way.
pub const Device = struct {
    context: *anyopaque,
    exchangeFn: *const fn (*anyopaque, u8) u8,

    pub fn exchange(self: Device, byte: u8) u8 {
        return self.exchangeFn(self.context, byte);
    }
};

/// Words of a channel's window this model shadows rather than interprets.
const shadow_words: usize = channel_stride / 4;

/// One SPI_B channel: its control state, the frame waiting in the receive
/// holding register, and what the run should be told about the traffic it
/// was given.
pub const Channel = struct {
    /// SPCR. Only SPE is read; the rest rides along untouched.
    spcr: u32 = 0,
    /// SPCR2. Only the two loopback bits are read.
    spcr2: u32 = 0,
    shadow: [shadow_words]u32 = @splat(0),
    /// The receive holding register, and whether anything is in it.
    rx: u32 = 0,
    rx_full: bool = false,
    /// Flags SPSRC owns: CENDF once a frame ended, and the two receive bits
    /// while the holding register is loaded.
    ended: bool = false,
    pending_events: u8 = 0,
    /// Frames clocked out with SPE set.
    frames: u32 = 0,
    /// The last frame clocked out.
    last: u32 = 0,
    /// SPDR stores made with SPE clear: nothing left the channel.
    refused: u32 = 0,
    /// SPDR reads made with the holding register empty.
    starved: u32 = 0,
    /// The width of the last frame clocked, so the report can say it.
    width: u6 = 0,
    /// Frames clocked with SPCMD0.SPB holding an encoding the tree does not
    /// name, which fall back to eight bits.
    unnamed: u32 = 0,
    /// SPDR stores that could not carry the frame: nothing was clocked.
    narrow_writes: u32 = 0,
    /// SPDR reads that could not carry the frame: nothing was taken.
    narrow_reads: u32 = 0,
    /// SPCR2 stores made while SPE was set: the register did not move.
    locked: enable_lock.Locked = .{},
    /// What is on the wire, when anything is.
    device: ?Device = null,

    pub fn enabled(self: *const Channel) bool {
        return self.spcr & field.spe != 0;
    }

    fn inverting(self: *const Channel) bool {
        return self.spcr2 & field.splp != 0;
    }

    pub fn loopback(self: *const Channel) bool {
        return self.spcr2 & (field.splp | field.splp2) != 0;
    }

    /// The frame SPCMD0 currently describes. The command registers ride in
    /// the shadow with the rest of the window; only this reads them.
    pub fn frameOf(self: *const Channel) frames.Frame {
        return frames.of(self.shadow[frames.off.spcmd0 / 4]);
    }

    pub fn quiet(self: *const Channel) bool {
        return self.spcr == 0 and self.spcr2 == 0 and self.frames == 0 and
            self.refused == 0 and self.starved == 0 and
            self.narrow_writes == 0 and self.narrow_reads == 0 and
            self.locked.quiet();
    }

    /// A store to SPDR. The width gate comes before the enable gate: an
    /// access that cannot carry the frame is malformed whether or not the
    /// channel was ever started, and there is no half frame to hold.
    fn store(self: *Channel, lane: u32, width: u3, value: u32) void {
        if (!self.frameOf().carriedBy(lane, width)) {
            self.narrow_writes +%= 1;
            return;
        }
        self.send(value);
    }

    /// A read of SPDR. An access too narrow for the frame takes nothing:
    /// the holding register keeps it and SPRF stays up, so the driver can
    /// come back for it with a load that fits.
    fn serve(self: *Channel, lane: u32, width: u3) u32 {
        if (!self.frameOf().carriedBy(lane, width)) {
            self.narrow_reads +%= 1;
            return 0;
        }
        return self.take();
    }

    /// Clock one frame. Without an enabled channel there is no clock, so the
    /// store moves nothing: on silicon SPDR would sit in the transmit buffer
    /// until SPE arrives, and the run needs to know it never did.
    fn send(self: *Channel, value: u32) void {
        if (!self.enabled()) {
            self.refused +%= 1;
            return;
        }
        const shape = self.frameOf();
        if (!shape.named) self.unnamed +%= 1;
        const word = value & shape.mask();
        self.rx = self.receive(shape, word);
        self.rx_full = true;
        self.ended = true;
        self.last = word;
        self.width = shape.bits();
        self.frames +%= 1;
        if (self.spcr & field.sprie != 0) self.pending_events |= ev_bit.rxi;
        if (self.spcr & field.sptie != 0) self.pending_events |= ev_bit.txi;
        if (self.spcr & field.spiie != 0) self.pending_events |= ev_bit.idle;
        if (self.spcr & field.cendie != 0) self.pending_events |= ev_bit.tei;
    }

    /// What the receive shifter clocks in behind that frame. The inverting
    /// tie is checked first because SPLP and SPLP2 can both be set and only
    /// one line comes back.
    fn receive(self: *Channel, shape: frames.Frame, word: u32) u32 {
        if (self.inverting()) return ~word & shape.mask();
        if (self.loopback()) return word;
        if (self.device != null) return self.exchange(shape, word);
        // Nothing drives the line.
        return 0;
    }

    /// Hand the frame to whatever is on the line, a byte at a time and most
    /// significant first, which is the order the bits leave the pin. The
    /// frame is turned end for end on the way out when LSBF is set and
    /// turned back on the way in, so a byte-oriented device sees what it
    /// would see on a wire.
    fn exchange(self: *Channel, shape: frames.Frame, word: u32) u32 {
        const on_line = self.device orelse return 0;
        const wire = shape.onWire(word);
        var taken: u6 = shape.width.bytes();
        var back: u32 = 0;
        while (taken > 0) {
            taken -= 1;
            const shift: u5 = @intCast(taken * 8);
            const out: u8 = @intCast((wire >> shift) & 0xFF);
            back |= @as(u32, on_line.exchange(out)) << shift;
        }
        return shape.fromWire(back);
    }

    /// Take the received frame. A read of an empty holding register is a
    /// frame the firmware never received, so it is refused rather than
    /// served the previous one again.
    fn take(self: *Channel) u32 {
        if (!self.rx_full) {
            self.starved +%= 1;
            return 0;
        }
        self.rx_full = false;
        return self.rx;
    }

    /// SPSR is computed, never stored. SPTEF is set while the channel runs
    /// because the model drains the transmit buffer as it takes the frame.
    fn status(self: *const Channel) u32 {
        var value: u32 = 0;
        if (self.enabled()) value |= field.sptef;
        if (self.rx_full) value |= field.sprf | field.spdrf;
        if (self.ended) value |= field.cendf;
        return value;
    }

    /// SPSRC is write-one-to-clear, and it reaches the flags the model holds
    /// rather than the ones it computes: SPTEF follows SPE, and the receive
    /// bits follow the holding register, which only a read empties.
    fn clear(self: *Channel, value: u32) void {
        if (value & field.cendf != 0) self.ended = false;
        if (value & (field.sprf | field.spdrf) != 0) self.rx_full = false;
    }
};

pub const Spi = struct {
    channels: [channel_count]Channel = @splat(Channel{}),

    pub fn init() Spi {
        return .{};
    }

    /// Put a device on one channel's line. Attaching twice replaces what was
    /// there; a real board has one thing per chip select.
    pub fn attachDevice(self: *Spi, index: usize, on_line: Device) void {
        if (index >= channel_count) return;
        self.channels[index].device = on_line;
    }

    pub fn dueEvents(self: *Spi) Due {
        var due = Due{};
        for (&self.channels, 0..) |*unit, ch| {
            const flags = unit.pending_events;
            if (flags == 0) continue;
            unit.pending_events = 0;
            if (flags & ev_bit.rxi != 0) due.appendAssumeCapacity(event.rxi(ch));
            if (flags & ev_bit.txi != 0) due.appendAssumeCapacity(event.txi(ch));
            if (flags & ev_bit.idle != 0) due.appendAssumeCapacity(event.idle(ch));
            if (flags & ev_bit.tei != 0) due.appendAssumeCapacity(event.tei(ch));
        }
        return due;
    }

    pub fn quiet(self: *const Spi) bool {
        for (&self.channels) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    pub fn read(self: *Spi, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const index = offset / channel_stride;
        if (index >= channel_count) return 0;
        const unit = &self.channels[index];
        const inner = offset % channel_stride;
        const byte = inner % 4;
        return switch (inner & ~@as(u32, 3)) {
            off_spdr => part(unit.serve(byte, width), byte, width),
            off_spcr => part(unit.spcr, byte, width),
            off_spcr2 => part(unit.spcr2, byte, width),
            off_spsr => part(unit.status(), byte, width),
            // Write-one-to-clear, and there is nothing behind it to read.
            off_spsrc => 0,
            else => part(unit.shadow[inner / 4], byte, width),
        };
    }

    pub fn write(self: *Spi, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const index = offset / channel_stride;
        if (index >= channel_count) return;
        const unit = &self.channels[index];
        const inner = offset % channel_stride;
        const byte = inner % 4;
        switch (inner & ~@as(u32, 3)) {
            off_spdr => unit.store(byte, width, value & lanes.named(0, width)),
            off_spcr => {
                const before = unit.spcr;
                unit.spcr = merge(before, byte, width, value);
                const tx_ready = field.spe | field.sptie;
                if (unit.spcr & tx_ready == tx_ready and before & tx_ready != tx_ready) {
                    unit.pending_events |= ev_bit.txi;
                }
            },
            off_spcr2 => {
                if (unit.locked.takes(unit.enabled())) {
                    unit.spcr2 = merge(unit.spcr2, byte, width, value);
                }
            },
            // Status, and a status register does not take a store.
            off_spsr => {},
            off_spsrc => unit.clear(merge(0, byte, width, value)),
            else => {
                const word = inner / 4;
                unit.shadow[word] = merge(unit.shadow[word], byte, width, value);
            },
        }
    }

    pub fn block(self: *Spi) periph.Block {
        return .{
            .name = "SPI_B",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Spi = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Spi = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The base address of one channel, so a test or a later slice does not do
/// the arithmetic itself.
pub fn channelAddress(index: usize) u32 {
    return win_base + @as(u32, @intCast(index)) * channel_stride;
}

test "a fresh channel is quiet and reports no status at all" {
    var block = test_unit();
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4));
    try std.testing.expect(block.quiet());
}

test "SPTEF comes up with SPE and goes away with it" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr, 4, spi.field.spe);
    try std.testing.expectEqual(spi.field.sptef, block.read(ch0 + spi.off_spsr, 4));
    block.write(ch0 + spi.off_spcr, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4));
}

test "a frame under the non-inverting tie comes back as it went out" {
    var block = test_unit();
    startLoopback(&block, ch0);
    try std.testing.expectEqual(@as(u32, 0x5A), try test_exchange(&block, ch0, 0x5A));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].frames);
    try std.testing.expectEqual(@as(u32, 0x5A), block.channels[0].last);
}

test "the inverting tie returns the complement, inside the frame" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr2, 4, spi.field.splp);
    block.write(ch0 + spi.off_spcr, 4, spi.field.spe);
    try std.testing.expectEqual(@as(u32, 0xA5), try test_exchange(&block, ch0, 0x5A));
}

test "with no tie and no device the shifter clocks in an idle zero" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr, 4, spi.field.spe);
    try std.testing.expectEqual(@as(u32, 0), try test_exchange(&block, ch0, 0x5A));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].frames);
}

test "a store to a channel that was never enabled moves nothing" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr2, 4, spi.field.splp2);
    block.write(ch0 + spi.off_spdr, 4, 0x5A);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].frames);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].refused);
    // dev would have echoed it: here nothing is waiting to be read.
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4));
}

test "the received frame is taken once, not served again" {
    var block = test_unit();
    startLoopback(&block, ch0);
    try std.testing.expectEqual(@as(u32, 0x3C), try test_exchange(&block, ch0, 0x3C));
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4) & spi.field.sprf);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spdr, 4));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].starved);
}

test "a completed frame raises CENDF and SPSRC clears it" {
    var block = test_unit();
    startLoopback(&block, ch0);
    _ = try test_exchange(&block, ch0, 0x11);
    try std.testing.expect(block.read(ch0 + spi.off_spsr, 4) & spi.field.cendf != 0);
    block.write(ch0 + spi.off_spsrc, 4, spi.field.cendf);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4) & spi.field.cendf);
    // SPTEF is not SPSRC's to clear: the channel is still running.
    try std.testing.expect(block.read(ch0 + spi.off_spsr, 4) & spi.field.sptef != 0);
}

test "SPSRC clears the receive flags without handing over the frame" {
    var block = test_unit();
    startLoopback(&block, ch0);
    block.write(ch0 + spi.off_spdr, 4, 0x77);
    block.write(ch0 + spi.off_spsrc, 4, spi.field.sprf | spi.field.spdrf);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4) & spi.field.sprf);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spdr, 4));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].starved);
}

test "a store to SPSR changes nothing" {
    var block = test_unit();
    block.write(ch0 + spi.off_spsr, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4));
    try std.testing.expect(block.quiet());
}

test "a byte store to SPE keeps the bytes above it" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr, 4, 0x5A5A_5A00);
    block.write(ch0 + spi.off_spcr, 1, spi.field.spe);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5A01), block.read(ch0 + spi.off_spcr, 4));
    try std.testing.expect(block.channels[0].enabled());
}

test "a halfword store to the top of SPCR2 keeps the tie it arms" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr2, 4, 0x0000_1234);
    block.write(ch0 + spi.off_spcr2 + 2, 2, spi.field.splp2 >> 16);
    try std.testing.expectEqual(@as(u32, 0x0002_1234), block.read(ch0 + spi.off_spcr2, 4));
    try std.testing.expect(block.channels[0].loopback());
}

test "only the frame width is clocked, the bits above it are not" {
    var block = test_unit();
    startLoopback(&block, ch0);
    try std.testing.expectEqual(@as(u32, 0x9E), try test_exchange(&block, ch0, 0x1234_9E));
    try std.testing.expectEqual(@as(u32, 0x9E), block.channels[0].last);
}

test "an unmodelled register in the window reflects what was written" {
    var block = test_unit();
    block.write(ch0 + 0x20, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), block.read(ch0 + 0x20, 4));
    try std.testing.expectEqual(@as(u32, 0xAD), block.read(ch0 + 0x22, 1));
}

test "the channels are separate" {
    var block = test_unit();
    startLoopback(&block, ch0);
    _ = try test_exchange(&block, ch0, 0x42);
    block.write(ch1 + spi.off_spdr, 4, 0x42);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].frames);
    try std.testing.expectEqual(@as(u32, 0), block.channels[1].frames);
    try std.testing.expectEqual(@as(u32, 1), block.channels[1].refused);
}

test "an address past the last channel answers with nothing" {
    var block = test_unit();
    block.write(spi.win_base + spi.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(spi.win_base + spi.win_span, 4));
    try std.testing.expect(block.quiet());
}

test "a byte read of SPDR cannot carry a 16-bit frame, and the register keeps it" {
    var block = test_unit();
    startLoopback(&block, ch0);
    setWidth(&block, ch0, spi.frame.spb.sixteen);
    block.write(ch0 + spi.off_spdr, 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spdr, 1));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].narrow_reads);
    try std.testing.expect(block.read(ch0 + spi.off_spsr, 4) & spi.field.sprf != 0);
    try std.testing.expectEqual(@as(u32, 0x1234), block.read(ch0 + spi.off_spdr, 4));
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].starved);
}

test "two halfword reads of a 32-bit frame take nothing, one word read takes it" {
    var block = test_unit();
    startLoopback(&block, ch0);
    setWidth(&block, ch0, spi.frame.spb.thirty_two);
    block.write(ch0 + spi.off_spdr, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spdr, 2));
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spdr + 2, 2));
    try std.testing.expectEqual(@as(u32, 2), block.channels[0].narrow_reads);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), block.read(ch0 + spi.off_spdr, 4));
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].starved);
}

test "two halfword stores of a 32-bit frame clock nothing, not two half frames" {
    var block = test_unit();
    startLoopback(&block, ch0);
    setWidth(&block, ch0, spi.frame.spb.thirty_two);
    block.write(ch0 + spi.off_spdr, 2, 0xBEEF);
    block.write(ch0 + spi.off_spdr + 2, 2, 0xDEAD);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].frames);
    try std.testing.expectEqual(@as(u32, 2), block.channels[0].narrow_writes);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spsr, 4) & spi.field.sprf);
}

test "a byte access still carries the eight-bit default" {
    var block = test_unit();
    startLoopback(&block, ch0);
    block.write(ch0 + spi.off_spdr, 1, 0x5A);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].frames);
    try std.testing.expectEqual(@as(u32, 0x5A), block.read(ch0 + spi.off_spdr, 1));
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].narrow_reads);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].narrow_writes);
}

test "an access above the bottom lane of SPDR names no frame" {
    var block = test_unit();
    startLoopback(&block, ch0);
    block.write(ch0 + spi.off_spdr + 2, 1, 0x5A);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].frames);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].narrow_writes);
}

test "a refused SPDR store is counted as narrow before it is counted as disabled" {
    var block = test_unit();
    setWidth(&block, ch0, spi.frame.spb.sixteen);
    block.write(ch0 + spi.off_spdr, 1, 0x5A);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].narrow_writes);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].refused);
    try std.testing.expect(!block.quiet());
}

test "SPCR2 takes the tie while the channel is stopped" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr2, 4, spi.field.splp2);
    try std.testing.expectEqual(@as(u32, spi.field.splp2), block.read(ch0 + spi.off_spcr2, 4));
    try std.testing.expect(block.channels[0].loopback());
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].locked.ignored);
}

test "SPCR2 does not move once SPE is set" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr, 4, spi.field.spe);
    block.write(ch0 + spi.off_spcr2, 4, spi.field.splp2);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spcr2, 4));
    try std.testing.expect(!block.channels[0].loopback());
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].locked.ignored);
}

test "a tie armed before the enable survives the enable" {
    var block = test_unit();
    startLoopback(&block, ch0);
    try std.testing.expectEqual(@as(u32, spi.field.splp2), block.read(ch0 + spi.off_spcr2, 4));
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].locked.ignored);
    try std.testing.expectEqual(@as(u32, 0x5A), try test_exchange(&block, ch0, 0x5A));
}

test "a teardown that clears SPCR2 before SPE leaves the tie standing" {
    var block = test_unit();
    startLoopback(&block, ch0);
    block.write(ch0 + spi.off_spcr2, 4, 0);
    try std.testing.expectEqual(@as(u32, spi.field.splp2), block.read(ch0 + spi.off_spcr2, 4));
    block.write(ch0 + spi.off_spcr, 4, 0);
    block.write(ch0 + spi.off_spcr2, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), block.read(ch0 + spi.off_spcr2, 4));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].locked.ignored);
}

test "a narrow SPCR2 store is refused by the lock too" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr2, 4, spi.field.splp2);
    block.write(ch0 + spi.off_spcr, 4, spi.field.spe);
    block.write(ch0 + spi.off_spcr2 + 2, 2, 0);
    try std.testing.expectEqual(@as(u32, spi.field.splp2), block.read(ch0 + spi.off_spcr2, 4));
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].locked.ignored);
}

test "the lock is per channel" {
    var block = test_unit();
    block.write(ch0 + spi.off_spcr, 4, spi.field.spe);
    block.write(ch0 + spi.off_spcr2, 4, spi.field.splp2);
    block.write(ch1 + spi.off_spcr2, 4, spi.field.splp2);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].locked.ignored);
    try std.testing.expectEqual(@as(u32, 0), block.channels[1].locked.ignored);
    try std.testing.expectEqual(@as(u32, spi.field.splp2), block.read(ch1 + spi.off_spcr2, 4));
}

test {
    _ = enable_lock;
    _ = frames;
}

const spi = @This();

const ch0 = spi.channelAddress(0);

const ch1 = spi.channelAddress(1);

fn test_unit() spi.Spi {
    return spi.Spi.init();
}

/// Bring a channel up the way the polling driver does: arm the non-inverting
/// tie while SPE is still clear, then enable.
fn startLoopback(block: *spi.Spi, base: u32) void {
    block.write(base + spi.off_spcr2, 4, spi.field.splp2);
    block.write(base + spi.off_spcr, 4, spi.field.spe);
}

/// Programme SPCMD0's data length the way the driver does before a transfer.
fn setWidth(block: *spi.Spi, base: u32, encoding: u32) void {
    block.write(base + spi.frame.off.spcmd0, 4, encoding << spi.frame.field.spb_shift);
}

/// One frame, driver order: wait for TX empty, store, wait for RX full, read.
fn test_exchange(block: *spi.Spi, base: u32, word: u32) !u32 {
    try std.testing.expect(block.read(base + spi.off_spsr, 4) & spi.field.sptef != 0);
    block.write(base + spi.off_spdr, 4, word);
    try std.testing.expect(block.read(base + spi.off_spsr, 4) & spi.field.sprf != 0);
    return block.read(base + spi.off_spdr, 4);
}
