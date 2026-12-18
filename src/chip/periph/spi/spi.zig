//! SPI_B: the Type-B SPI controller, and the difference between a frame that
//! was clocked out and one the firmware only wrote down.
//!
//! SPI0 sits at 0x4035_C000 and SPI1 0x100 above it (ra8_spi_regs.h). The
//! polling driver brings a channel up by programming SPCR2, setting SPCR.SPE,
//! then clocking one 8-bit frame per SPDR store: wait for SPSR.SPTEF, write
//! SPDR, wait for SPSR.SPRF, read SPDR, clear through SPSRC. There is no bit
//! clock and no pin here, so what a headless run can observe is that
//! handshake and the frames it moved, which is what the `spi_loopback`
//! example is worth checking.
//!
//! Ported from board_periph_spi.c on dev, with four things that model does
//! not do.
//!
//! A FRAME NEEDS AN ENABLED CHANNEL. dev echoes and counts every SPDR store
//! whatever SPCR says, so an image whose SPE never took still reports frames
//! it never clocked, and the receive holding register answers as if the wire
//! were live. Here a store to a disabled channel moves nothing: it is
//! refused and counted, so the run says the channel was never started.
//!
//! A RECEIVED FRAME IS TAKEN ONCE. dev leaves the echoed word in the holding
//! register and SPRF set until SPSRC clears it, so a second SPDR read hands
//! back a frame that was never received. Here a read consumes it: SPRF and
//! SPDRF drop, and a read with nothing pending is refused and counted, the
//! same starve the PDM FIFO reports.
//!
//! CENDF MEANS THE FRAME ENDED. dev names the flag in its own status enum
//! and never asserts it, so a driver that waits for communication end rather
//! than receive-full waits forever. Here a completed frame raises it and
//! SPSRC clears it.
//!
//! NARROW WRITES KEEP THE BYTES THEY DO NOT NAME. dev drops the whole value
//! into reg[off / 4], so a byte or halfword store to SPCR2 wipes the loopback
//! bits above it and the tie silently comes undone.
//!
//! THE FRAME IS AS WIDE AS SPCMD0 SAYS. dev masks the inverting loopback
//! path to a byte and echoes the whole word on the non-inverting one, which
//! cannot both be right, and neither reads the data length. Here SPCMD0.SPB
//! picks the width and SPCMD0.LSBF the bit order, so a 16- or 32-bit
//! transfer moves what the driver put in SPDR rather than its low byte; see
//! frame.zig. A device on the line takes the frame a byte at a time,
//! most significant first, which is the order a wire clocks them in.
//!
//! A DEVICE CAN BE ON THE LINE. A channel with no loopback and nothing
//! attached clocks in an idle zero, as it does on dev with no card and no
//! display; a channel with a device attached hands it the frame and takes
//! back what it drives. Only one device per channel, and the loopback ties
//! are checked first, which is dev's own order: an internal tie replaces the
//! wire, so whatever is on the wire does not get the frame.
//!
//! SPDR MOVES A WHOLE FRAME OR NOTHING. dev clocks a frame on any store to
//! the data port and serves the holding register on any read of it, so a
//! driver taking a 32-bit frame in two halfword loads ate the frame on the
//! first and starved on the second, and one pushing it back in two halfword
//! stores clocked two frames out of the halves. Here an access that cannot
//! carry the frame SPCMD0 selects, or that names a lane above the bottom of
//! the register, is refused and counted: no part frame is clocked and the
//! receive register keeps what it holds. SPCR2 and SPSRC are bags of lines
//! and still merge; see frame.zig for the rule.
//!
//! SPCR2 IS LOCKED WHILE THE CHANNEL RUNS. Both drivers in the firmware
//! tree say the hardware only honors a store to SPCR2 while SPCR.SPE is
//! clear, in the same words and against the same page, and both reach it
//! from a path whose precondition is that SPCR reads zero. dev takes the
//! store whatever SPE says, so a driver that asks for the internal tie
//! after starting the channel gets one here and bare pins on the bench.
//! Here such a store lands on nothing and is counted; see
//! enable_lock.zig. SPCMD0 is deliberately NOT locked with it: the same
//! tree calls SPCMD0 SPE-restricted once, in a prose aside, but
//! internal_apply_bit_width rewrites SPCMD0.SPB on every transfer with SPE
//! standing and the frame widths the corpus moves depend on that taking
//! effect, so the aside is not evidence enough to refuse it.
//!
//! NOT MODELLED, AND NOT GUESSED: SPBR and BRDV, the bit rate, which a
//! headless run has no clock to show; SPSSR chip select; and the
//! mode-fault, overrun and parity errors.
//! The rest of the window is shadowed so a read-modify-write survives, and
//! never read.

const std = @import("std");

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
pub const field = struct {
    /// SPCR.SPE, the function enable that starts the channel.
    pub const spe: u32 = 0x0000_0001;
    /// SPCR2.SPLP, the inverting internal tie (rx = ~tx).
    pub const splp: u32 = 0x0001_0000;
    /// SPCR2.SPLP2, the non-inverting internal tie (rx = tx).
    pub const splp2: u32 = 0x0002_0000;
    /// SPSR.SPDRF, receive data ready.
    pub const spdrf: u32 = 0x0080_0000;
    /// SPSR.SPTEF, transmit buffer empty.
    pub const sptef: u32 = 0x2000_0000;
    /// SPSR.CENDF, communication end.
    pub const cendf: u32 = 0x4000_0000;
    /// SPSR.SPRF, receive buffer full.
    pub const sprf: u32 = 0x8000_0000;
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

    pub fn inverting(self: *const Channel) bool {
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
            off_spcr => unit.spcr = merge(unit.spcr, byte, width, value),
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

// --- tests ---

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
