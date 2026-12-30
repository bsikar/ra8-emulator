//! Ten SCI_B channels at 0x4035_8000, stride 0x100 (HUM Ch38; ra8_hal/regs/sci.zig).
//! RDR/+0x00 and TDR/+0x04 use byte 0; CCR0..DCR/ICR/XCR0..2 round-trip per channel;
//! CSR/ISR/FRSR/FTSR/XSR0..1 are read-only and CFCLR/ICFCLR/FFCLR/XFCLR are W1C.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;
const periph = @import("../registry.zig");
const sci_status = @import("status.zig");

pub const status = sci_status;
const sci_device = @import("device.zig");
const sci_lin = @import("lin.zig");
pub const spi = @import("spi.zig");

pub const device = sci_device;
pub const error_latches = @import("error_latches.zig");
const lanes = @import("../lanes.zig");
pub const regs = @import("regs.zig");
pub const ring = @import("ring.zig");
pub const simple_i2c = @import("simple_i2c.zig");

/// SCI_B geometry. The Non-secure alias is folded onto this base by the bus
/// before anything here sees it.
pub const win_base: u32 = 0x4035_8000;
pub const stride: u32 = 0x100;
pub const channels: usize = 10;
pub const win_span: u32 = stride * channels;

/// The EK-RA8D2 console channel: SCI8, the one carrying UART text.
pub const console_channel: usize = 8;
/// The FPB-RA8E1 console channel and event map live in `event.zig`.
pub const ra8e1_console_channel = event.ra8e1_console_channel;
const ConsoleEvents = event.ConsoleEvents;
const ra8e1_console_events = event.ra8e1_console;

pub const off_rdr: u32 = 0x00;
pub const off_tdr: u32 = 0x04;
pub const off_ccr0: u32 = 0x08;
/// CCR3's mode field, and what a Simple-SPI frame clocks back: spi.zig.
pub const off_ccr3: u32 = spi.off_ccr3;
/// The status words and the clear strobes live in src/chip/periph/sci/status.zig,
/// which owns what they answer and what a store to one does.
pub const off_csr: u32 = sci_status.off.csr;
pub const off_frsr: u32 = sci_status.off.frsr;
const off_ftsr: u32 = sci_status.off.ftsr;
const off_cfclr: u32 = sci_status.off.cfclr;
const off_ffclr: u32 = sci_status.off.ffclr;

/// CCR0 enables (ra8_sci_ccr0_bit_t).
pub const ccr0 = struct {
    pub const re: u32 = 0x0000_0001;
    pub const te: u32 = 0x0000_0010;
    pub const rie: u32 = 0x0001_0000;
    pub const tie: u32 = 0x0010_0000;
    pub const teie: u32 = 0x0020_0000;
};

/// The Simple LIN registers, and what a store to one does.
pub const lin = sci_lin;

pub const csr = sci_status.csr;
pub const cfclr = sci_status.cfclr;
pub const Errors = error_latches.Errors;
pub const fifo = sci_status.fifo;

/// The ELC event numbers the console channel raises: event.zig.
pub const event = @import("event.zig");

/// The console events armed and satisfied at one moment. Bounded because
/// there are exactly three of them.
pub const Due = Bounded(u16, 3);

const data_mask: u32 = 0xFF;

/// Model sizing, and the receive ring itself: src/chip/periph/sci/ring.zig.
pub const limits = ring.limits;
pub const Ring = ring.Ring;

/// Something on a channel's line, and when it is on it.
pub const Device = sci_device.Device;

