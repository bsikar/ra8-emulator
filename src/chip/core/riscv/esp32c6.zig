//! Minimal ESP32-C6 co-processor peripheral & SPI/SDIO target transport model
//! wired via `bus.Bus` (RA8EMU-1467).
//!
//! Exposes SRAM plus four compact MMIO blocks to the RV32IMC core:
//! - UART0 (`0x6000_0000`): diagnostic TX ring buffer.
//! - SPI/SDIO Target Transport (`0x6000_3000`): bidirectional packet queues
//!   and doorbell IRQs between the RA8 host and ESP32-C6 RV32IMC target.
//! - SYSTIMER (`0x6000_A000`): 64-bit counter + compare alarm driving MTIP.
//! - INTC (`0x600C_2000`): external/software interrupt aggregation driving MEIP.
const std = @import("std");

const bus = @import("bus.zig");
const cpu_mod = @import("cpu.zig");
const csr = @import("csr.zig");

pub const map = struct {
    pub const sram_base: u32 = 0x4080_0000;
    const uart0_base: u32 = 0x6000_0000;
    const uart0_end: u32 = 0x6000_1000;
    const transport_base: u32 = 0x6000_3000;
    const transport_end: u32 = 0x6000_4000;
    const systimer_base: u32 = 0x6000_A000;
    const systimer_end: u32 = 0x6000_B000;
    const intc_base: u32 = 0x600C_2000;
    const intc_end: u32 = 0x600C_3000;
};

/// SPI/SDIO Target Transport register offsets from `map.transport_base`.
const transport_reg = struct {
    pub const ctrl: u32 = 0x00;
    pub const status: u32 = 0x04;
    pub const rx_len: u32 = 0x08;
    const rx_data: u32 = 0x0C;
    const tx_len: u32 = 0x10;
    const tx_data: u32 = 0x14;
    const tx_commit: u32 = 0x18;
    const irq_ena: u32 = 0x1C;
    const irq_clr: u32 = 0x20;
    const sdio_meta: u32 = 0x24;
};

const status_bits = struct {
    const rx_ready: u32 = 1 << 0;
    const tx_empty: u32 = 1 << 1;
    const tx_full: u32 = 1 << 2;
    const mode_sdio: u32 = 1 << 3;
    const host_irq: u32 = 1 << 4;
    const rx_irq: u32 = 1 << 5;
};

const systimer_reg = struct {
    const count_lo: u32 = 0x00;
    const count_hi: u32 = 0x04;
    const cmp_lo: u32 = 0x08;
    const cmp_hi: u32 = 0x0C;
    pub const ctrl: u32 = 0x10;
    const int_clr: u32 = 0x14;
};

const TransportMode = enum(u1) { spi_target = 0, sdio_target = 1 };
const TransportError = error{QueueFull};

const fifo_capacity: usize = 512;
const uart_capacity: usize = 256;

const ByteRing = struct {
    buf: [fifo_capacity]u8 = @splat(0),
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,

    fn clear(self: *ByteRing) void {
        self.head = 0;
        self.tail = 0;
        self.count = 0;
    }

    fn push(self: *ByteRing, byte: u8) bool {
        if (self.count >= fifo_capacity) return false;
        self.buf[self.tail] = byte;
        self.tail = (self.tail + 1) % fifo_capacity;
        self.count += 1;
        return true;
    }

    fn pop(self: *ByteRing) ?u8 {
        if (self.count == 0) return null;
        const val = self.buf[self.head];
        self.head = (self.head + 1) % fifo_capacity;
        self.count -= 1;
        return val;
    }
};

