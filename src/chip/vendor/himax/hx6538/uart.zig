//! DesignWare APB UART (`UART0..2`) for the Himax HX6538 (`WE2_device_addr.h`).
//!
//! Base addresses (Secure / Non-secure bit-28):
//!   UART0: 0x5400_3000 / 0x4400_3000 (IRQ 90) - console UART on Grove Vision AI V2
//!   UART1: 0x5200_0000 / 0x4200_0000 (IRQ 91)
//!   UART2: 0x5400_4000 / 0x4400_4000 (IRQ 95)
const std = @import("std");

const registry = @import("../../../periph/registry.zig");
const sci_line = @import("../../../periph/sci/line.zig");

const chip_root = @import("../../../root.zig");

pub const channel_count: usize = 3;
const window_size: u32 = 0x1000;
const rx_capacity: usize = 64;

pub const bases = [channel_count]u32{ 0x5400_3000, 0x5200_0000, 0x5400_4000 };
pub const irqs = [channel_count]u16{ 90, 91, 95 };

pub const regs = struct {
    const rbr_thr_dll: u32 = 0x00;
    const ier_dlh: u32 = 0x04;
    const iir_fcr: u32 = 0x08;
    const lcr: u32 = 0x0C;
    const mcr: u32 = 0x10;
    pub const lsr: u32 = 0x14;
    pub const msr: u32 = 0x18;
    pub const scr: u32 = 0x1C;
    const usr: u32 = 0x7C;
    const srr: u32 = 0x88;
    const dlf: u32 = 0xC0;
    const cpr: u32 = 0xF4;
    const ucv: u32 = 0xFC;
};

pub const bits = struct {
    const lcr_dlab: u32 = 0x80;
    const mcr_loop: u32 = 0x10;
    const ier_erbfi: u32 = 0x01;
    const ier_etbei: u32 = 0x02;
    pub const lsr_dr: u32 = 0x01;
    const lsr_tx_empty: u32 = 0x60; // THRE | TEMT
    const usr_tfnf: u32 = 0x02;
    const usr_tfe: u32 = 0x04;
    const usr_rfne: u32 = 0x08;
    const cpr_reset: u32 = 0x0001_0422;
    const ucv_reset: u32 = 0x3430_332A;
};

