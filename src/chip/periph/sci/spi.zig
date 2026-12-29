//! Simple-SPI mode on an SCI_B channel: which CCR3 selects it, and what a
//! transmitted frame clocks back.
//!
//! A CHANNEL IN SIMPLE-SPI MODE IS FULL DUPLEX, AND THAT IS THE WHOLE POINT
//! OF THIS FILE. In asynchronous mode the transmitter and the receiver are
//! independent: firmware sends a character, and a character comes back only
//! when something on the line sends one. In clock-synchronous and Simple-SPI
//! mode (CCR3.MOD = 011b) the channel drives the clock, so every frame it
//! transmits shifts one in at the same time, whether or not anything is
//! listening. ra8_hal/sci_spi.zig says so in its own header ("in clock-synchronous
//! / Simple-SPI mode every transmitted frame clocks one in") and its transfer
//! is exactly that: write TDR, wait for CSR.TDRE, then wait for CSR.RDRF and
//! read RDR.
//!
//! SO AN UNANSWERED FRAME IS NOT A SILENT ONE. src/chip/periph/sci/sci.zig used to
//! queue a received byte only when a device was attached to the channel's
//! line, which is right for a UART and wrong here: with nothing on the bus,
//! RDRF never rose, and the driver's `ra8_hw_wait_flag_set32(&reg->CSR,
//! rdrf, ...)` sat on that flag until its budget ran out, once per frame,
//! forever. Three images in this corpus (epub_open, epub_toc, pagecache)
//! spent 8.65 MILLION peripheral reads there, all of them the same poll of
//! SCI0's CSR, and stopped at the instruction budget having reached nothing.
//!
//! WHAT AN IDLE LINE CARRIES IS 0xFF. CIPO is pulled high on the Pmod2 SD
//! slot, as it is on every SPI bus this board carries, so a frame clocked
//! against no device reads back all ones. That is also exactly what an SD
//! card in SPI mode drives while it is not answering, so a card-detect
//! sequence run against an empty slot gets the 0xFF it expects, times out
//! through ra8_sdmmc_spi's own no-card path, and reports no card instead of
//! wedging the run. This file invents no card: it puts the idle level of an
//! unconnected line on the receiver, nothing more.
//!
//! A DEVICE ON THE LINE STILL WINS. When something is attached (the modem on
//! SCI7, a card or panel model on an SPI channel) its answer is the byte that
//! comes back, and this file does not touch the exchange. The idle byte is
//! only for a frame nothing answered.
//!
//! NOT MODELLED, AND NOT GUESSED: the rest of CCR3. CKE, CPOL, CPHA, LSBF
//! and CHR select a clock source, an edge, a bit order and a frame width,
//! none of which change what this model moves: a byte goes out and a byte
//! comes back whatever edge silicon would have used. CCR3 is kept as a
//! shadow so the mode field can be read out of it, and the other fields read
//! back what firmware wrote.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// CCR3 sits at +0x14 in a channel's window, above CCR1 (+0x0C) and CCR2
/// (+0x10), which is where a reading of the register list alone puts it by
/// mistake (HUM Ch 38.2.8 p 2203, r_sci_regs_t in ra8_hal/regs/sci.zig).
pub const off_ccr3: u32 = 0x14;

/// The MOD field: three bits at 16, selecting the channel's mode
/// (ra8_sci_ccr3_shift_mod = 16, ra8_sci_ccr3_mask_mod = 0x0007_0000,
/// ra8_sci_ccr3_mod_simple_spi = 0x3).
pub const mod = struct {
    pub const shift: u5 = 16;
    pub const mask: u32 = 0x7;
    pub const simple_spi: u32 = 0b011;
    pub const simple_iic: u32 = 0b100;
};

/// What an unconnected CIPO reads back: all ones.
pub const idle_byte: u8 = 0xFF;

/// Is this channel in Simple-SPI mode, the one mode in which a transmitted
/// frame clocks a frame in on its own?
pub fn simpleSpi(ccr3: u32) bool {
    return (ccr3 >> mod.shift) & mod.mask == mod.simple_spi;
}

const sci = chip_root.periph.sci;

const sci_spi = @This();

const sci_status = chip_root.periph.sci.status;

const ccr3_simple_spi: u32 = sci_spi.mod.simple_spi << sci_spi.mod.shift;

fn spiChannel(unit: *sci.Sci, index: u32) void {
    unit.write(sci.win_base + sci.stride * index + sci.off_ccr3, 4, ccr3_simple_spi);
    unit.write(sci.win_base + sci.stride * index + sci.off_ccr0, 4, sci.ccr0.te | sci.ccr0.re);
}

fn send(unit: *sci.Sci, index: u32, byte: u8) void {
    unit.write(sci.win_base + sci.stride * index + sci.off_tdr, 4, byte);
}

fn csr(unit: *sci.Sci, index: u32) u32 {
    return unit.read(sci.win_base + sci.stride * index + sci.off_csr, 4);
}