/// One channel: the control shadow, the byte counters and the RX ring.
pub const Channel = struct {
    control: u32 = 0,
    transmitted: u32 = 0,
    received: u32 = 0,
    /// TDR writes made while CCR0.TE was clear, which silicon does not send.
    unsent: u32 = 0,
    /// Bytes driven back while CCR0.RE was clear (dropped on silicon).
    unheard: u32 = 0,
    /// Stores aimed at CSR, FRSR or FTSR: the controller owns those words.
    status_stores: u32 = 0,
    /// Loads of RDR that named a byte above RDAT. They take nothing.
    unnamed_reads: u32 = 0,
    /// Stores to TDR that named a byte above TDAT. They send nothing.
    unnamed_stores: u32 = 0,
    rx: Ring = .{},
    /// The CSR flags firmware has to clear: src/chip/periph/sci/error_latches.zig.
    errors: error_latches.Errors = .{},
    /// CCR3, kept whole so the mode field can be read out of it.
    ccr3: u32 = 0,
    /// Simple-SPI frames nothing answered, clocked in off an idle line.
    idle_frames: u32 = 0,
    lin: sci_lin.Lin = .{},
    regs: regs.Shadow = .{},
    i2c: simple_i2c.SimpleI2c = .{},
    device: ?Device = null,

    pub fn enabled(self: *const Channel, bit: u32) bool {
        return self.control & bit != 0;
    }

    pub fn quiet(self: *const Channel) bool {
        return self.transmitted == 0 and self.received == 0 and
            self.unsent == 0 and self.unheard == 0 and self.status_stores == 0 and
            self.unnamed_reads == 0 and self.unnamed_stores == 0 and
            self.idle_frames == 0 and
            self.errors.quiet() and self.lin.quiet() and self.i2c.quiet();
    }

    /// CSR as this channel answers it. What those bits mean, and why they
    /// read the way they do, is src/chip/periph/sci/status.zig's.
    pub fn status(self: *const Channel) u32 {
        return sci_status.common(self.readable()) | self.errors.flags();
    }

    /// Take bytes off the line into the ring, halting on ORER until cleared.
    pub fn receive(self: *Channel, data: []const u8) void {
        if (self.errors.halted()) return;
        if (self.rx.push(data)) self.errors.raiseOverrun();
    }

    pub fn readable(self: *const Channel) bool {
        return self.enabled(ccr0.re) and !self.rx.empty();
    }
};

/// The captured console line, and what it does with one that never ends,
/// live in src/chip/periph/sci/line.zig.
pub const Line = @import("line.zig").Line;

pub const input = @import("input.zig");
pub const line = @import("line.zig");
pub const peek = @import("peek.zig");
pub const reply = @import("reply.zig");
pub const snapshot = @import("snapshot.zig");

/// What a watcher outside the run sees of every sent byte (RA8EMU-206).
pub const Tap = @import("tap.zig").Tap;
pub const tap = @import("tap.zig");