pub const Uart = struct {
    dll: u8 = 0,
    dlh: u8 = 0,
    dlf: u8 = 0,
    ier: u32 = 0,
    fcr: u32 = 0,
    lcr: u32 = 0,
    mcr: u32 = 0,
    scr: u32 = 0,
    tx_count: u64 = 0,
    tx_irq_latched: bool = false,
    rx_buf: [rx_capacity]u8 = @splat(0),
    rx_head: usize = 0,
    rx_len: usize = 0,
    console: ?*sci_line.Line = null,

    pub fn block(self: *Uart, index: usize) registry.Block {
        return .{
            .name = "hx_uart",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }

    pub fn pushRx(self: *Uart, byte: u8) void {
        if (self.rx_len >= rx_capacity) return;
        const tail = (self.rx_head + self.rx_len) % rx_capacity;
        self.rx_buf[tail] = byte;
        self.rx_len += 1;
    }

    pub fn read(self: *Uart, offset: u32) u32 {
        return switch (offset) {
            regs.rbr_thr_dll => self.readRbrOrDll(),
            regs.ier_dlh => if (self.dlab()) self.dlh else self.ier,
            regs.iir_fcr => self.readIir(),
            else => self.peek(offset),
        };
    }

    pub fn peek(self: *const Uart, offset: u32) u32 {
        return switch (offset) {
            regs.rbr_thr_dll => if (self.dlab()) self.dll else if (self.rx_len != 0) self.rx_buf[self.rx_head] else 0,
            regs.ier_dlh => if (self.dlab()) self.dlh else self.ier,
            regs.iir_fcr => self.peekIir(),
            regs.lcr => self.lcr,
            regs.mcr => self.mcr,
            regs.lsr => bits.lsr_tx_empty | @as(u32, @intFromBool(self.rx_len != 0)),
            regs.msr => 0xB0,
            regs.scr => self.scr,
            regs.usr => bits.usr_tfnf | bits.usr_tfe | (if (self.rx_len != 0) bits.usr_rfne else 0),
            regs.dlf => self.dlf,
            regs.cpr => bits.cpr_reset,
            regs.ucv => bits.ucv_reset,
            else => 0,
        };
    }

    pub fn write(self: *Uart, offset: u32, value: u32) void {
        switch (offset) {
            regs.rbr_thr_dll => self.writeThrOrDll(value),
            regs.ier_dlh => self.writeIerOrDlh(value),
            regs.iir_fcr => self.writeFcr(value),
            regs.lcr => self.lcr = value & 0xFF,
            regs.mcr => self.mcr = value & 0xFF,
            regs.scr => self.scr = value & 0xFF,
            regs.srr => self.writeSrr(value),
            regs.dlf => self.dlf = @truncate(value),
            else => {},
        }
    }

    pub fn irqAsserted(self: *const Uart) bool {
        const rx_hit = (self.ier & bits.ier_erbfi != 0) and self.rx_len != 0;
        const tx_hit = (self.ier & bits.ier_etbei != 0) and self.tx_irq_latched;
        return rx_hit or tx_hit;
    }

    fn dlab(self: *const Uart) bool {
        return (self.lcr & bits.lcr_dlab) != 0;
    }

    fn readRbrOrDll(self: *Uart) u32 {
        if (self.dlab()) return self.dll;
        if (self.rx_len == 0) return 0;
        const byte = self.rx_buf[self.rx_head];
        self.rx_head = (self.rx_head + 1) % rx_capacity;
        self.rx_len -= 1;
        return byte;
    }

    fn writeThrOrDll(self: *Uart, value: u32) void {
        if (self.dlab()) {
            self.dll = @truncate(value);
            return;
        }
        const ch: u8 = @truncate(value);
        self.tx_count +|= 1;
        self.tx_irq_latched = true;
        if (self.mcr & bits.mcr_loop != 0) {
            self.pushRx(ch);
            return;
        }
        if (self.console) |line| line.feed(ch);
    }

    fn writeIerOrDlh(self: *Uart, value: u32) void {
        if (self.dlab()) {
            self.dlh = @truncate(value);
            return;
        }
        const prev = self.ier;
        self.ier = value & 0x0F;
        if (prev & bits.ier_etbei == 0 and self.ier & bits.ier_etbei != 0) self.tx_irq_latched = true;
        if (self.ier & bits.ier_etbei == 0) self.tx_irq_latched = false;
    }

    fn writeFcr(self: *Uart, value: u32) void {
        self.fcr = value & 0xFF;
        if (value & 0x02 != 0) {
            self.rx_head = 0;
            self.rx_len = 0;
        }
        if (value & 0x04 != 0) self.tx_irq_latched = (self.ier & bits.ier_etbei) != 0;
    }

    fn writeSrr(self: *Uart, value: u32) void {
        if (value & 0x01 != 0) {
            const line = self.console;
            const count = self.tx_count;
            self.* = .{ .console = line, .tx_count = count };
            return;
        }
        if (value & 0x02 != 0) {
            self.rx_head = 0;
            self.rx_len = 0;
        }
        if (value & 0x04 != 0) {
            self.tx_irq_latched = (self.ier & bits.ier_etbei) != 0;
        }
    }

    fn readIir(self: *Uart) u32 {
        const out = self.peekIir();
        if (out & 0x0F == 0x02) self.tx_irq_latched = false;
        return out;
    }

    fn peekIir(self: *const Uart) u32 {
        const fifo: u32 = if (self.fcr & 1 != 0) 0xC0 else 0;
        if ((self.ier & bits.ier_erbfi != 0) and self.rx_len != 0) return fifo | 0x04;
        if ((self.ier & bits.ier_etbei != 0) and self.tx_irq_latched) return fifo | 0x02;
        return fifo | 0x01;
    }
};

pub const Bank = struct {
    channels: [channel_count]Uart = @splat(.{}),
};

fn indexFor(address: u32) ?usize {
    for (bases, 0..) |base, idx| {
        if (address >= base and address < base + window_size) return idx;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    if (width == 0) return 0;
    const ch: *Uart = @ptrCast(@alignCast(context));
    const idx = indexFor(address) orelse return 0;
    return ch.read(address - bases[idx]);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    if (width == 0) return 0;
    const ch: *const Uart = @ptrCast(@alignCast(context));
    const idx = indexFor(address) orelse return 0;
    return ch.peek(address - bases[idx]);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    if (width == 0) return;
    const ch: *Uart = @ptrCast(@alignCast(context));
    const idx = indexFor(address) orelse return;
    ch.write(address - bases[idx], value);
}

const test_sci_line = chip_root.periph.sci.line;

const uart = @This();

test "DW APB UART exposes CPR/LSR/DLAB, emits TX lines to console, and supports loopback RX" {
    var line: test_sci_line.Line = .{};
    var ch: uart.Uart = .{ .console = &line };

    try std.testing.expectEqual(uart.bits.cpr_reset, ch.read(uart.regs.cpr));
    try std.testing.expectEqual(uart.bits.lsr_tx_empty, ch.read(uart.regs.lsr));

    ch.write(uart.regs.lcr, uart.bits.lcr_dlab | 0x03);
    ch.write(uart.regs.rbr_thr_dll, 0x0D);
    ch.write(uart.regs.ier_dlh, 0x00);
    try std.testing.expectEqual(@as(u32, 0x0D), ch.read(uart.regs.rbr_thr_dll));
    ch.write(uart.regs.lcr, 0x03);

    for ("hx6538-ok\n") |b| {
        ch.write(uart.regs.rbr_thr_dll, b);
    }
    try std.testing.expectEqual(@as(u32, 1), line.lines);
    try std.testing.expectEqualStrings("hx6538-ok", line.slice());

    // Loopback + ERBFI interrupt
    ch.write(uart.regs.mcr, uart.bits.mcr_loop);
    ch.write(uart.regs.ier_dlh, uart.bits.ier_erbfi);
    ch.write(uart.regs.rbr_thr_dll, 'A');
    try std.testing.expect(ch.irqAsserted());
    try std.testing.expectEqual(@as(u32, 0x04), ch.read(uart.regs.iir_fcr) & 0x0F);
    try std.testing.expectEqual(@as(u32, 'A'), ch.read(uart.regs.rbr_thr_dll));
    try std.testing.expect(!ch.irqAsserted());
}

test "SRR RFR resets RX FIFO independently without resetting UART control registers" {
    var ch = uart.Uart{};
    ch.write(uart.regs.lcr, 0x03);
    ch.pushRx('A');
    ch.pushRx('B');
    try std.testing.expectEqual(@as(usize, 2), ch.rx_len);
    ch.write(0x88, 0x02); // SRR.RFR only
    try std.testing.expectEqual(@as(usize, 0), ch.rx_len);
    try std.testing.expectEqual(@as(u32, 0x03), ch.lcr);
}

test "hx6538 uart block maps all three bases, guards width zero, and keeps peek non-destructive" {
    var bank: uart.Bank = .{};
    for (uart.bases, 0..) |base, idx| {
        const blk = bank.channels[idx].block(idx);
        try std.testing.expectEqual(base, blk.base);
        blk.writeFn(blk.context, base + uart.regs.scr, 4, 0x50 + @as(u32, @intCast(idx)));
        try std.testing.expectEqual(@as(u32, 0x50 + @as(u32, @intCast(idx))), blk.readFn(blk.context, base + uart.regs.scr, 4));
    }

    const ch = &bank.channels[0];
    const blk = ch.block(0);
    const base = uart.bases[0];
    const peek = blk.peekFn orelse return error.MissingPeekFn;
    ch.pushRx('Z');

    // Width-0 read/peek/write must not pop RX FIFO or increment tx_count.
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, base, 0));
    try std.testing.expectEqual(@as(u32, 0), peek(blk.context, base, 0));
    blk.writeFn(blk.context, base, 0, 'X');
    try std.testing.expectEqual(@as(usize, 1), ch.rx_len);
    try std.testing.expectEqual(@as(u64, 0), ch.tx_count);

    // Peek does not pop RX; read pops RX; out-of-window address is ignored.
    try std.testing.expectEqual(@as(u32, 'Z'), peek(blk.context, base, 4));
    try std.testing.expectEqual(@as(usize, 1), ch.rx_len);
    try std.testing.expectEqual(@as(u32, 'Z'), blk.readFn(blk.context, base, 4));
    try std.testing.expectEqual(@as(usize, 0), ch.rx_len);
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, 0x1000_0000, 4));
    blk.writeFn(blk.context, 0x1000_0000, 4, 'Q');
    try std.testing.expectEqual(@as(u64, 0), ch.tx_count);
}

