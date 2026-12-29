//! RA4T1 Classic RSPI Controllers `SPI0` (`0x4011_A000`) and `SPI1` (`0x4011_A100`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 26; RA8EMU-1600).
//!
//! Models `SPCR`, `SSLP`, `SPPCR` (loopback `SPLP`/`SPLP2`), `SPSR`, `SPDR`
//! (8/16/32-bit transfers), `SPSCR`, `SPSSR`, `SPBR`, `SPDCR`, `SPCKD`, `SSLND`,
//! `SPND`, `SPCR2`, `SPCMD0..7`, `SPDCR2`, `SPCR3`, optional external wire device
//! hook, and `SPI0/1` `RXI`/`TXI`/`TEI` ICU events.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");

const registry = chip.periph.registry;
const spi_wire = chip.periph.spi;

pub const base0: u32 = 0x4011_A000;
pub const base1: u32 = 0x4011_A100;
pub const win_size: u32 = 0x100;

pub const ofs = struct {
    pub const spcr: u32 = 0x00;
    pub const sslp: u32 = 0x01;
    pub const sppcr: u32 = 0x02;
    pub const spsr: u32 = 0x03;
    pub const spdr: u32 = 0x04;
    pub const spscr: u32 = 0x08;
    pub const spssr: u32 = 0x09;
    pub const spbr: u32 = 0x0A;
    pub const spdcr: u32 = 0x0B;
    pub const spckd: u32 = 0x0C;
    pub const sslnd: u32 = 0x0D;
    pub const spnd: u32 = 0x0E;
    pub const spcr2: u32 = 0x0F;
    pub const spcmd0: u32 = 0x10;
    pub const spdcr2: u32 = 0x20;
    pub const spcr3: u32 = 0x21;
};

const spcr_bit = struct {
    const spe: u8 = 1 << 6;
    const sprie: u8 = 1 << 7;
    const sptie: u8 = 1 << 5;
};

const spsr_bit = struct {
    const sprf: u8 = 1 << 7;
    const sptef: u8 = 1 << 5;
};

pub const Channel = struct {
    spcr: u8 = 0,
    sslp: u8 = 0,
    sppcr: u8 = 0,
    spsr: u8 = spsr_bit.sptef,
    spdr_rx: u32 = 0,
    spscr: u8 = 0,
    spssr: u8 = 0,
    spbr: u8 = 0xFF,
    spdcr: u8 = 0,
    spckd: u8 = 0,
    sslnd: u8 = 0,
    spnd: u8 = 0,
    spcr2: u8 = 0,
    spcmd: [8]u16 = @splat(0x070D),
    spdcr2: u8 = 0,
    spcr3: u8 = 0,
    frames: u64 = 0,
    refused: u32 = 0,
    device: ?spi_wire.Device = null,

    fn enabled(self: *const Channel) bool {
        return (self.spcr & spcr_bit.spe) != 0;
    }

    fn exchangeFrame(self: *Channel, tx: u32, width: u3) u32 {
        if ((self.sppcr & 0x01) != 0) return ~tx; // SPLP: inverted loopback
        if ((self.sppcr & 0x02) != 0) return tx; // SPLP2: normal loopback
        if (self.device) |dev| {
            var rx: u32 = 0;
            const n: usize = if (width == 1) 1 else if (width == 2) 2 else 4;
            for (0..n) |i| {
                const shift: u5 = @intCast((n - 1 - i) * 8);
                const out_b: u8 = @truncate(tx >> shift);
                const in_b = dev.exchange(out_b);
                rx |= @as(u32, in_b) << shift;
            }
            return rx;
        }
        return 0xFFFF_FFFF;
    }
};