/// The block: ten channels and the console line capture.
pub const Sci = struct {
    channels: [channels]Channel = @splat(.{}),
    line: Line = .{},
    tap: ?Tap = null,
    console_index: usize = console_channel,
    console_events: ConsoleEvents = .{ .rxi = event.rxi, .txi = event.txi, .tei = event.tei },

    pub fn init() Sci {
        return .{};
    }

    /// Route the line-buffered console and ELC events to `SCI9` for RA8E1.
    pub fn configureRa8e1(self: *Sci) void {
        self.console_index = ra8e1_console_channel;
        self.console_events = ra8e1_console_events;
    }

    pub fn quiet(self: *const Sci) bool {
        for (&self.channels) |*channel| {
            if (!channel.quiet()) return false;
        }
        return true;
    }

    pub fn console(self: *Sci) *Channel {
        return &self.channels[self.console_index];
    }

    /// Queue host bytes for the firmware to read out of RDR.
    pub fn feed(self: *Sci, channel: usize, data: []const u8) void {
        if (channel >= channels) return;
        self.channels[channel].receive(data);
    }

    pub fn feedConsole(self: *Sci, data: []const u8) void {
        self.feed(self.console_index, data);
    }

    pub fn injectParityError(self: *Sci, channel: usize) void {
        if (channel < channels) self.channels[channel].errors.raiseParity();
    }

    pub fn injectFramingError(self: *Sci, channel: usize) void {
        if (channel < channels) self.channels[channel].errors.raiseFraming();
    }

    /// Put a device on one channel's line.
    pub fn attachDevice(self: *Sci, channel: usize, on_line: Device) void {
        if (channel >= channels) return;
        self.channels[channel].device = on_line;
    }

    /// Console events due now (raised at chunk boundary by board).
    pub fn dueEvents(self: *const Sci) Due {
        var due = Due{};
        const channel = &self.channels[self.console_index];
        if (channel.enabled(ccr0.te)) {
            if (channel.enabled(ccr0.tie)) due.appendAssumeCapacity(self.console_events.txi);
            if (channel.enabled(ccr0.teie)) due.appendAssumeCapacity(self.console_events.tei);
        }
        if (channel.enabled(ccr0.rie) and channel.readable()) due.appendAssumeCapacity(self.console_events.rxi);
        return due;
    }

    /// Sub-word/word register read cut to the addressed byte lanes.
    pub fn read(self: *Sci, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const index = offset / stride;
        if (index >= channels) return 0;
        const local = offset % stride;
        const at = lanes.lane(local);
        const word = self.readRegister(@intCast(index), lanes.word(local), at);
        return lanes.part(word, at, width);
    }

    fn readRegister(self: *Sci, index: usize, offset: u32, at: u32) u32 {
        const channel = &self.channels[index];
        return switch (offset) {
            off_rdr => self.readData(index, at),
            off_ccr0 => channel.control,
            off_ccr3 => channel.ccr3,
            off_csr => channel.status(),
            off_frsr => sci_status.receive(channel.readable()),
            off_ftsr => sci_status.transmit,
            else => self.readAux(channel, offset),
        };
    }

    fn readAux(_: *const Sci, channel: *const Channel, offset: u32) u32 {
        if (sci_lin.owns(offset)) return channel.lin.read(offset);
        if (simple_i2c.owns(offset)) return channel.i2c.read(offset);
        if (regs.Shadow.owns(offset)) return channel.regs.read(offset, channel.control);
        return 0;
    }

    /// RDR takes the oldest queued byte when naming RDAT with RE set.
    fn readData(self: *Sci, index: usize, at: u32) u32 {
        const channel = &self.channels[index];
        if (at != 0) {
            channel.unnamed_reads +%= 1;
            return 0;
        }
        if (!channel.readable()) return 0;
        const byte = channel.rx.pop() orelse return 0;
        channel.received += 1;
        return byte;
    }

    /// A store of any width, judged on the word it lands in and on the byte
    /// lanes it actually names.
    pub fn write(self: *Sci, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const index = offset / stride;
        if (index >= channels) return;
        const local = offset % stride;
        self.writeRegister(@intCast(index), lanes.word(local), lanes.lane(local), width, value);
    }

    fn writeRegister(self: *Sci, index: usize, word: u32, lane: u32, width: u3, value: u32) void {
        const channel = &self.channels[index];
        if (sci_status.readOnly(word) or simple_i2c.readOnly(word) or regs.Shadow.readOnly(word)) {
            channel.status_stores +%= 1;
            return;
        }
        switch (word) {
            // TDAT is TDR[7:0].
            off_tdr => if (lane == 0) {
                self.writeData(index, @truncate(value & data_mask));
            } else {
                channel.unnamed_stores +%= 1;
            },
            // Narrow stores preserve untouched byte lanes.
            off_ccr0 => channel.control = lanes.merge(channel.control, lane, width, value),
            off_ccr3 => channel.ccr3 = lanes.merge(channel.ccr3, lane, width, value),
            // CFCLR is write-1-to-clear for ORER/PER/FER latches.
            off_cfclr => channel.errors.clear(lanes.merge(0, lane, width, value)),
            else => self.writeAux(channel, word, lane, width, value),
        }
    }

    fn writeAux(_: *Sci, channel: *Channel, word: u32, lane: u32, width: u3, value: u32) void {
        if (sci_lin.owns(word)) return channel.lin.write(word, lane, width, value);
        if (simple_i2c.owns(word)) return channel.i2c.write(word, lane, width, value);
        if (regs.Shadow.owns(word)) channel.regs.write(word, lane, width, value);
    }

    /// A byte handed to the transmitter; dropped and counted when CCR0.TE=0.
    fn writeData(self: *Sci, index: usize, byte: u8) void {
        const channel = &self.channels[index];
        if (!channel.enabled(ccr0.te)) {
            channel.unsent += 1;
            return;
        }
        channel.transmitted += 1;
        if (index == self.console_index) self.line.feed(byte);
        if (self.tap) |hook| hook.sent(hook.ctx, index, byte);
        self.deliver(index, byte);
    }

    fn deliver(self: *Sci, index: usize, byte: u8) void {
        const channel = &self.channels[index];
        if (simple_i2c.activeMode(channel.ccr3)) return self.deliverI2c(channel, byte);
        const on_line = channel.device orelse return self.clockIdle(index);
        // SPI-only devices only answer in Simple-SPI mode.
        if (on_line.spi_only and !spi.simpleSpi(channel.ccr3)) return self.clockIdle(index);
        const answer = on_line.feed(byte);
        if (answer.len == 0) return self.clockIdle(index);
        if (!channel.enabled(ccr0.re)) {
            channel.unheard +%= @intCast(answer.len);
            return;
        }
        channel.receive(answer);
    }

    fn deliverI2c(_: *Sci, channel: *Channel, byte: u8) void {
        const xfer = channel.i2c.transferByte(byte, channel.device);
        if (xfer.reply.len == 0) return;
        if (!channel.enabled(ccr0.re)) {
            channel.unheard +%= @intCast(xfer.reply.len);
            return;
        }
        channel.receive(xfer.reply);
    }

    /// Clock in 0xFF on an idle Simple-SPI line.
    fn clockIdle(self: *Sci, index: usize) void {
        const channel = &self.channels[index];
        if (!spi.simpleSpi(channel.ccr3)) return;
        channel.idle_frames +%= 1;
        if (!channel.enabled(ccr0.re)) {
            channel.unheard +%= 1;
            return;
        }
        channel.receive(&[_]u8{spi.idle_byte});
    }

    pub fn block(self: *Sci) periph.Block {
        return self.rangeBlock("SCI_B UART", win_base, win_span);
    }

    /// RA8E1 implements `SCI0..4` and `SCI9` (`R01UH1129EJ0110` section 30.1); `SCI5..8` do not exist.
    pub fn blocksRa8e1(self: *Sci) [2]periph.Block {
        return .{
            self.rangeBlock("SCI_B UART 0..4", win_base, 5 * stride),
            self.rangeBlock("SCI_B UART 9", win_base + 9 * stride, stride),
        };
    }

    fn rangeBlock(self: *Sci, name: []const u8, base: u32, size: u32) periph.Block {
        return .{
            .name = name,
            .base = base,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peek.thunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Sci = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Sci = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one register on one channel, so a test or a later slice does
/// not have to do the arithmetic itself.
pub fn regAddress(channel: usize, offset: u32) u32 {
    return win_base + @as(u32, @intCast(channel)) * stride + offset;
}

test "the transmitter reads drained so a polled put falls through" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const t_status = unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 4);
    try std.testing.expect(t_status & sci.csr.tdre != 0);
    try std.testing.expect(t_status & sci.csr.tend != 0);
    try std.testing.expect(t_status & sci.csr.rxdmon != 0);
    try std.testing.expect(t_status & sci.csr.rdrf == 0);
}

test "a console line is latched on the newline that finishes it" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    put(&unit, sci.console_channel, "hello, ra8d2!\r\n");
    try std.testing.expectEqualStrings("hello, ra8d2!", unit.line.slice());
    try std.testing.expectEqual(@as(u32, 1), unit.line.lines);
    try std.testing.expectEqual(@as(u32, 15), unit.console().transmitted);
}