fn rdr(unit: *sci.Sci, index: u32) u32 {
    return unit.read(sci.win_base + sci.stride * index + sci.off_rdr, 4);
}

test "CCR3 selects Simple-SPI only for MOD 011b" {
    try std.testing.expect(sci_spi.simpleSpi(ccr3_simple_spi));
    try std.testing.expect(!sci_spi.simpleSpi(0));
    // The other CCR3 fields do not change the mode.
    try std.testing.expect(sci_spi.simpleSpi(ccr3_simple_spi | 0x0000_00FF));
    // MOD = 010b is clock-synchronous, not Simple SPI.
    try std.testing.expect(!sci_spi.simpleSpi(0b010 << sci_spi.mod.shift));
}

test "CCR3 reads back what firmware wrote" {
    var unit = sci.Sci.init();
    unit.write(sci.win_base + sci.off_ccr3, 4, ccr3_simple_spi | 0x55);
    try std.testing.expectEqual(ccr3_simple_spi | 0x55, unit.read(sci.win_base + sci.off_ccr3, 4));
}

test "a Simple-SPI frame nothing answered clocks the idle line in" {
    var unit = sci.Sci.init();
    spiChannel(&unit, 0);
    try std.testing.expectEqual(@as(u32, 0), csr(&unit, 0) & sci_status.csr.rdrf);
    send(&unit, 0, 0x40);
    // RDRF is up, and the frame that came back is an idle line: all ones.
    try std.testing.expect(csr(&unit, 0) & sci_status.csr.rdrf != 0);
    try std.testing.expectEqual(@as(u32, sci_spi.idle_byte), rdr(&unit, 0));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].idle_frames);
    // One frame out, one frame in, and the queue is empty again.
    try std.testing.expectEqual(@as(u32, 0), csr(&unit, 0) & sci_status.csr.rdrf);
}

test "every frame of a run clocks one in, so a polled transfer loop finishes" {
    var unit = sci.Sci.init();
    spiChannel(&unit, 0);
    for (0..8) |_| {
        send(&unit, 0, 0xFF);
        try std.testing.expectEqual(@as(u32, sci_spi.idle_byte), rdr(&unit, 0));
    }
    try std.testing.expectEqual(@as(u32, 8), unit.channels[0].idle_frames);
    try std.testing.expectEqual(@as(u32, 8), unit.channels[0].received);
}

test "an asynchronous channel clocks nothing in" {
    var unit = sci.Sci.init();
    unit.write(sci.win_base + sci.off_ccr0, 4, sci.ccr0.te | sci.ccr0.re);
    send(&unit, 0, 0x40);
    try std.testing.expectEqual(@as(u32, 0), csr(&unit, 0) & sci_status.csr.rdrf);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].idle_frames);
}

test "a receiver the firmware never enabled hears no idle frame" {
    var unit = sci.Sci.init();
    unit.write(sci.win_base + sci.off_ccr3, 4, ccr3_simple_spi);
    unit.write(sci.win_base + sci.off_ccr0, 4, sci.ccr0.te);
    send(&unit, 0, 0x40);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].idle_frames);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].unheard);
    try std.testing.expectEqual(@as(u32, 0), rdr(&unit, 0));
}

test "a frame the transmitter never sent clocks nothing in" {
    var unit = sci.Sci.init();
    unit.write(sci.win_base + sci.off_ccr3, 4, ccr3_simple_spi);
    unit.write(sci.win_base + sci.off_ccr0, 4, sci.ccr0.re);
    send(&unit, 0, 0x40);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].unsent);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].idle_frames);
}

test "a device on the line still owns the answer" {
    var unit = sci.Sci.init();
    spiChannel(&unit, 0);
    var card = Echo{ .reply = 0x01 };
    unit.attachDevice(0, card.device());
    send(&unit, 0, 0x40);
    try std.testing.expectEqual(@as(u32, 0x01), rdr(&unit, 0));
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].idle_frames);
}

test "a device that answers nothing leaves the idle line to clock in" {
    var unit = sci.Sci.init();
    spiChannel(&unit, 0);
    var quiet = Echo{ .reply = null };
    unit.attachDevice(0, quiet.device());
    send(&unit, 0, 0x40);
    try std.testing.expectEqual(@as(u32, sci_spi.idle_byte), rdr(&unit, 0));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].idle_frames);
}

/// A stand-in for something on the line: answers one byte, or nothing.
const Echo = struct {
    reply: ?u8,
    held: [1]u8 = undefined,

    fn device(self: *Echo) sci.Device {
        return .{ .context = self, .feedFn = feed };
    }

    fn feed(context: *anyopaque, _: u8) []const u8 {
        const self: *Echo = @ptrCast(@alignCast(context));
        const byte = self.reply orelse return &.{};
        self.held[0] = byte;
        return self.held[0..1];
    }
};