test "hx6538 uart pushRx wraps ring buffer, drops at capacity, and FCR manages FIFO and resets" {
    var ch: uart.Uart = .{};
    // Advance head partway to exercise ring wraparound.
    for (0..20) |i| {
        ch.pushRx(@intCast(i));
    }
    for (0..20) |i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), ch.read(0x00));
    }
    try std.testing.expectEqual(@as(u32, 0), ch.read(0x00));

    // Fill all 64 slots + attempt overflow push (must be dropped).
    for (0..64) |i| {
        ch.pushRx(@intCast(100 + i));
    }
    ch.pushRx(0xEE);
    try std.testing.expectEqual(@as(usize, 64), ch.rx_len);
    try std.testing.expect((ch.peek(uart.regs.lsr) & uart.bits.lsr_dr) != 0);
    try std.testing.expect((ch.peek(0x7C) & 0x08) != 0);
    try std.testing.expectEqual(@as(u32, 100), ch.read(0x00));

    // FCR FIFO enable sets IIR[7:6] = 0xC0; FCR bit 1 clears RX FIFO; bit 2 re-arms TX IRQ if ETBEI set.
    ch.write(0x04, 0x02); // IER.ETBEI
    _ = ch.read(0x08); // clear tx_irq_latched
    try std.testing.expect(!ch.irqAsserted());
    ch.write(0x08, 0x07); // FIFO enable + RX reset + TX reset
    try std.testing.expectEqual(@as(usize, 0), ch.rx_len);
    try std.testing.expectEqual(@as(u32, 0xC2), ch.peek(0x08));
    try std.testing.expect(ch.irqAsserted());
}