/// Minimal ESP32-C6 co-processor peripheral & transport model.
pub const Esp32C6 = struct {
    sram: bus.SliceRam,
    mode: TransportMode = .spi_target,
    enabled: bool = true,
    rx_fifo: ByteRing = .{},
    tx_staging: [fifo_capacity]u8 = @splat(0),
    tx_staging_len: usize = 0,
    tx_committed: [fifo_capacity]u8 = @splat(0),
    tx_committed_len: usize = 0,
    rx_irq_ena: bool = true,
    rx_irq_pending: bool = false,
    host_irq_pending: bool = false,
    sdio_meta: u32 = 0,
    frames_rx: u64 = 0,
    frames_tx: u64 = 0,

    uart_tx: [uart_capacity]u8 = @splat(0),
    uart_tx_len: usize = 0,

    sys_count: u64 = 0,
    sys_cmp: u64 = 0,
    sys_enabled: bool = false,
    sys_irq_ena: bool = false,
    sys_irq_pending: bool = false,

    intc_enable: u32 = 0xFFFF_FFFF,
    intc_sw_pending: bool = false,

    pub fn init(sram_slice: []u8) Esp32C6 {
        return .{ .sram = .{ .base = map.sram_base, .data = sram_slice } };
    }

    pub fn busView(self: *Esp32C6) bus.Bus {
        return .{
            .context = self,
            .read8Fn = read8,
            .read16Fn = read16,
            .read32Fn = read32,
            .write8Fn = write8,
            .write16Fn = write16,
            .write32Fn = write32,
        };
    }

    fn enqueueRx(self: *Esp32C6, data: []const u8) TransportError!void {
        if (data.len > fifo_capacity - self.rx_fifo.count) return error.QueueFull;
        for (data) |b| {
            _ = self.rx_fifo.push(b);
        }
        self.frames_rx += 1;
        if (data.len > 0) self.rx_irq_pending = true;
    }

    /// Host (RA8 host) sends a frame to ESP32-C6 over SPI target.
    pub fn hostSendSpiFrame(self: *Esp32C6, frame: []const u8) TransportError!void {
        self.mode = .spi_target;
        return self.enqueueRx(frame);
    }

    /// Host (RA8 host) performs a full-duplex SPI transaction.
    pub fn hostSpiTransfer(self: *Esp32C6, tx: []const u8, rx: []u8) TransportError!usize {
        if (tx.len > 0) try self.hostSendSpiFrame(tx);
        return self.hostReadFrame(rx);
    }

    /// Host (RA8 host) writes an SDIO CMD53 payload to `(func, reg_addr)`.
    fn hostSdioCmd53Write(self: *Esp32C6, func: u3, reg_addr: u17, data: []const u8) TransportError!void {
        self.mode = .sdio_target;
        self.sdio_meta = (@as(u32, func) << 24) | @as(u32, reg_addr);
        return self.enqueueRx(data);
    }

    /// Host (RA8 host) reads a committed C6 TX frame over SDIO CMD53.
    pub fn hostSdioCmd53Read(self: *Esp32C6, func: u3, reg_addr: u17, out: []u8) usize {
        self.mode = .sdio_target;
        self.sdio_meta = (@as(u32, func) << 24) | @as(u32, reg_addr);
        return self.hostReadFrame(out);
    }

    /// Drain committed C6->host frame into `out`, returning bytes copied.
    pub fn hostReadFrame(self: *Esp32C6, out: []u8) usize {
        if (out.len == 0 or self.tx_committed_len == 0) return 0;
        const n = @min(out.len, self.tx_committed_len);
        @memcpy(out[0..n], self.tx_committed[0..n]);
        const rem = self.tx_committed_len - n;
        if (rem > 0) {
            std.mem.copyForwards(u8, self.tx_committed[0..rem], self.tx_committed[n..self.tx_committed_len]);
        } else {
            self.host_irq_pending = false;
        }
        self.tx_committed_len = rem;
        return n;
    }

    /// Whether C6 has asserted its host doorbell IRQ (TX frame ready).
    pub fn hostIrqAsserted(self: Esp32C6) bool {
        return self.host_irq_pending;
    }

    /// Diagnostic UART0 output written by RV32IMC firmware.
    fn uartOutput(self: *const Esp32C6) []const u8 {
        return self.uart_tx[0..self.uart_tx_len];
    }

    /// Advance SYSTIMER by `cycles` and sync MTIP/MEIP/MSIP onto `cpu`.
    pub fn tick(self: *Esp32C6, cycles: u32, cpu: *cpu_mod.Cpu) void {
        if (self.sys_enabled) {
            self.sys_count +%= cycles;
            if (self.sys_irq_ena and self.sys_count >= self.sys_cmp) {
                self.sys_irq_pending = true;
            }
        }
        const timer_irq = self.sys_irq_pending and (self.intc_enable & 0b10) != 0;
        const ext_irq = self.rx_irq_pending and self.rx_irq_ena and (self.intc_enable & 0b01) != 0;
        if (timer_irq) cpu.csrs.mip |= csr.irq_bits.mtip else cpu.csrs.mip &= ~csr.irq_bits.mtip;
        if (ext_irq) cpu.csrs.mip |= csr.irq_bits.meip else cpu.csrs.mip &= ~csr.irq_bits.meip;
        const sw_irq = self.intc_sw_pending and (self.intc_enable & 0b100) != 0;
        if (sw_irq) cpu.csrs.mip |= csr.irq_bits.msip else cpu.csrs.mip &= ~csr.irq_bits.msip;
    }

    fn readMmio32(self: *Esp32C6, addr: u32) bus.BusError!u32 {
        if (inWin(addr, map.uart0_base, map.uart0_end)) {
            return if (addr == map.uart0_base + 4) @intCast(self.uart_tx_len) else 0;
        }
        if (inWin(addr, map.transport_base, map.transport_end)) {
            return self.readTransport(addr - map.transport_base);
        }
        if (addr >= map.systimer_base and addr < map.systimer_end) return self.readSystimer(addr - map.systimer_base);
        if (addr >= map.intc_base and addr < map.intc_end) return self.readIntc(addr - map.intc_base);
        return error.Unmapped;
    }

    fn writeMmio32(self: *Esp32C6, addr: u32, val: u32) bus.BusError!void {
        if (addr >= map.uart0_base and addr < map.uart0_end) {
            if (addr == map.uart0_base and self.uart_tx_len < uart_capacity) {
                self.uart_tx[self.uart_tx_len] = @truncate(val);
                self.uart_tx_len += 1;
            }
            return;
        }
        if (inWin(addr, map.transport_base, map.transport_end)) {
            return self.writeTransport(addr - map.transport_base, val);
        }
        if (inWin(addr, map.systimer_base, map.systimer_end)) {
            return self.writeSystimer(addr - map.systimer_base, val);
        }
        if (addr >= map.intc_base and addr < map.intc_end) return self.writeIntc(addr - map.intc_base, val);
        return error.Unmapped;
    }

    fn readTransport(self: *Esp32C6, off: u32) u32 {
        return switch (off) {
            transport_reg.ctrl => (@as(u32, @intFromBool(self.enabled))) |
                (@as(u32, @backingInt(self.mode)) << 1),
            transport_reg.status => self.transportStatus(),
            transport_reg.rx_len => @intCast(self.rx_fifo.count),
            transport_reg.rx_data => self.rx_fifo.pop() orelse 0,
            transport_reg.tx_len => @intCast(self.tx_staging_len),
            transport_reg.irq_ena => @intFromBool(self.rx_irq_ena),
            transport_reg.sdio_meta => self.sdio_meta,
            else => 0,
        };
    }

    fn transportStatus(self: Esp32C6) u32 {
        var s: u32 = 0;
        if (self.rx_fifo.count > 0) s |= status_bits.rx_ready;
        if (self.tx_staging_len == 0) s |= status_bits.tx_empty;
        if (self.tx_staging_len >= fifo_capacity) s |= status_bits.tx_full;
        if (self.mode == .sdio_target) s |= status_bits.mode_sdio;
        if (self.host_irq_pending) s |= status_bits.host_irq;
        if (self.rx_irq_pending) s |= status_bits.rx_irq;
        return s;
    }

    fn writeTransport(self: *Esp32C6, off: u32, val: u32) void {
        switch (off) {
            transport_reg.ctrl => {
                self.enabled = (val & 1) != 0;
                self.mode = if ((val & 2) != 0) .sdio_target else .spi_target;
                if ((val & 4) != 0) self.rx_fifo.clear();
                if ((val & 8) != 0) self.tx_staging_len = 0;
            },
            transport_reg.tx_data => {
                if (self.tx_staging_len < fifo_capacity) {
                    self.tx_staging[self.tx_staging_len] = @truncate(val);
                    self.tx_staging_len += 1;
                }
            },
            transport_reg.tx_commit => if (val != 0 and self.tx_staging_len > 0) {
                @memcpy(self.tx_committed[0..self.tx_staging_len], self.tx_staging[0..self.tx_staging_len]);
                self.tx_committed_len = self.tx_staging_len;
                self.tx_staging_len = 0;
                self.host_irq_pending = true;
                self.frames_tx += 1;
            },
            transport_reg.irq_ena => self.rx_irq_ena = (val & 1) != 0,
            transport_reg.irq_clr => if ((val & 1) != 0) {
                self.rx_irq_pending = false;
            },
            else => {},
        }
    }

    fn readSystimer(self: Esp32C6, off: u32) u32 {
        return switch (off) {
            systimer_reg.count_lo => @truncate(self.sys_count),
            systimer_reg.count_hi => @truncate(self.sys_count >> 32),
            systimer_reg.cmp_lo => @truncate(self.sys_cmp),
            systimer_reg.cmp_hi => @truncate(self.sys_cmp >> 32),
            systimer_reg.ctrl => (@as(u32, @intFromBool(self.sys_enabled))) |
                (@as(u32, @intFromBool(self.sys_irq_ena)) << 1) |
                (@as(u32, @intFromBool(self.sys_irq_pending)) << 2),
            else => 0,
        };
    }

    fn writeSystimer(self: *Esp32C6, off: u32, val: u32) void {
        switch (off) {
            systimer_reg.cmp_lo => self.sys_cmp = (self.sys_cmp & 0xFFFF_FFFF_0000_0000) | val,
            systimer_reg.cmp_hi => self.sys_cmp = (self.sys_cmp & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32),
            systimer_reg.ctrl => {
                self.sys_enabled = (val & 1) != 0;
                self.sys_irq_ena = (val & 2) != 0;
            },
            systimer_reg.int_clr => if ((val & 1) != 0) {
                self.sys_irq_pending = false;
            },
            else => {},
        }
    }

    fn readIntc(self: Esp32C6, off: u32) u32 {
        return switch (off) {
            0x00 => (@as(u32, @intFromBool(self.rx_irq_pending))) |
                (@as(u32, @intFromBool(self.sys_irq_pending)) << 1) |
                (@as(u32, @intFromBool(self.intc_sw_pending)) << 2),
            0x04 => self.intc_enable,
            else => 0,
        };
    }

    fn writeIntc(self: *Esp32C6, off: u32, val: u32) void {
        switch (off) {
            0x04 => self.intc_enable = val,
            0x08 => self.intc_sw_pending = (val & 1) != 0,
            else => {},
        }
    }

    fn inWin(addr: u32, start: u32, end: u32) bool {
        return addr >= start and addr < end;
    }

    fn isSram(self: Esp32C6, addr: u32) bool {
        const end: u64 = @as(u64, self.sram.base) + self.sram.data.len;
        return addr >= self.sram.base and @as(u64, addr) < end;
    }

    fn read8(ctx: *anyopaque, addr: u32) bus.BusError!u8 {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        if (self.isSram(addr)) return self.sram.bus().read8(addr);
        return @truncate((try self.readMmio32(addr & ~@as(u32, 3))) >> @as(u5, @intCast((addr & 3) * 8)));
    }

    fn read16(ctx: *anyopaque, addr: u32) bus.BusError!u16 {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        if (self.isSram(addr)) return self.sram.bus().read16(addr);
        if ((addr & 1) != 0) return error.Misaligned;
        return @truncate((try self.readMmio32(addr & ~@as(u32, 3))) >> @as(u5, @intCast((addr & 3) * 8)));
    }

    fn read32(ctx: *anyopaque, addr: u32) bus.BusError!u32 {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        if (self.isSram(addr)) return self.sram.bus().read32(addr);
        if ((addr & 3) != 0) return error.Misaligned;
        return self.readMmio32(addr);
    }

    fn write8(ctx: *anyopaque, addr: u32, val: u8) bus.BusError!void {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        if (self.isSram(addr)) return self.sram.bus().write8(addr, val);
        return self.writeMmio32(addr & ~@as(u32, 3), val);
    }

    fn write16(ctx: *anyopaque, addr: u32, val: u16) bus.BusError!void {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        if (self.isSram(addr)) return self.sram.bus().write16(addr, val);
        if ((addr & 1) != 0) return error.Misaligned;
        return self.writeMmio32(addr & ~@as(u32, 3), val);
    }

    fn write32(ctx: *anyopaque, addr: u32, val: u32) bus.BusError!void {
        const self: *Esp32C6 = @ptrCast(@alignCast(ctx));
        if (self.isSram(addr)) return self.sram.bus().write32(addr, val);
        if ((addr & 3) != 0) return error.Misaligned;
        return self.writeMmio32(addr, val);
    }
};