test "an unfinished line is not latched until its newline arrives" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    put(&unit, sci.console_channel, "first\nsecond");
    try std.testing.expectEqualStrings("first", unit.line.slice());
    put(&unit, sci.console_channel, "\n");
    try std.testing.expectEqualStrings("second", unit.line.slice());
}

test "a write with the transmitter disabled is dropped, not sent" {
    var unit = sci.Sci.init();
    put(&unit, sci.console_channel, "x");
    try std.testing.expectEqual(@as(u32, 0), unit.console().transmitted);
    try std.testing.expectEqual(@as(u32, 1), unit.console().unsent);
    try std.testing.expectEqual(@as(usize, 0), unit.line.slice().len);
}

test "a queued byte comes back out of RDR oldest first" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.feed(sci.console_channel, "ok");
    try std.testing.expect(unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 4) & sci.csr.rdrf != 0);
    try std.testing.expectEqual(@as(u32, 'o'), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
    try std.testing.expectEqual(@as(u32, 'k'), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
    try std.testing.expectEqual(@as(u32, 2), unit.console().received);
}

test "a queued byte stays queued while the receiver is disabled" {
    var unit = sci.Sci.init();
    unit.write(sci.regAddress(sci.console_channel, sci.off_ccr0), 4, sci.ccr0.te);
    unit.feed(sci.console_channel, "z");
    try std.testing.expect(unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 4) & sci.csr.rdrf == 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
    open(&unit, sci.console_channel);
    try std.testing.expectEqual(@as(u32, 'z'), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
}

test "the FIFO status registers follow the same queue" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(sci.console_channel, sci.off_frsr), 4));
    unit.feed(sci.console_channel, "a");
    const frsr = unit.read(sci.regAddress(sci.console_channel, sci.off_frsr), 4);
    try std.testing.expect(frsr & sci.fifo.frsr_dr != 0);
    try std.testing.expect(frsr & sci.fifo.frsr_rdf != 0);
    const ftsr = unit.read(sci.regAddress(sci.console_channel, sci.off_ftsr), 4);
    try std.testing.expect(ftsr & sci.fifo.ftsr_tdfe != 0);
}

test "the flag-clear strobes read zero and clear nothing derived" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.feed(sci.console_channel, "q");
    unit.write(sci.regAddress(sci.console_channel, sci.off_cfclr), 4, 0x8000_0000);
    unit.write(sci.regAddress(sci.console_channel, sci.off_ffclr), 4, 0x0000_0001);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(sci.console_channel, sci.off_cfclr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(sci.console_channel, sci.off_ffclr), 4));
    try std.testing.expect(unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 4) & sci.csr.rdrf != 0);
}