test "hx6538 uart IER ETBEI and IIR enforce RX-over-TX priority and clear latched TX IRQ on read only" {
    var ch: uart.Uart = .{};
    // Idle IIR = 0x01; enabling ETBEI latches TX IRQ (0x02).
    try std.testing.expectEqual(@as(u32, 0x01), ch.peek(0x08));
    ch.write(0x04, 0x03); // ERBFI | ETBEI
    try std.testing.expect(ch.irqAsserted());
    try std.testing.expectEqual(@as(u32, 0x02), ch.peek(0x08));

    // With RX data present, RX (0x04) takes priority over TX (0x02) and reading IIR does not clear TX latch.
    ch.pushRx('R');
    try std.testing.expectEqual(@as(u32, 0x04), ch.read(0x08));
    try std.testing.expect(ch.tx_irq_latched);
    try std.testing.expectEqual(@as(u32, 'R'), ch.read(0x00));

    // Peek preserves TX latch; reading IIR clears it.
    try std.testing.expectEqual(@as(u32, 0x02), ch.peek(0x08));
    try std.testing.expect(ch.tx_irq_latched);
    try std.testing.expectEqual(@as(u32, 0x02), ch.read(0x08));
    try std.testing.expect(!ch.tx_irq_latched);
    try std.testing.expectEqual(@as(u32, 0x01), ch.read(0x08));

    // Disabling ETBEI clears TX latch even after a transmit.
    ch.write(0x00, 'T');
    try std.testing.expect(ch.tx_irq_latched);
    ch.write(0x04, 0x00);
    try std.testing.expect(!ch.tx_irq_latched);
}

test "hx6538 uart SRR resets preserve console and tx_count, exposes DLAB/DLF/SCR/MSR/UCV, and saturates tx_count" {
    var line: test_sci_line.Line = .{};
    var ch: uart.Uart = .{ .console = &line };

    // DLAB exposes DLL/DLH; DLF/SCR/MSR/UCV and unmapped offsets work as specified.
    ch.write(0x0C, 0x83);
    ch.write(0x00, 0x12);
    ch.write(0x04, 0x34);
    try std.testing.expectEqual(@as(u32, 0x12), ch.peek(0x00));
    try std.testing.expectEqual(@as(u32, 0x34), ch.read(0x04));
    ch.write(0x0C, 0x03);
    ch.write(0xC0, 0x09);
    ch.write(uart.regs.scr, 0x15A);
    try std.testing.expectEqual(@as(u32, 0x09), ch.read(0xC0));
    try std.testing.expectEqual(@as(u32, 0x5A), ch.read(uart.regs.scr));
    try std.testing.expectEqual(@as(u32, 0xB0), ch.read(uart.regs.msr));
    try std.testing.expectEqual(@as(u32, 0x3430_332A), ch.read(0xFC));
    try std.testing.expectEqual(@as(u32, 0), ch.read(0x40));

    // SRR.XFR re-arms TX latch when ETBEI is set.
    ch.write(0x04, 0x02);
    _ = ch.read(0x08);
    ch.write(0x88, 0x04);
    try std.testing.expect(ch.tx_irq_latched);

    // tx_count saturates at maxInt(u64) and survives SRR.UR reset alongside console pointer.
    ch.tx_count = std.math.maxInt(u64);
    ch.write(0x00, 'A');
    try std.testing.expectEqual(std.math.maxInt(u64), ch.tx_count);
    ch.write(0x88, 0x01); // SRR.UR full reset
    try std.testing.expectEqual(std.math.maxInt(u64), ch.tx_count);
    try std.testing.expect(ch.console == &line);
    try std.testing.expectEqual(@as(u32, 0), ch.lcr);
    try std.testing.expectEqual(@as(u32, 0), ch.ier);
    try std.testing.expectEqual(@as(u32, 0), ch.scr);
}
