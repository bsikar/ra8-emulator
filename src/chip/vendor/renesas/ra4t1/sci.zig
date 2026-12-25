//! Classic Renesas RA4T1 `SCI0` (`0x4011_8000`) and `SCI9` (`0x4011_8900`)
//! serial controllers (R01UH0999EJ0140 Rev.1.40 Ch. 24, pp. 650-785; RA8EMU-A-71).
//!
//! Models classic 8/16-bit register layout (`SMR`, `BRR`, `SCR`, `TDR`, `SSR`,
//! `RDR`, `SCMR`, `SEMR`, `SIMR1..3`, `SPMR`, `TDRHL`/`RDRHL`, `MDDR`, `FCR`,
//! `FDR`, `LSR`, `SPTR`) with `SCI9` forwarded to the shared board serial console.
const std = @import("std");

const chip = @import("../../../root.zig");

const registry = chip.periph.registry;

const win_size: u32 = 0x100;
pub const base0: u32 = 0x4011_8000;
const base9: u32 = 0x4011_8900;

pub const ofs = struct {
    const smr: u32 = 0x00;
    const brr: u32 = 0x01;
    pub const scr: u32 = 0x02;
    pub const tdr: u32 = 0x03;
    const ssr: u32 = 0x04;
    pub const rdr: u32 = 0x05;
    const scmr: u32 = 0x06;
    const semr: u32 = 0x07;
    const snfr: u32 = 0x08;
    const simr1: u32 = 0x09;
    const simr2: u32 = 0x0A;
    const simr3: u32 = 0x0B;
    const sisr: u32 = 0x0C;
    const spmr: u32 = 0x0D;
    const tdrhl: u32 = 0x0E;
    const rdrhl: u32 = 0x10;
    const mddr: u32 = 0x12;
    pub const fcr: u32 = 0x14;
    const fdr: u32 = 0x16;
    pub const lsr: u32 = 0x18;
    const cdr: u32 = 0x1A;
    const dccr: u32 = 0x1C;
    const actr: u32 = 0x1D;
    const sptr: u32 = 0x20;
};

const ssr_bit = struct {
    pub const tend: u8 = 1 << 2;
    pub const per: u8 = 1 << 3;
    pub const fer: u8 = 1 << 4;
    pub const orer: u8 = 1 << 5;
    pub const rdrf: u8 = 1 << 6;
    pub const tdre: u8 = 1 << 7;
    const fifo_tend: u8 = 1 << 3;
};

const scr_bit = struct {
    pub const teie: u8 = 1 << 2;
    pub const re: u8 = 1 << 4;
    pub const te: u8 = 1 << 5;
    pub const rie: u8 = 1 << 6;
    pub const tie: u8 = 1 << 7;
};

pub const events = struct {
    const sci0_rxi: u16 = 0x180;
    const sci0_txi: u16 = 0x181;
    const sci0_tei: u16 = 0x182;
    const sci9_rxi: u16 = 0x1B6;
    const sci9_txi: u16 = 0x1B7;
    const sci9_tei: u16 = 0x1B8;
};

const TxSink = struct {
    context: *anyopaque,
    onByteFn: *const fn (context: *anyopaque, sci_index: u4, byte: u8) void,
};

const IrqSink = struct {
    context: *anyopaque,
    raiseFn: *const fn (context: *anyopaque, event_no: u16) void,
};

pub const Channel = struct {
    smr: u8 = 0x00,
    brr: u8 = 0xFF,
    scr: u8 = 0x00,
    tdr: u8 = 0xFF,
    ssr: u8 = ssr_bit.tdre | ssr_bit.tend,
    rdr: u8 = 0x00,
    scmr: u8 = 0xF2,
    semr: u8 = 0x00,
    snfr: u8 = 0x00,
    simr1: u8 = 0x00,
    simr2: u8 = 0x00,
    simr3: u8 = 0x00,
    sisr: u8 = 0x00,
    spmr: u8 = 0x00,
    mddr: u8 = 0xFF,
    fcr: u16 = 0xF800,
    fdr: u16 = 0x0000,
    lsr: u16 = 0x0000,
    cdr: u16 = 0x0000,
    dccr: u8 = 0x00,
    actr: u8 = 0x00,
    sptr: u8 = 0x03,
    tx_count: u64 = 0,
    rx_count: u64 = 0,
    last_tx: u8 = 0,

    fn fifoEnabled(self: *const Channel) bool {
        return (self.fcr & 0x0001) != 0;
    }

    fn receiveByte(self: *Channel, byte: u8) bool {
        if ((self.scr & scr_bit.re) == 0) return false;
        if ((self.ssr & ssr_bit.rdrf) != 0) self.ssr |= ssr_bit.orer;
        self.rdr = byte;
        self.ssr |= ssr_bit.rdrf;
        self.rx_count +%= 1;
        return true;
    }
};