test "channels do not share state" {
    var unit = sci.Sci.init();
    open(&unit, 0);
    open(&unit, sci.console_channel);
    put(&unit, 0, "binary");
    unit.feed(0, "r");
    try std.testing.expectEqual(@as(u32, 6), unit.channels[0].transmitted);
    try std.testing.expectEqual(@as(u32, 0), unit.console().transmitted);
    // Only the console channel carries text; SCI0 moves SPI frames, so its
    // traffic never reaches the line buffer.
    try std.testing.expectEqual(@as(usize, 0), unit.line.slice().len);
    try std.testing.expectEqual(@as(u32, 'r'), unit.read(sci.regAddress(0, sci.off_rdr), 4));
}

test "the control shadow reads back what the driver wrote" {
    var unit = sci.Sci.init();
    const value = sci.ccr0.te | sci.ccr0.re | sci.ccr0.rie;
    unit.write(sci.regAddress(3, sci.off_ccr0), 4, value);
    try std.testing.expectEqual(value, unit.read(sci.regAddress(3, sci.off_ccr0), 4));
    try std.testing.expect(unit.channels[3].enabled(sci.ccr0.rie));
    try std.testing.expect(!unit.channels[3].enabled(sci.ccr0.tie));
}

test "an untouched block stays out of the report" {
    var unit = sci.Sci.init();
    try std.testing.expect(unit.quiet());
    open(&unit, 1);
    try std.testing.expect(unit.quiet());
    put(&unit, 1, "!");
    try std.testing.expect(!unit.quiet());
}

test "the block covers every channel and nothing past the last one" {
    var unit = sci.Sci.init();
    const block = unit.block();
    try std.testing.expectEqual(sci.win_base, block.base);
    try std.testing.expectEqual(sci.win_span, block.size);
    try std.testing.expect(block.covers(sci.regAddress(sci.channels - 1, sci.off_csr)));
    try std.testing.expect(!block.covers(sci.win_base + sci.win_span));
}

test "no console event is due until the firmware arms one" {
    var unit = sci.Sci.init();
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "TXI and TEI are due while their enables stand with TE" {
    var unit = sci.Sci.init();
    unit.write(sci.regAddress(sci.console_channel, sci.off_ccr0), 4, sci.ccr0.te | sci.ccr0.tie | sci.ccr0.teie);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 2), due.len);
    try std.testing.expectEqual(sci.event.txi, due.constSlice()[0]);
    try std.testing.expectEqual(sci.event.tei, due.constSlice()[1]);
}

test "an armed transmit interrupt with TE clear is not due" {
    var unit = sci.Sci.init();
    unit.write(sci.regAddress(sci.console_channel, sci.off_ccr0), 4, sci.ccr0.tie | sci.ccr0.teie);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "RXI is due only while a byte is actually queued" {
    var unit = sci.Sci.init();
    unit.write(sci.regAddress(sci.console_channel, sci.off_ccr0), 4, sci.ccr0.re | sci.ccr0.rie);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);

    unit.feed(sci.console_channel, "x");
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(sci.event.rxi, due.constSlice()[0]);

    _ = unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "only the console channel raises events" {
    var unit = sci.Sci.init();
    unit.write(sci.regAddress(0, sci.off_ccr0), 4, sci.ccr0.te | sci.ccr0.tie);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

/// A device that answers a fixed burst without the modem's own rules.
const Echo = struct {
    reply: []const u8 = "ok",
    on: u8 = '!',
    fed: u32 = 0,

    fn feed(context: *anyopaque, byte: u8) []const u8 {
        const self: *Echo = @ptrCast(@alignCast(context));
        self.fed += 1;
        return if (byte == self.on) self.reply else &.{};
    }

    fn device(self: *Echo) sci.Device {
        return .{ .context = self, .feedFn = feed };
    }
};

test "what a device drives back is queued for the firmware to read" {
    var unit = sci.Sci.init();
    var thing = Echo{};
    unit.attachDevice(7, thing.device());
    open(&unit, 7);
    put(&unit, 7, "a!");
    try std.testing.expectEqual(@as(u32, 2), thing.fed);
    try std.testing.expectEqual(@as(u32, 'o'), unit.read(sci.regAddress(7, sci.off_rdr), 4));
    try std.testing.expectEqual(@as(u32, 'k'), unit.read(sci.regAddress(7, sci.off_rdr), 4));
}

test "a reply arriving with the receiver disabled is lost, not banked" {
    var unit = sci.Sci.init();
    var thing = Echo{};
    unit.attachDevice(7, thing.device());
    unit.write(sci.regAddress(7, sci.off_ccr0), 4, sci.ccr0.te);
    put(&unit, 7, "!");
    try std.testing.expectEqual(@as(u32, 2), unit.channels[7].unheard);
    // Enabling the receiver afterwards does not bring the answer back.
    unit.write(sci.regAddress(7, sci.off_ccr0), 4, sci.ccr0.te | sci.ccr0.re);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(7, sci.off_rdr), 4));
}

