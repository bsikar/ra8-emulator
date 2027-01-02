//! Classic Renesas RA4T1 `SCI0` (`0x4011_8000`) and `SCI9` (`0x4011_8900`)
//! serial controllers (R01UH0999EJ0140 Rev.1.40 Ch. 24; RA8EMU-A-71, RA8EMU-1600).
//!
//! Models classic 8/16-bit register layout (`SMR`, `BRR`, `SCR`, `TDR`, `SSR`,
//! `RDR`, `SCMR`, `SEMR`, `SIMR1..3`, `SPMR`, `TDRHL`/`RDRHL`, `MDDR`, `FCR`,
//! `FDR`, `LSR`, `SPTR`), real 16-byte RX FIFO with live `FDR`, dedicated
//! event queue (`events.Due`), and `SCI9` console TX/RX wiring.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");
const sci_ch = @import("sci_channel.zig");

const registry = chip.periph.registry;
const scr_bit = sci_ch.scr_bit;
const ssr_bit = sci_ch.ssr_bit;

pub const Channel = sci_ch.Channel;
pub const ofs = sci_ch.ofs;

const win_size: u32 = 0x100;
pub const base0: u32 = 0x4011_8000;
pub const base9: u32 = 0x4011_8900;

pub const events = struct {
    const sci0_rxi: u16 = ra4_events.id.sci0_rxi;
    const sci0_txi: u16 = ra4_events.id.sci0_txi;
    const sci0_tei: u16 = ra4_events.id.sci0_tei;
    const sci9_rxi: u16 = ra4_events.id.sci9_rxi;
    const sci9_txi: u16 = ra4_events.id.sci9_txi;
    const sci9_tei: u16 = ra4_events.id.sci9_tei;
};

const TxSink = struct {
    context: *anyopaque,
    onByteFn: *const fn (context: *anyopaque, sci_index: u4, byte: u8) void,
};

const IrqSink = struct {
    context: *anyopaque,
    raiseFn: *const fn (context: *anyopaque, event_no: u16) void,
};

/// Adapter for `chip.periph.sci.input.Input.pollPush`, feeding bytes into `SCI9` RX.
pub const ConsoleRx = struct {
    sci: *Sci,

    pub fn pushRx(self: *ConsoleRx, byte: u8) void {
        _ = self.sci.pushRx(1, byte);
    }
};