pub const Spi = struct {
    channels: [2]Channel = .{ .{}, .{} },
    due: ra4_events.Due = .{},

    pub fn init() Spi {
        return .{};
    }

    pub fn block0(self: *Spi) registry.Block {
        return .{
            .name = "RA4T1 SPI0",
            .base = base0,
            .size = win_size,
            .context = self,
            .readFn = read0Thunk,
            .writeFn = write0Thunk,
            .peekFn = peek0Thunk,
        };
    }

    pub fn block1(self: *Spi) registry.Block {
        return .{
            .name = "RA4T1 SPI1",
            .base = base1,
            .size = win_size,
            .context = self,
            .readFn = read1Thunk,
            .writeFn = write1Thunk,
            .peekFn = peek1Thunk,
        };
    }

    pub fn attachDevice(self: *Spi, slot: u1, dev: spi_wire.Device) void {
        self.channels[slot].device = dev;
    }

    pub fn takeEvents(self: *Spi) ra4_events.Due {
        return self.due.take();
    }

    fn read0Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *Spi = @ptrCast(@alignCast(ctx));
        return self.readLive(0, address -% base0, width);
    }

    fn peek0Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Spi = @ptrCast(@alignCast(ctx));
        return self.read(0, address -% base0, width);
    }

    fn write0Thunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Spi = @ptrCast(@alignCast(ctx));
        self.write(0, address -% base0, width, value);
    }

    fn read1Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *Spi = @ptrCast(@alignCast(ctx));
        return self.readLive(1, address -% base1, width);
    }

    fn peek1Thunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Spi = @ptrCast(@alignCast(ctx));
        return self.read(1, address -% base1, width);
    }

    fn write1Thunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Spi = @ptrCast(@alignCast(ctx));
        self.write(1, address -% base1, width, value);
    }

    fn readLive(self: *Spi, slot: u1, off: u32, width: u3) u32 {
        if (width == 0 or off >= win_size) return 0;
        const val = self.read(slot, off, width);
        if (off == ofs.spdr) self.channels[slot].spsr &= ~spsr_bit.sprf;
        return val;
    }

    pub fn read(self: *const Spi, slot: u1, off: u32, width: u3) u32 {
        if (width == 0 or off >= win_size) return 0;
        const ch = &self.channels[slot];
        if (off >= ofs.spcmd0 and off < ofs.spcmd0 + 16) {
            const idx = (off - ofs.spcmd0) / 2;
            const v = ch.spcmd[idx];
            return cutWidth(if ((off & 1) != 0) v >> 8 else v, width);
        }
        const val: u32 = switch (off) {
            ofs.spcr => ch.spcr,
            ofs.sslp => ch.sslp,
            ofs.sppcr => ch.sppcr,
            ofs.spsr => ch.spsr,
            ofs.spdr => ch.spdr_rx,
            ofs.spscr => ch.spscr,
            ofs.spssr => ch.spssr,
            ofs.spbr => ch.spbr,
            ofs.spdcr => ch.spdcr,
            ofs.spckd => ch.spckd,
            ofs.sslnd => ch.sslnd,
            ofs.spnd => ch.spnd,
            ofs.spcr2 => ch.spcr2,
            ofs.spdcr2 => ch.spdcr2,
            ofs.spcr3 => ch.spcr3,
            else => 0,
        };
        return cutWidth(val, width);
    }

    pub fn write(self: *Spi, slot: u1, off: u32, width: u3, value: u32) void {
        if (width == 0 or off >= win_size) return;
        const ch = &self.channels[slot];
        if (off >= ofs.spcmd0 and off < ofs.spcmd0 + 16) {
            ch.spcmd[(off - ofs.spcmd0) / 2] = @truncate(value);
            return;
        }
        if (off == ofs.spdr) {
            self.writeSpdr(slot, width, value);
            return;
        }
        writeCtrlReg(ch, off, @truncate(value));
    }

    fn writeSpdr(self: *Spi, slot: u1, width: u3, value: u32) void {
        const ch = &self.channels[slot];
        if (!ch.enabled()) {
            ch.refused +|= 1;
            return;
        }
        ch.spdr_rx = ch.exchangeFrame(value, width);
        ch.frames +|= 1;
        ch.spsr |= spsr_bit.sprf | spsr_bit.sptef;
        const rxi = if (slot == 0) ra4_events.id.spi0_rxi else ra4_events.id.spi1_rxi;
        const txi = if (slot == 0) ra4_events.id.spi0_txi else ra4_events.id.spi1_txi;
        const tei = if (slot == 0) ra4_events.id.spi0_tei else ra4_events.id.spi1_tei;
        if ((ch.spcr & spcr_bit.sprie) != 0) self.due.push(rxi);
        if ((ch.spcr & spcr_bit.sptie) != 0) self.due.push(txi);
        if ((ch.spcr2 & (1 << 2)) != 0) self.due.push(tei);
    }
};

fn writeCtrlReg(ch: *Channel, off: u32, byte: u8) void {
    switch (off) {
        ofs.spcr => ch.spcr = byte,
        ofs.sslp => ch.sslp = byte & 0x0F,
        ofs.sppcr => ch.sppcr = byte & 0x33,
        ofs.spsr => ch.spsr = (ch.spsr & (byte | spsr_bit.sptef)) & 0xFF,
        ofs.spscr => ch.spscr = byte & 0x07,
        ofs.spbr => ch.spbr = byte,
        ofs.spdcr => ch.spdcr = byte,
        ofs.spckd => ch.spckd = byte & 0x07,
        ofs.sslnd => ch.sslnd = byte & 0x07,
        ofs.spnd => ch.spnd = byte & 0x07,
        ofs.spcr2 => ch.spcr2 = byte,
        ofs.spdcr2 => ch.spdcr2 = byte & 0x81,
        ofs.spcr3 => ch.spcr3 = byte,
        else => {},
    }
}

fn cutWidth(val: u32, width: u3) u32 {
    return switch (width) {
        1 => val & 0xFF,
        2 => val & 0xFFFF,
        else => val,
    };
}

test "RA4T1 RSPI0 loopback exchanges frames and raises RXI/TXI/TEI events" {
    var spi = Spi.init();
    const b0 = spi.block0();
    b0.writeFn(b0.context, base0 + ofs.sppcr, 1, 0x02); // SPLP2 normal loopback
    b0.writeFn(b0.context, base0 + ofs.spcr2, 1, 0x04); // SPIIE
    b0.writeFn(b0.context, base0 + ofs.spcr, 1, 0xE8); // SPRIE | SPE | SPTIE | MSTR
    b0.writeFn(b0.context, base0 + ofs.spdr, 1, 0x5A);

    try std.testing.expectEqual(@as(u32, 0xA0), b0.readFn(b0.context, base0 + ofs.spsr, 1) & 0xA0);
    try std.testing.expectEqual(@as(u32, 0x5A), b0.readFn(b0.context, base0 + ofs.spdr, 1));
    try std.testing.expectEqual(@as(u32, 0x20), b0.readFn(b0.context, base0 + ofs.spsr, 1) & 0xA0);
    try std.testing.expectEqualSlices(
        u16,
        &.{ ra4_events.id.spi0_rxi, ra4_events.id.spi0_txi, ra4_events.id.spi0_tei },
        spi.takeEvents().slice(),
    );
}