test "a byte the transmitter never sent never reaches the line" {
    var unit = sci.Sci.init();
    var thing = Echo{};
    unit.attachDevice(7, thing.device());
    unit.write(sci.regAddress(7, sci.off_ccr0), 4, sci.ccr0.re);
    put(&unit, 7, "!");
    try std.testing.expectEqual(@as(u32, 0), thing.fed);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[7].unsent);
}

test "a channel with nothing on its line is unchanged" {
    var unit = sci.Sci.init();
    open(&unit, 7);
    put(&unit, 7, "AT\r");
    try std.testing.expectEqual(@as(u32, 3), unit.channels[7].transmitted);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(7, sci.off_rdr), 4));
}

test "a device goes on one channel only" {
    var unit = sci.Sci.init();
    var thing = Echo{};
    unit.attachDevice(7, thing.device());
    open(&unit, 8);
    put(&unit, 8, "!");
    try std.testing.expectEqual(@as(u32, 0), thing.fed);
}

test "a byte poll of CSR's top byte sees TDRE, which is bit 29" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const top = unit.read(sci.regAddress(sci.console_channel, sci.off_csr) + 3, 1);
    try std.testing.expect(top & (sci.csr.tdre >> 24) != 0);
    try std.testing.expect(top & (sci.csr.tend >> 24) != 0);
}

test "a halfword poll of CSR's low half sees RXDMON, which is bit 15" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const low = unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 2);
    try std.testing.expect(low & sci.csr.rxdmon != 0);
}

test "a byte read of FTSR carries TDFE" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const byte = unit.read(sci.regAddress(sci.console_channel, sci.off_ftsr), 1);
    try std.testing.expect(byte & sci.fifo.ftsr_tdfe != 0);
}

test "a byte store to CCR0 leaves the interrupt enables above it alone" {
    var unit = sci.Sci.init();
    const at = sci.regAddress(sci.console_channel, sci.off_ccr0);
    unit.write(at, 4, sci.ccr0.te | sci.ccr0.tie);
    unit.write(at, 1, sci.ccr0.te | sci.ccr0.re);
    try std.testing.expectEqual(
        sci.ccr0.te | sci.ccr0.re | sci.ccr0.tie,
        unit.read(at, 4),
    );
}

test "a byte-wide polled put still sends, and the console line captures it" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const tdr = sci.regAddress(sci.console_channel, sci.off_tdr);
    for ("hi\n") |byte| {
        unit.write(tdr, 1, byte);
    }
    try std.testing.expectEqual(@as(u32, 3), unit.console().transmitted);
    try std.testing.expectEqualStrings("hi", unit.line.slice());
}

test "a narrow store above TDAT carries no character, and is counted" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.write(sci.regAddress(sci.console_channel, sci.off_tdr) + 1, 1, 'Z');
    try std.testing.expectEqual(@as(u32, 0), unit.console().transmitted);
    try std.testing.expectEqual(@as(u32, 1), unit.console().unnamed_stores);
}

test "a byte load above RDAT takes nothing and leaves the byte queued" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.feed(sci.console_channel, "A");
    const rdr = sci.regAddress(sci.console_channel, sci.off_rdr);
    try std.testing.expectEqual(@as(u32, 0), unit.read(rdr + 1, 1));
    try std.testing.expectEqual(@as(u32, 1), unit.console().unnamed_reads);
    try std.testing.expectEqual(@as(u32, 0), unit.console().received);
    try std.testing.expectEqual(@as(u32, 'A'), unit.read(rdr, 4));
    try std.testing.expectEqual(@as(u32, 1), unit.console().received);
}

test "a halfword load of RDR's top half takes nothing either" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.feed(sci.console_channel, "hi");
    const rdr = sci.regAddress(sci.console_channel, sci.off_rdr);
    try std.testing.expectEqual(@as(u32, 0), unit.read(rdr + 2, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.console().unnamed_reads);
    try std.testing.expectEqual(@as(u32, 'h'), unit.read(rdr, 4));
    try std.testing.expectEqual(@as(u32, 'i'), unit.read(rdr, 4));
}

