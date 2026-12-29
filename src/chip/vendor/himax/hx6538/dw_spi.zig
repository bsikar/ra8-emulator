//! Synopsys DesignWare APB SSI / SPI controllers (`SPI0..1`) for the Himax HX6538.
//!
//! Bases (`WE2_device_addr.h`):
//!   SPI0 (SSPI host): 0x5080_0000 (IRQ 105)
//!   SPI1:             0x5081_0000 (IRQ 106)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");
const spi = @import("../../../periph/spi/spi.zig");

pub const channel_count: usize = 2;
pub const window_size: u32 = 0x1000;
const rx_capacity: usize = 32;

pub const bases = [channel_count]u32{ 0x5080_0000, 0x5081_0000 };
pub const irqs = [channel_count]u16{ 105, 106 };

pub const regs = struct {
    pub const ctrlr0: u32 = 0x00;
    pub const ctrlr1: u32 = 0x04;
    pub const ssienr: u32 = 0x08;
    pub const mwcr: u32 = 0x0C;
    pub const ser: u32 = 0x10;
    pub const baudr: u32 = 0x14;
    pub const txftlr: u32 = 0x18;
    pub const rxftlr: u32 = 0x1C;
    pub const txflr: u32 = 0x20;
    pub const rxflr: u32 = 0x24;
    pub const sr: u32 = 0x28;
    pub const imr: u32 = 0x2C;
    pub const isr: u32 = 0x30;
    pub const risr: u32 = 0x34;
    pub const icr: u32 = 0x48;
    pub const dmacr: u32 = 0x4C;
    pub const dmatdlr: u32 = 0x50;
    pub const dmardlr: u32 = 0x54;
    pub const idr: u32 = 0x58;
    pub const version: u32 = 0x5C;
    pub const dr_base: u32 = 0x60;
    pub const dr_end: u32 = 0xA0;
};

pub const bits = struct {
    pub const ctrlr0_srl: u32 = 1 << 11;
    pub const sr_tfnf: u32 = 1 << 1;
    pub const sr_tfe: u32 = 1 << 2;
    pub const sr_rfne: u32 = 1 << 3;
    pub const sr_rff: u32 = 1 << 4;
    pub const int_txeis: u32 = 1 << 0;
    pub const int_rxfis: u32 = 1 << 4;
    pub const idr_reset: u32 = 0x5555_0100;
    pub const version_reset: u32 = 0x3430_322A;
};