pub const Sci = struct {
    channels: [2]Channel = .{ .{}, .{} }, // [0] = SCI0, [1] = SCI9
    due: ra4_events.Due = .{},
    tx_sink: ?TxSink = null,
    irq_sink: ?IrqSink = null,

    pub fn init() Sci {
        return .{};
    }

    pub fn consoleRx(self: *Sci) ConsoleRx {
        return .{ .sci = self };
    }

    pub fn takeEvents(self: *Sci) ra4_events.Due {
        return self.due.take();
    }

    pub fn block0(self: *Sci) registry.Block {
        return .{
            .name = "RA4T1 SCI0",
            .base = base0,
            .size = win_size,
            .context = self,
            .readFn = read0Thunk,
            .writeFn = write0Thunk,
            .peekFn = peek0Thunk,
        };
    }

    pub fn block9(self: *Sci) registry.Block {
        return .{
            .name = "RA4T1 SCI9",
            .base = base9,
            .size = win_size,
            .context = self,
            .readFn = read9Thunk,
            .writeFn = write9Thunk,
            .peekFn = peek9Thunk,
        };
    }

    fn channelNumber(slot: usize) u4 {
        return if (slot == 0) 0 else 9;
    }

    pub fn pushRx(self: *Sci, slot: u1, byte: u8) bool {
        const ch = &self.channels[slot];
        if (!ch.receiveByte(byte)) return false;
        const trigger_irq = !ch.fifoEnabled() or (ch.ssr & ssr_bit.fifo_rdf) != 0;
        if ((ch.scr & scr_bit.rie) != 0 and trigger_irq) {
            self.raiseEvent(if (slot == 0) events.sci0_rxi else events.sci9_rxi);
        }
        return true;
    }

    fn read0Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        if (address < base0) return 0;
        const self: *Sci = @ptrCast(@alignCast(ctx));
        return self.readLive(0, address - base0, width);
    }

    fn peek0Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        if (address < base0) return 0;
        const self: *const Sci = @ptrCast(@alignCast(ctx));
        return self.read(0, address - base0, width);
    }

    fn write0Thunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        if (address < base0) return;
        const self: *Sci = @ptrCast(@alignCast(ctx));
        self.write(0, address - base0, width, value);
    }

    fn read9Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        if (address < base9) return 0;
        const self: *Sci = @ptrCast(@alignCast(ctx));
        return self.readLive(1, address - base9, width);
    }

    fn peek9Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        if (address < base9) return 0;
        const self: *const Sci = @ptrCast(@alignCast(ctx));
        return self.read(1, address - base9, width);
    }

    fn write9Thunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        if (address < base9) return;
        const self: *Sci = @ptrCast(@alignCast(ctx));
        self.write(1, address - base9, width, value);
    }

    pub fn readLive(self: *Sci, slot: u1, offset: u32, width: u3) u32 {
        if (width == 0 or offset >= win_size) return 0;
        const ch = &self.channels[slot];
        if (ch.fifoEnabled() and (offset == ofs.rdr or offset == ofs.rdrhl)) {
            return ch.popRxFifo();
        }
        return self.read(slot, offset, width);
    }

    pub fn read(self: *const Sci, slot: u1, offset: u32, width: u3) u32 {
        if (width == 0 or offset >= win_size) return 0;
        const ch = &self.channels[slot];
        if (width == 2) {
            return @as(u32, sci_ch.readByte(ch, offset)) | (@as(u32, sci_ch.readByte(ch, offset + 1)) << 8);
        }
        if (width == 4) {
            var out: u32 = 0;
            for (0..4) |i| {
                out |= @as(u32, sci_ch.readByte(ch, offset + @as(u32, @intCast(i)))) << @intCast(i * 8);
            }
            return out;
        }
        return sci_ch.readByte(ch, offset);
    }

    pub fn write(self: *Sci, slot: u1, offset: u32, width: u3, value: u32) void {
        if (width == 0 or offset >= win_size) return;
        const ch = &self.channels[slot];
        if (width == 2 and offset == ofs.fcr) {
            sci_ch.applyFcr(ch, @truncate(value));
            return;
        }
        if (width == 2 and offset == ofs.tdrhl) {
            self.transmitByte(slot, @truncate(value));
            return;
        }
        const count: usize = if (width == 1) 1 else if (width == 2) 2 else 4;
        for (0..count) |i| {
            self.writeByte(slot, offset + @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
        }
    }

    fn writeByte(self: *Sci, slot: u1, offset: u32, byte: u8) void {
        const ch = &self.channels[slot];
        if (offset >= ofs.mddr) {
            sci_ch.writeExtByte(ch, offset, byte);
            return;
        }
        switch (offset) {
            ofs.smr => ch.smr = byte,
            ofs.brr => if ((ch.scr & (scr_bit.te | scr_bit.re)) == 0) {
                ch.brr = byte;
            },
            ofs.scr => self.writeScr(slot, byte),
            ofs.tdr, ofs.tdrhl => self.transmitByte(slot, byte),
            ofs.ssr => ch.ssr = (ch.ssr & (byte | 0x84)) & 0xFF,
            ofs.scmr => ch.scmr = byte | 0x62,
            ofs.semr => ch.semr = byte,
            ofs.snfr => ch.snfr = byte,
            ofs.simr1 => ch.simr1 = byte,
            ofs.simr2 => ch.simr2 = byte,
            ofs.simr3 => ch.simr3 = byte,
            ofs.spmr => ch.spmr = byte,
            else => {},
        }
    }

    fn writeScr(self: *Sci, slot: u1, byte: u8) void {
        const ch = &self.channels[slot];
        const prev = ch.scr;
        ch.scr = byte;
        if ((byte & scr_bit.te) != 0) {
            ch.ssr |= ssr_bit.tdre | ssr_bit.tend;
            if ((prev & scr_bit.te) == 0 and (byte & scr_bit.tie) != 0) {
                self.raiseEvent(if (slot == 0) events.sci0_txi else events.sci9_txi);
            }
        }
    }

    fn transmitByte(self: *Sci, slot: u1, byte: u8) void {
        const ch = &self.channels[slot];
        ch.tdr = byte;
        if ((ch.scr & scr_bit.te) == 0) return;
        ch.last_tx = byte;
        ch.tx_count +%= 1;
        ch.ssr |= ssr_bit.tdre | ssr_bit.tend;
        if (self.tx_sink) |sink| sink.onByteFn(sink.context, channelNumber(slot), byte);
        if ((ch.scr & scr_bit.tie) != 0) {
            self.raiseEvent(if (slot == 0) events.sci0_txi else events.sci9_txi);
        }
        if ((ch.scr & scr_bit.teie) != 0) {
            self.raiseEvent(if (slot == 0) events.sci0_tei else events.sci9_tei);
        }
    }

    fn raiseEvent(self: *Sci, event_no: u16) void {
        self.due.push(event_no);
        if (self.irq_sink) |sink| sink.raiseFn(sink.context, event_no);
    }
};

const sci = @This();

const SinkCapture = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    last_ch: u4 = 0,

    fn onByte(ctx: *anyopaque, ch: u4, byte: u8) void {
        const self: *SinkCapture = @ptrCast(@alignCast(ctx));
        self.last_ch = ch;
        if (self.len < self.buf.len) {
            self.buf[self.len] = byte;
            self.len += 1;
        }
    }
};