test "a refused load leaves RDRF standing for the load that names RDAT" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.feed(sci.console_channel, "q");
    const rdr = sci.regAddress(sci.console_channel, sci.off_rdr);
    _ = unit.read(rdr + 3, 1);
    const t_status = unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 4);
    try std.testing.expect(t_status & sci.csr.rdrf != 0);
    try std.testing.expectEqual(@as(u32, 'q'), unit.read(rdr, 1));
}

test "a byte or halfword load that names RDAT still carries the character" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.feed(sci.console_channel, "no");
    const rdr = sci.regAddress(sci.console_channel, sci.off_rdr);
    try std.testing.expectEqual(@as(u32, 'n'), unit.read(rdr, 1));
    try std.testing.expectEqual(@as(u32, 'o'), unit.read(rdr, 2));
    try std.testing.expectEqual(@as(u32, 2), unit.console().received);
    try std.testing.expectEqual(@as(u32, 0), unit.console().unnamed_reads);
}

test "a refused load of an empty RDR is still counted and takes nothing" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const rdr = sci.regAddress(sci.console_channel, sci.off_rdr);
    try std.testing.expectEqual(@as(u32, 0), unit.read(rdr + 1, 1));
    try std.testing.expectEqual(@as(u32, 1), unit.console().unnamed_reads);
    try std.testing.expectEqual(@as(u32, 0), unit.console().received);
}

test "a store to CSR is refused and counted, and the word still derives" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const at = sci.regAddress(sci.console_channel, sci.off_csr);
    unit.write(at, 4, 0);
    unit.write(at + 3, 1, 0);
    try std.testing.expectEqual(@as(u32, 2), unit.console().status_stores);
    try std.testing.expect(unit.read(at, 4) & sci.csr.tdre != 0);
}

test "a store to FRSR or FTSR is refused the same way" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.write(sci.regAddress(sci.console_channel, sci.off_frsr), 4, 0xFFFF_FFFF);
    unit.write(sci.regAddress(sci.console_channel, sci.off_ftsr), 4, 0);
    try std.testing.expectEqual(@as(u32, 2), unit.console().status_stores);
    try std.testing.expect(unit.read(sci.regAddress(sci.console_channel, sci.off_ftsr), 4) & sci.fifo.ftsr_tdfe != 0);
}

test "the clear strobes are accepted no-ops, not refusals" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    unit.write(sci.regAddress(sci.console_channel, sci.off_cfclr), 4, 0xFFFF_FFFF);
    unit.write(sci.regAddress(sci.console_channel, sci.off_ffclr), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.console().status_stores);
    try std.testing.expect(unit.read(sci.regAddress(sci.console_channel, sci.off_csr), 4) & sci.csr.tdre != 0);
}

fn flood(unit: *sci.Sci, channel: usize) void {
    var block: [sci.limits.rx_queue + 8]u8 = undefined;
    @memset(&block, 'q');
    unit.feed(channel, &block);
}

// The clear-errors sequence clears ORER bit 24 only at CFCLR+3.
test "an overrun shows up in CSR and only ORERC's lane clears it" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    const t_csr = sci.regAddress(sci.console_channel, sci.off_csr);
    const t_cfclr = sci.regAddress(sci.console_channel, sci.off_cfclr);
    flood(&unit, sci.console_channel);
    try std.testing.expect(unit.read(t_csr, 4) & sci.csr.orer != 0);
    while (unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4) != 0) {}
    try std.testing.expect(unit.read(t_csr, 4) & sci.csr.orer != 0);
    unit.write(t_cfclr, 1, 0x01);
    try std.testing.expect(unit.read(t_csr, 4) & sci.csr.orer != 0);
    unit.write(t_cfclr + 3, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), unit.read(t_csr, 4) & sci.csr.orer);
    try std.testing.expectEqual(@as(u32, 1), unit.console().errors.overruns);
}

test {
    _ = error_latches;
    _ = line;
    _ = peek;
    _ = reply;
    _ = ring;
    _ = sci_device;
    _ = sci_lin;
    _ = sci_status;
    _ = snapshot;
    _ = input;
    _ = regs;
    _ = simple_i2c;
    _ = spi;
    _ = tap;
}

const sci = @This();

/// Open a channel the way ra8_sci_open does: receiver and transmitter on.
fn open(unit: *sci.Sci, channel: usize) void {
    unit.write(sci.regAddress(channel, sci.off_ccr0), 4, sci.ccr0.te | sci.ccr0.re);
}