pub const Sci = struct {
    channels: [2]Channel = .{ .{}, .{} }, // [0] = SCI0, [1] = SCI9
    tx_sink: ?TxSink = null,
    irq_sink: ?IrqSink = null,

    pub fn init() Sci {
        return .{};
    }

    pub fn block0(self: *Sci) registry.Block {
        return .{
            .name = "RA4T1 SCI0",
            .base = base0,
            .size = win_size,
            .context = self,
            .readFn = read0Thunk,
            .writeFn = write0Thunk,
            .peekFn = read0Thunk,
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
            .peekFn = read9Thunk,
        };
    }

    fn channelNumber(slot: usize) u4 {
        return if (slot == 0) 0 else 9;
    }

    pub fn pushRx(self: *Sci, slot: u1, byte: u8) bool {
        const ch = &self.channels[slot];
        if (!ch.receiveByte(byte)) return false;
        if ((ch.scr & scr_bit.rie) != 0) {
            self.raiseEvent(if (slot == 0) events.sci0_rxi else events.sci9_rxi);
        }
        return true;
    }

    fn read0Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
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
        const self: *const Sci = @ptrCast(@alignCast(ctx));
        return self.read(1, address - base9, width);
    }

    fn write9Thunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        if (address < base9) return;
        const self: *Sci = @ptrCast(@alignCast(ctx));
        self.write(1, address - base9, width, value);
    }

    pub fn read(self: *const Sci, slot: u1, offset: u32, width: u3) u32 {
        if (width == 0 or offset >= win_size) return 0;
        const ch = &self.channels[slot];
        if (width == 2) {
            const lo = self.readByte(ch, offset);
            const hi = self.readByte(ch, offset + 1);
            return @as(u32, lo) | (@as(u32, hi) << 8);
        }
        if (width == 4) {
            var out: u32 = 0;
            for (0..4) |i| {
                out |= @as(u32, self.readByte(ch, offset + @as(u32, @intCast(i)))) << @intCast(i * 8);
            }
            return out;
        }
        return self.readByte(ch, offset);
    }

    fn readByte(self: *const Sci, ch: *const Channel, offset: u32) u8 {
        _ = self;
        return switch (offset) {
            ofs.smr => ch.smr,
            ofs.brr => ch.brr,
            ofs.scr => ch.scr,
            ofs.tdr => ch.tdr,
            ofs.ssr => if (ch.fifoEnabled()) (ch.ssr & 0x70) | ssr_bit.tdre | ssr_bit.fifo_tend else ch.ssr,
            ofs.rdr => ch.rdr,
            ofs.scmr => ch.scmr,
            ofs.semr => ch.semr,
            ofs.snfr => ch.snfr,
            ofs.simr1 => ch.simr1,
            ofs.simr2 => ch.simr2,
            ofs.simr3 => ch.simr3,
            ofs.sisr => ch.sisr,
            ofs.spmr => ch.spmr,
            ofs.tdrhl => ch.tdr,
            ofs.tdrhl + 1 => 0xFF,
            ofs.rdrhl => ch.rdr,
            ofs.rdrhl + 1 => 0,
            ofs.mddr => ch.mddr,
            ofs.fcr => @truncate(ch.fcr),
            ofs.fcr + 1 => @truncate(ch.fcr >> 8),
            ofs.fdr => @truncate(ch.fdr),
            ofs.fdr + 1 => @truncate(ch.fdr >> 8),
            ofs.lsr => @truncate(ch.lsr),
            ofs.lsr + 1 => @truncate(ch.lsr >> 8),
            ofs.cdr => @truncate(ch.cdr),
            ofs.cdr + 1 => @truncate(ch.cdr >> 8),
            ofs.dccr => ch.dccr,
            ofs.actr => ch.actr,
            ofs.sptr => ch.sptr,
            else => 0,
        };
    }

    pub fn write(self: *Sci, slot: u1, offset: u32, width: u3, value: u32) void {
        if (width == 0 or offset >= win_size) return;
        const ch = &self.channels[slot];
        if (width == 2 and offset == ofs.fcr) {
            ch.fcr = @truncate(value);
            if ((ch.fcr & 0x0004) != 0) ch.fcr &= ~@as(u16, 0x0004);
            return;
        }
        if (width == 2 and offset == ofs.tdrhl) {
            self.transmitByte(slot, @truncate(value));
            return;
        }
        const count: usize = switch (width) {
            1 => 1,
            2 => 2,
            else => 4,
        };
        for (0..count) |i| {
            self.writeByte(slot, offset + @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
        }
    }

    fn writeByte(self: *Sci, slot: u1, offset: u32, byte: u8) void {
        const ch = &self.channels[slot];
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
            ofs.mddr => if ((ch.scr & (scr_bit.te | scr_bit.re)) == 0) {
                ch.mddr = byte;
            },
            ofs.fcr => ch.fcr = ((ch.fcr & 0xFF00) | byte) & ~@as(u16, 0x0004),
            ofs.fcr + 1 => ch.fcr = (ch.fcr & 0x00FF) | (@as(u16, byte) << 8),
            ofs.dccr => ch.dccr = byte,
            ofs.actr => ch.actr = byte,
            ofs.sptr => ch.sptr = byte,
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

    fn raiseEvent(self: *const Sci, event_no: u16) void {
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
    try std.testing.expectEqual(@as(u32, 0x03), unit.read(1, sci.ofs.sptr, 1));

    // BRR and MDDR update while TE=0, RE=0, and ignore stores once enabled.
    unit.write(1, sci.ofs.brr, 1, 4);
    unit.write(1, sci.ofs.mddr, 1, 236);
    unit.write(1, sci.ofs.scr, 1, 0x30);
    unit.write(1, sci.ofs.brr, 1, 99);
    unit.write(1, sci.ofs.mddr, 1, 128);
    try std.testing.expectEqual(@as(u32, 4), unit.read(1, sci.ofs.brr, 1));
    try std.testing.expectEqual(@as(u32, 236), unit.read(1, sci.ofs.mddr, 1));
}

test "SCI9 transmits via TDR to sink and receives bytes into RDR with RDRF" {
    var capture: SinkCapture = .{};
    var unit = sci.Sci.init();
    unit.tx_sink = .{ .context = &capture, .onByteFn = SinkCapture.onByte };
    unit.write(1, sci.ofs.scr, 1, 0x30);
    unit.write(1, sci.ofs.tdr, 1, 'O');
    unit.write(1, sci.ofs.tdr, 1, 'K');
    try std.testing.expectEqual(@as(u4, 9), capture.last_ch);
    try std.testing.expectEqualStrings("OK", capture.buf[0..capture.len]);
    try std.testing.expect((unit.read(1, sci.ofs.ssr, 1) & 0x84) == 0x84);

    try std.testing.expect(unit.pushRx(1, '!'));
    try std.testing.expectEqual(@as(u32, '!'), unit.read(1, sci.ofs.rdr, 1));
    try std.testing.expect((unit.read(1, sci.ofs.ssr, 1) & sci.ssr_bit.rdrf) != 0);
}

const IrqCapture = struct {
    events: [16]u16 = @splat(0),
    len: usize = 0,

    fn raise(ctx: *anyopaque, event_no: u16) void {
        const self: *IrqCapture = @ptrCast(@alignCast(ctx));
        if (self.len < self.events.len) {
            self.events[self.len] = event_no;
            self.len += 1;
        }
    }
};

test "ra4t1 sci blocks guard underflow addresses, zero-width reads and writes, and multi-byte access" {
    var unit = sci.Sci.init();
    const b0 = unit.block0();
    const b9 = unit.block9();
    const peek0 = b0.peekFn orelse return error.MissingPeek;
    const peek9 = b9.peekFn orelse return error.MissingPeek;

    // Addresses below channel base or past window must not underflow or corrupt state.
    try std.testing.expectEqual(@as(u32, 0), b0.readFn(b0.context, sci.base0 - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), peek9(b9.context, sci.base9 - 1, 1));
    b0.writeFn(b0.context, sci.base0 - 4, 4, 0xDEAD_BEEF);
    b9.writeFn(b9.context, sci.base9 - 4, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(0, 0x100, 1));

    // Zero-width read/write must return 0 and leave SMR/BRR/SCR/TDR untouched.
    try std.testing.expectEqual(@as(u32, 0), unit.read(0, sci.ofs.brr, 0));
    unit.write(0, 0x00, 0, 0x1122_3344);
    try std.testing.expectEqual(@as(u32, 0x00), unit.read(0, 0x00, 1));
    try std.testing.expectEqual(@as(u32, 0xFF), unit.read(0, 0x01, 1));
    try std.testing.expectEqual(@as(u32, 0x00), unit.read(0, sci.ofs.scr, 1));
    try std.testing.expectEqual(@as(u64, 0), unit.channels[0].tx_count);

    // 32-bit write/read spans SMR..TDR via block0 thunk.
    b0.writeFn(b0.context, sci.base0, 4, 0x00_00_07_02);
    try std.testing.expectEqual(@as(u32, 0x02), peek0(b0.context, sci.base0, 1));
    try std.testing.expectEqual(@as(u32, 0x07), b0.readFn(b0.context, sci.base0 + 1, 1));
    try std.testing.expectEqual(@as(u32, 0x0702), b0.readFn(b0.context, sci.base0, 2));
}

test "ra4t1 sci raises TXI, TEI, and RXI events for both SCI0 and SCI9 channels" {
    var capture: SinkCapture = .{};
    var irqs: IrqCapture = .{};
    var unit = sci.Sci.init();
    unit.tx_sink = .{ .context = &capture, .onByteFn = SinkCapture.onByte };
    unit.irq_sink = .{ .context = &irqs, .raiseFn = IrqCapture.raise };

    // Enabling TE with TIE on SCI0 raises sci0_txi once; TX with TEIE raises TXI + TEI.
    unit.write(0, sci.ofs.scr, 1, 0xFC); // TIE|RIE|TE|RE|TEIE
    try std.testing.expectEqual(@as(usize, 1), irqs.len);
    try std.testing.expectEqual(@as(u16, 0x181), irqs.events[0]);

    unit.write(0, sci.ofs.tdr, 1, 'A');
    try std.testing.expectEqual(@as(u4, 0), capture.last_ch);
    try std.testing.expectEqual(@as(usize, 3), irqs.len);
    try std.testing.expectEqual(@as(u16, 0x181), irqs.events[1]);
    try std.testing.expectEqual(@as(u16, 0x182), irqs.events[2]);

    // RX on SCI0 raises sci0_rxi; RX on SCI9 raises sci9_rxi.
    try std.testing.expect(unit.pushRx(0, 'X'));
    try std.testing.expectEqual(@as(u16, 0x180), irqs.events[3]);

    unit.write(1, sci.ofs.scr, 1, 0xFC);
    unit.write(1, 0x0E, 2, 0x0042); // 16-bit TDRHL transmit
    try std.testing.expect(unit.pushRx(1, 'Y'));
    try std.testing.expectEqual(@as(u16, 0x1B7), irqs.events[4]);
    try std.testing.expectEqual(@as(u16, 0x1B7), irqs.events[5]);
    try std.testing.expectEqual(@as(u16, 0x1B8), irqs.events[6]);
    try std.testing.expectEqual(@as(u16, 0x1B6), irqs.events[7]);
    try std.testing.expectEqualStrings("AB", capture.buf[0..capture.len]);
}

test "ra4t1 sci handles RX disabled rejection, ORER overrun, SSR W0C clear, and FIFO mode SSR" {
    var unit = sci.Sci.init();
    // Receiver disabled rejects incoming bytes.
    try std.testing.expect(!unit.pushRx(0, 0x55));
    try std.testing.expectEqual(@as(u64, 0), unit.channels[0].rx_count);

    // First byte sets RDRF; second byte before clear sets ORER overrun flag.
    unit.write(0, sci.ofs.scr, 1, 0x10); // RE only
    try std.testing.expect(unit.pushRx(0, 0x11));
    try std.testing.expectEqual(@as(u32, 0xC4), unit.read(0, 0x04, 1));
    try std.testing.expect(unit.pushRx(0, 0x22));
    try std.testing.expectEqual(@as(u32, 0xE4), unit.read(0, 0x04, 1));
    try std.testing.expectEqual(@as(u32, 0x0022), unit.read(0, 0x10, 2)); // RDRHL

    // Writing 0 to RDRF/ORER clears them while keeping TDRE/TEND bits set.
    unit.write(0, 0x04, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 0x84), unit.read(0, 0x04, 1));

    // Enabling FIFO via 16-bit or 8-bit FCR self-clears TFRST (bit 2) and exposes FIFO SSR layout.
    unit.write(0, sci.ofs.fcr, 2, 0xF805);
    try std.testing.expectEqual(@as(u32, 0xF801), unit.read(0, sci.ofs.fcr, 2));
    try std.testing.expectEqual(@as(u32, 0x88), unit.read(0, 0x04, 1));
    unit.write(0, sci.ofs.fcr, 1, 0x05);
    try std.testing.expectEqual(@as(u32, 0xF801), unit.read(0, sci.ofs.fcr, 2));
}

test "ra4t1 sci stores SCMR forced bits and secondary configuration registers accurately" {
    var unit = sci.Sci.init();
    // SCMR forces reserved bits 0x62 high; TDR with TE=0 stores tdr without transmitting.
    unit.write(0, 0x06, 1, 0x10);
    try std.testing.expectEqual(@as(u32, 0x72), unit.read(0, 0x06, 1));
    unit.write(0, sci.ofs.tdr, 1, 0x7A);
    try std.testing.expectEqual(@as(u32, 0x7A), unit.read(0, sci.ofs.tdr, 1));
    try std.testing.expectEqual(@as(u32, 0xFF7A), unit.read(0, 0x0E, 2));
    try std.testing.expectEqual(@as(u64, 0), unit.channels[0].tx_count);

    // Secondary registers retain writes and unmapped offsets return 0.
    unit.write(0, 0x07, 1, 0x15);
    unit.write(0, 0x08, 1, 0x03);
    unit.write(0, 0x09, 1, 0x04);
    unit.write(0, 0x0A, 1, 0x05);
    unit.write(0, 0x0B, 1, 0x06);
    unit.write(0, 0x0D, 1, 0x07);
    unit.write(0, 0x1C, 1, 0x08);
    unit.write(0, 0x1D, 1, 0x09);
    unit.write(0, 0x20, 1, 0x0A);
    try std.testing.expectEqual(@as(u32, 0x15), unit.read(0, 0x07, 1));
    try std.testing.expectEqual(@as(u32, 0x03), unit.read(0, 0x08, 1));
    try std.testing.expectEqual(@as(u32, 0x04), unit.read(0, 0x09, 1));
    try std.testing.expectEqual(@as(u32, 0x05), unit.read(0, 0x0A, 1));
    try std.testing.expectEqual(@as(u32, 0x06), unit.read(0, 0x0B, 1));
    try std.testing.expectEqual(@as(u32, 0x07), unit.read(0, 0x0D, 1));
    try std.testing.expectEqual(@as(u32, 0x08), unit.read(0, 0x1C, 1));
    try std.testing.expectEqual(@as(u32, 0x09), unit.read(0, 0x1D, 1));
    try std.testing.expectEqual(@as(u32, 0x0A), unit.read(0, 0x20, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(0, 0x50, 4));
}