test "ESP32-C6 SPI target transport round-trips frame between host and RV32IMC firmware" {
    var sram: [1024]u8 = @splat(0);
    var c6 = Esp32C6.init(&sram);
    // Tiny RV32I echo firmware: reads 1 byte from transport RX_DATA, XORs with 0x20,
    // writes it to TX_DATA, commits TX_COMMIT, writes '!' to UART0, and EBREAKs.
    try c6.sram.loadWords(map.sram_base, &.{
        0x6000_32B7, // lui x5, 0x60003 (transport_base)
        0x00C2_A303, // lw x6, 0x0C(x5) (RX_DATA)
        0x0203_4313, // xori x6, x6, 0x20 ('a' -> 'A')
        0x0062_AA23, // sw x6, 0x14(x5) (TX_DATA)
        0x0010_0393, // addi x7, x0, 1
        0x0072_AC23, // sw x7, 0x18(x5) (TX_COMMIT)
        0x6000_0437, // lui x8, 0x60000 (uart0_base)
        0x0210_0493, // addi x9, x0, '!'
        0x0094_2023, // sw x9, 0(x8)
        0x0010_0073, // ebreak
    });

    try c6.hostSendSpiFrame("a");
    var cpu: cpu_mod.Cpu = .{};
    cpu.reset(map.sram_base);
    c6.tick(1, &cpu);
    try std.testing.expect((cpu.csrs.mip & csr.irq_bits.meip) != 0);

    const res = cpu.run(c6.busView(), 32);
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, res.last);
    try std.testing.expect(c6.hostIrqAsserted());

    var reply: [8]u8 = undefined;
    const n = c6.hostReadFrame(&reply);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("A", reply[0..n]);
    try std.testing.expectEqualStrings("!", c6.uartOutput());
}