fn put(unit: *sci.Sci, channel: usize, text: []const u8) void {
    for (text) |byte| {
        unit.write(sci.regAddress(channel, sci.off_tdr), 4, byte);
    }
}

test "SCI_B full register window CCR1/CCR2/MDDR/CCR4/FCR/DCR round-trips" {
    var unit = sci.Sci.init();
    const ch: usize = 2;
    unit.write(sci.regAddress(ch, sci.regs.off.ccr1), 4, 0x1000_0300);
    unit.write(sci.regAddress(ch, sci.regs.off.ccr2), 4, 0xAA20_1230);
    unit.write(sci.regAddress(ch, sci.regs.off.ccr4), 4, 0x0003_0007);
    unit.write(sci.regAddress(ch, sci.regs.off.fcr), 4, 0x0010_0404);
    unit.write(sci.regAddress(ch, sci.regs.off.dcr), 4, 0x0000_0102);
    try std.testing.expectEqual(@as(u32, 0x1000_0300), unit.read(sci.regAddress(ch, sci.regs.off.ccr1), 4));
    try std.testing.expectEqual(@as(u32, 0xAA20_1230), unit.read(sci.regAddress(ch, sci.regs.off.ccr2), 4));
    try std.testing.expectEqual(@as(u32, 0xAA), unit.read(sci.regAddress(ch, sci.regs.off.ccr2) + 3, 1));
    try std.testing.expectEqual(@as(u32, 0x0003_0007), unit.read(sci.regAddress(ch, sci.regs.off.ccr4), 4));
    try std.testing.expectEqual(@as(u32, 0x0010_0404), unit.read(sci.regAddress(ch, sci.regs.off.fcr), 4));
    try std.testing.expectEqual(@as(u32, 0x0000_0102), unit.read(sci.regAddress(ch, sci.regs.off.dcr), 4));
}

test "ORER halts new reception until CFCLR.ORERC clears it" {
    var unit = sci.Sci.init();
    open(&unit, sci.console_channel);
    flood(&unit, sci.console_channel);
    while (unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4) != 0) {}
    unit.feed(sci.console_channel, "X");
    try std.testing.expectEqual(@as(u32, 0), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
    unit.write(sci.regAddress(sci.console_channel, sci.off_cfclr), 4, sci.cfclr.orerc);
    unit.feed(sci.console_channel, "Y");
    try std.testing.expectEqual(@as(u32, 'Y'), unit.read(sci.regAddress(sci.console_channel, sci.off_rdr), 4));
}

test "FER and PER surface in CSR and clear via CFCLR" {
    var unit = sci.Sci.init();
    const ch: usize = 1;
    unit.injectParityError(ch);
    unit.injectFramingError(ch);
    const csr_addr = sci.regAddress(ch, sci.off_csr);
    const cfclr_addr = sci.regAddress(ch, sci.off_cfclr);
    try std.testing.expect(unit.read(csr_addr, 4) & (sci.csr.per | sci.csr.fer) == (sci.csr.per | sci.csr.fer));
    unit.write(cfclr_addr, 4, sci.cfclr.perc | sci.cfclr.ferc);
    try std.testing.expectEqual(@as(u32, 0), unit.read(csr_addr, 4) & (sci.csr.per | sci.csr.fer));
}

test "Simple I2C mode drives ICR/ISR and exchanges with an attached device" {
    var unit = sci.Sci.init();
    const ch: usize = 4;
    var thing = Echo{ .on = 0x55, .reply = "Z" };
    unit.attachDevice(ch, thing.device());
    unit.write(sci.regAddress(ch, sci.off_ccr3), 4, sci.spi.mod.simple_iic << sci.spi.mod.shift);
    open(&unit, ch);
    unit.write(sci.regAddress(ch, sci.simple_i2c.off.icr), 4, sci.simple_i2c.icr.iicstareq);
    try std.testing.expect(unit.read(sci.regAddress(ch, sci.simple_i2c.off.isr), 4) & sci.simple_i2c.isr.iicstif != 0);
    unit.write(sci.regAddress(ch, sci.off_tdr), 4, 0x55);
    try std.testing.expectEqual(
        @as(u32, 0),
        unit.read(sci.regAddress(ch, sci.simple_i2c.off.isr), 4) & sci.simple_i2c.isr.iicackr,
    );
    try std.testing.expectEqual(@as(u32, 'Z'), unit.read(sci.regAddress(ch, sci.off_rdr), 4));
}