pub const Channel = struct {
    ctrlr0: u32 = 0x07,
    ctrlr1: u32 = 0,
    ssienr: u32 = 0,
    mwcr: u32 = 0,
    ser: u32 = 0,
    baudr: u32 = 0,
    txftlr: u32 = 0,
    rxftlr: u32 = 0,
    imr: u32 = 0,
    dmacr: u32 = 0,
    dmatdlr: u32 = 0,
    dmardlr: u32 = 0,
    rx_buf: [rx_capacity]u32 = @splat(0),
    rx_head: usize = 0,
    rx_len: usize = 0,
    frames: u64 = 0,
    device: ?spi.Device = null,

    pub fn block(self: *Channel, index: usize) registry.Block {
        return .{
            .name = "hx_spi",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }

    pub fn risrReg(self: *const Channel) u32 {
        if ((self.ssienr & 1) == 0) return 0;
        var v: u32 = bits.int_txeis;
        if (self.rx_len > self.rxftlr) v |= bits.int_rxfis;
        return v;
    }

    pub fn irqAsserted(self: *const Channel) bool {
        return (self.risrReg() & self.imr) != 0;
    }

    fn statusReg(self: *const Channel) u32 {
        var v: u32 = bits.sr_tfnf | bits.sr_tfe;
        if (self.rx_len > 0) v |= bits.sr_rfne;
        if (self.rx_len >= rx_capacity) v |= bits.sr_rff;
        return v;
    }

    fn pushRx(self: *Channel, word: u32) void {
        if (self.rx_len >= rx_capacity) return;
        self.rx_buf[(self.rx_head + self.rx_len) % rx_capacity] = word;
        self.rx_len += 1;
    }

    fn popRx(self: *Channel) u32 {
        if (self.rx_len == 0) return 0;
        const v = self.rx_buf[self.rx_head];
        self.rx_head = (self.rx_head + 1) % rx_capacity;
        self.rx_len -= 1;
        return v;
    }

    fn isDataReg(offset: u32) bool {
        return offset >= regs.dr_base and offset < regs.dr_end;
    }

    pub fn read(self: *Channel, offset: u32) u32 {
        if (isDataReg(offset)) return self.popRx();
        return self.peek(offset);
    }

    pub fn peek(self: *const Channel, offset: u32) u32 {
        if (isDataReg(offset)) return if (self.rx_len > 0) self.rx_buf[self.rx_head] else 0;
        return switch (offset) {
            regs.ctrlr0 => self.ctrlr0,
            regs.ctrlr1 => self.ctrlr1,
            regs.ssienr => self.ssienr,
            regs.mwcr => self.mwcr,
            regs.ser => self.ser,
            regs.baudr => self.baudr,
            regs.txftlr => self.txftlr,
            regs.rxftlr => self.rxftlr,
            regs.txflr => 0,
            regs.rxflr => @intCast(self.rx_len),
            else => self.peekTail(offset),
        };
    }

    fn peekTail(self: *const Channel, offset: u32) u32 {
        return switch (offset) {
            regs.sr => self.statusReg(),
            regs.imr => self.imr,
            regs.isr => self.risrReg() & self.imr,
            regs.risr => self.risrReg(),
            regs.dmacr => self.dmacr,
            regs.dmatdlr => self.dmatdlr,
            regs.dmardlr => self.dmardlr,
            regs.idr => bits.idr_reset,
            regs.version => bits.version_reset,
            else => 0,
        };
    }

    pub fn write(self: *Channel, offset: u32, value: u32) void {
        if (isDataReg(offset)) return self.exchangeWord(value);
        switch (offset) {
            regs.ctrlr0 => self.ctrlr0 = value,
            regs.ctrlr1 => self.ctrlr1 = value & 0xFFFF,
            regs.ssienr => self.writeEnable(value),
            regs.mwcr => self.mwcr = value,
            regs.ser => self.ser = value,
            regs.baudr => self.baudr = value & 0xFFFF,
            regs.txftlr => self.txftlr = value & 0xFF,
            regs.rxftlr => self.rxftlr = value & 0xFF,
            regs.imr => self.imr = value & 0x3F,
            regs.dmacr => self.dmacr = value & 0x3,
            regs.dmatdlr => self.dmatdlr = value & 0xFF,
            regs.dmardlr => self.dmardlr = value & 0xFF,
            else => {},
        }
    }

    fn writeEnable(self: *Channel, value: u32) void {
        self.ssienr = value & 1;
        if (self.ssienr == 0) {
            self.rx_head = 0;
            self.rx_len = 0;
        }
    }

    fn exchangeWord(self: *Channel, value: u32) void {
        if ((self.ssienr & 1) == 0) return;
        const tx: u8 = @truncate(value);
        const rx: u32 = if ((self.ctrlr0 & bits.ctrlr0_srl) != 0)
            tx
        else if (self.device) |dev|
            dev.exchange(tx)
        else
            0xFF;
        self.pushRx(rx);
        self.frames +%= 1;
    }
};

pub const Bank = struct {
    channels: [channel_count]Channel = @splat(.{}),
};

fn offsetOf(address: u32) ?u32 {
    for (bases) |base| {
        if (address >= base and address < base + window_size) return address - base;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.read(lanes.word(off)), lanes.lane(off), width);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.peek(lanes.word(off)), lanes.lane(off), width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return;
    const woff = lanes.word(off);
    self.write(woff, lanes.merge(self.peek(woff), lanes.lane(off), width, value));
}

test "HX6538 DW-SPI supports loopback, attached device exchange, and RX FIFO IRQ" {
    const XorDev = struct {
        fn exchange(_: *anyopaque, b: u8) u8 {
            return b ^ 0xA5;
        }
    };
    var ch: Channel = .{};
    var dummy: u8 = 0;
    ch.write(regs.ctrlr0, bits.ctrlr0_srl);
    ch.write(regs.ssienr, 1);
    ch.write(regs.dr_base, 0x5C);
    try std.testing.expectEqual(@as(u32, 0x5C), ch.read(regs.dr_base));

    ch.write(regs.ctrlr0, 0x07);
    ch.device = .{ .context = &dummy, .exchangeFn = XorDev.exchange };
    ch.write(regs.imr, bits.int_rxfis);
    try std.testing.expect(!ch.irqAsserted());
    ch.write(regs.dr_base, 0xF0);
    try std.testing.expect(ch.irqAsserted());
    try std.testing.expectEqual(@as(u32, 0x55), ch.read(regs.dr_base));
    try std.testing.expect(!ch.irqAsserted());
    try std.testing.expectEqual(@as(u64, 2), ch.frames);
}