test "ESP32-C6 SDIO CMD53 metadata and SYSTIMER alarm drive MTIP" {
    var sram: [512]u8 = @splat(0);
    var c6 = Esp32C6.init(&sram);
    var cpu: cpu_mod.Cpu = .{};
    cpu.reset(map.sram_base);

    try c6.hostSdioCmd53Write(2, 0x104, "HI");
    const b = c6.busView();
    const got_meta = try b.read32(map.transport_base + transport_reg.sdio_meta);
    try std.testing.expectEqual(@as(u32, (2 << 24) | 0x104), got_meta);
    try std.testing.expect((try b.read32(map.transport_base + transport_reg.status) & status_bits.mode_sdio) != 0);

    try b.write32(map.systimer_base + systimer_reg.cmp_lo, 50);
    try b.write32(map.systimer_base + systimer_reg.ctrl, 0b11);
    c6.tick(49, &cpu);
    try std.testing.expectEqual(@as(u32, 0), cpu.csrs.mip & csr.irq_bits.mtip);
    c6.tick(1, &cpu);
    try std.testing.expect((cpu.csrs.mip & csr.irq_bits.mtip) != 0);
}

test "ESP32-C6 preserves partial TX reads, clears SW IRQ, extracts MMIO lanes, and handles top-of-4GiB SRAM" {
    var sram: [16]u8 = @splat(0);
    var c6 = Esp32C6.init(&sram);
    c6.sram.base = 0xFFFF_FFF0;
    try std.testing.expect(c6.isSram(0xFFFF_FFFF));
    try std.testing.expect(!c6.isSram(0x0000_0000));

    var cpu: cpu_mod.Cpu = .{};
    const b = c6.busView();
    // Software IRQ asserts when enabled and clears when deasserted or masked.
    try b.write32(map.intc_base + 0x08, 1);
    c6.tick(1, &cpu);
    try std.testing.expect((cpu.csrs.mip & csr.irq_bits.msip) != 0);
    try b.write32(map.intc_base + 0x08, 0);
    c6.tick(1, &cpu);
    try std.testing.expectEqual(@as(u32, 0), cpu.csrs.mip & csr.irq_bits.msip);

    // Narrow MMIO read8/read16 extracts upper byte/halfword lanes of sdio_meta.
    try c6.hostSdioCmd53Write(3, 0x1234, "AB");
    try std.testing.expectEqual(@as(u8, 0x03), try b.read8(map.transport_base + transport_reg.sdio_meta + 3));
    try std.testing.expectEqual(@as(u16, 0x0300), try b.read16(map.transport_base + transport_reg.sdio_meta + 2));

    // Empty read buffer preserves committed frame; chunked reads drain without dropping tail.
    try b.write32(map.transport_base + transport_reg.tx_data, 'X');
    try b.write32(map.transport_base + transport_reg.tx_data, 'Y');
    try b.write32(map.transport_base + transport_reg.tx_commit, 1);
    try std.testing.expectEqual(@as(usize, 0), c6.hostReadFrame(&.{}));
    try std.testing.expect(c6.hostIrqAsserted());
    var one: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), c6.hostReadFrame(&one));
    try std.testing.expectEqual(@as(u8, 'X'), one[0]);
    try std.testing.expect(c6.hostIrqAsserted());
    try std.testing.expectEqual(@as(usize, 1), c6.hostReadFrame(&one));
    try std.testing.expectEqual(@as(u8, 'Y'), one[0]);
    try std.testing.expect(!c6.hostIrqAsserted());
}