test "classic SCI reset defaults and BRR/MDDR enable lock match HUM Ch 24" {
    var unit = sci.Sci.init();
    try std.testing.expectEqual(@as(u32, 0x84), unit.read(1, sci.ofs.ssr, 1));
    try std.testing.expectEqual(@as(u32, 0xF2), unit.read(1, sci.ofs.scmr, 1));
    try std.testing.expectEqual(@as(u32, 0xF800), unit.read(1, sci.ofs.fcr, 2));

    unit.write(1, sci.ofs.brr, 1, 0x20);
    unit.write(1, sci.ofs.mddr, 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0x20), unit.read(1, sci.ofs.brr, 1));
    try std.testing.expectEqual(@as(u32, 0xAA), unit.read(1, sci.ofs.mddr, 1));

    unit.write(1, sci.ofs.scr, 1, scr_bit.te);
    unit.write(1, sci.ofs.brr, 1, 0x55);
    unit.write(1, sci.ofs.mddr, 1, 0x55);
    try std.testing.expectEqual(@as(u32, 0x20), unit.read(1, sci.ofs.brr, 1));
    try std.testing.expectEqual(@as(u32, 0xAA), unit.read(1, sci.ofs.mddr, 1));
}

test "SCI9 FIFO mode queues up to 16 bytes, updates FDR, pops on live RDR read, and resets via RFRST" {
    var unit = sci.Sci.init();
    const blk = unit.block9();
    blk.writeFn(blk.context, base9 + sci.ofs.fcr, 2, (2 << 8) | 0x0001);
    blk.writeFn(blk.context, base9 + sci.ofs.scr, 1, scr_bit.re | scr_bit.rie);

    try std.testing.expect(unit.pushRx(1, 'A'));
    try std.testing.expectEqual(@as(u32, 1), blk.readFn(blk.context, base9 + sci.ofs.fdr, 2));
    try std.testing.expectEqual(@as(usize, 0), unit.takeEvents().len);

    try std.testing.expect(unit.pushRx(1, 'B'));
    try std.testing.expectEqual(@as(u32, 2), blk.readFn(blk.context, base9 + sci.ofs.fdr, 2));
    try std.testing.expectEqualSlices(u16, &.{sci.events.sci9_rxi}, unit.takeEvents().slice());

    try std.testing.expectEqual(@as(u32, 'A'), blk.peekFn.?(blk.context, base9 + sci.ofs.rdr, 1));
    try std.testing.expectEqual(@as(u32, 2), blk.readFn(blk.context, base9 + sci.ofs.fdr, 2));
    try std.testing.expectEqual(@as(u32, 'A'), blk.readFn(blk.context, base9 + sci.ofs.rdr, 1));
    try std.testing.expectEqual(@as(u32, 1), blk.readFn(blk.context, base9 + sci.ofs.fdr, 2));

    blk.writeFn(blk.context, base9 + sci.ofs.fcr, 2, (2 << 8) | 0x0003);
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, base9 + sci.ofs.fdr, 2));
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, base9 + sci.ofs.fcr, 2) & 0x0002);
}

test "SCI dedicated event queue holds >16 burst events without dropping" {
    var unit = sci.Sci.init();
    unit.write(1, sci.ofs.scr, 1, scr_bit.te | scr_bit.tie);
    for (0..24) |i| {
        unit.write(1, sci.ofs.tdr, 1, @intCast('a' + (i % 26)));
    }
    const ev = unit.takeEvents();
    try std.testing.expectEqual(@as(usize, 25), ev.len);
    try std.testing.expectEqual(@as(u16, sci.events.sci9_txi), ev.slice()[0]);
}

test "SCI9 transmits via TDR to sink and receives bytes into RDR with RDRF" {
    var unit = sci.Sci.init();
    var cap: SinkCapture = .{};
    unit.tx_sink = .{ .context = &cap, .onByteFn = SinkCapture.onByte };

    unit.write(1, sci.ofs.scr, 1, scr_bit.te | scr_bit.re | scr_bit.rie);
    for ("OK\n") |b| {
        unit.write(1, sci.ofs.tdr, 1, b);
    }
    try std.testing.expectEqualStrings("OK\n", cap.buf[0..cap.len]);
    try std.testing.expectEqual(@as(u4, 9), cap.last_ch);

    var rx_adapter = unit.consoleRx();
    rx_adapter.pushRx('Z');
    try std.testing.expectEqual(@as(u32, 'Z'), unit.read(1, sci.ofs.rdr, 1));
    try std.testing.expectEqual(@as(u32, ssr_bit.rdrf), unit.read(1, sci.ofs.ssr, 1) & ssr_bit.rdrf);
}
