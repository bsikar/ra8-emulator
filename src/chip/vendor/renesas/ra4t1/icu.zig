//! RA4T1 Interrupt Controller Unit (`ICU = 0x4000_6000`, `IELSR0..95 = 0x4000_6300 + 4*n`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 12, pp. 222-255; RA8EMU-A-71, RA8EMU-1600).
//!
//! Connects 96 programmable event links (`IELSR0..95`) to NVIC external lines
//! `0..95`, plus active `IRQCR0..14` pin-edge detection, `DELSR0..7` DMAC routing,
//! `IELSR.DTCE` DTC gating, `NMI*` (`NMIPENDSET`), and `WUPEN0/1` standby wake.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");

const chip_root = @import("../../../root.zig");

const irq_source = chip.periph.irq_source;
const memmap = chip.core.memmap;
const registry = chip.periph.registry;

pub const win_base: u32 = 0x4000_6000;
const win_size: u32 = 0x500;
const ielsr_count: usize = 96;
const irqcr_count: usize = 15;
const delsr_count: usize = 8;

pub const ofs = struct {
    pub const irqcr: u32 = 0x000;
    pub const nmicr: u32 = 0x100;
    pub const nmier: u32 = 0x120;
    pub const nmiclr: u32 = 0x130;
    pub const nmisr: u32 = 0x140;
    pub const wupen0: u32 = 0x1A0;
    pub const wupen1: u32 = 0x1A4;
    const selsr0: u32 = 0x200;
    pub const delsr: u32 = 0x280;
    pub const ielsr: u32 = 0x300;
};

pub const nmi_bit = struct {
    pub const iwdt: u16 = 1 << 0;
    pub const wdt: u16 = 1 << 1;
    pub const lvd1: u16 = 1 << 2;
    pub const lvd2: u16 = 1 << 3;
    pub const ost: u16 = 1 << 6;
    pub const pin: u16 = 1 << 7;
    pub const sram_parity: u16 = 1 << 8;
    pub const sram_ecc: u16 = 1 << 9;
};

const ielsr_field = struct {
    const iels_mask: u32 = 0x0000_01FF;
    pub const ir: u32 = 1 << 16;
    pub const dtce: u32 = 1 << 24;
    pub const writemask: u32 = iels_mask | dtce;
};

pub const Icu = struct {
    irqcr: [irqcr_count]u8 = @splat(0),
    nmicr: u8 = 0,
    nmier: u16 = 0,
    nmisr: u16 = 0,
    wupen0: u32 = 0,
    wupen1: u32 = 0,
    selsr0: u16 = 0,
    delsr: [delsr_count]u32 = @splat(0),
    ielsr: [ielsr_count]u32 = @splat(0),
    raised: u64 = 0,
    pends: u64 = 0,
    repends: u64 = 0,
    nmi_pends: u64 = 0,

    pub fn init() Icu {
        return .{};
    }

    pub fn block(self: *Icu) registry.Block {
        return .{
            .name = "RA4T1 ICU",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn irqSource(self: *Icu) irq_source.IrqSource {
        return .{
            .ctx = self,
            .vtable = &.{
                .raise = raiseThunk,
                .repend = rependThunk,
                .asserted = assertedThunk,
                .acknowledge = acknowledgeThunk,
                .clearLatches = clearLatchesThunk,
            },
        };
    }

    /// Evaluate an external IRQ pin edge against `IRQCRn.IRQMD[1:0]` and return the
    /// matching `ELC_EVENT_ICU_IRQn` when the edge triggers.
    pub fn evaluatePinEdge(self: *const Icu, irq: u4, rising: bool) ?u16 {
        if (irq >= irqcr_count) return null;
        const md: u2 = @truncate(self.irqcr[irq] & 0x03);
        const matches = switch (md) {
            0 => !rising, // falling edge
            1 => rising, // rising edge
            2 => true, // both edges
            3 => !rising, // low level
        };
        return if (matches) ra4_events.id.icu_irq0 + irq else null;
    }

    /// Bitmask of DMAC channels `0..7` whose `DELSRn` selects `event_no`.
    pub fn dmacMaskFor(self: *const Icu, event_no: u16) u8 {
        if (event_no == 0 or event_no > ielsr_field.iels_mask) return 0;
        var mask: u8 = 0;
        for (self.delsr, 0..) |slot, ch| {
            if ((slot & ielsr_field.iels_mask) == event_no) {
                mask |= @as(u8, 1) << @intCast(ch);
            }
        }
        return mask;
    }

    /// First `IELSR` slot with `DTCE == 1` matching `event_no`, or null.
    pub fn dtcSlotFor(self: *const Icu, event_no: u16) ?usize {
        if (event_no == 0 or event_no > ielsr_field.iels_mask) return null;
        for (self.ielsr, 0..) |slot, idx| {
            if ((slot & ielsr_field.dtce) == 0) continue;
            if ((slot & ielsr_field.iels_mask) == event_no) return idx;
        }
        return null;
    }

    pub fn clearDtce(self: *Icu, slot: usize) void {
        if (slot < ielsr_count) self.ielsr[slot] &= ~ielsr_field.dtce;
    }

    /// Latch NMI status bits in `NMISR` and return true if any latched bit is enabled in `NMIER`.
    pub fn raiseNmi(self: *Icu, mask: u16) bool {
        self.nmisr |= mask;
        return (self.nmisr & self.nmier) != 0;
    }

    /// Assert `SCB.ICSR.NMIPENDSET` (bit 31) on `core` when an enabled NMI is latched.
    pub fn pendNmi(self: *Icu, core: anytype) !void {
        if ((self.nmisr & self.nmier) == 0) return;
        const icsr = try core.readWord(memmap.scb.icsr);
        if ((icsr & (1 << 31)) == 0) {
            try core.writeWord(memmap.scb.icsr, icsr | (1 << 31));
            self.nmi_pends +|= 1;
        }
    }

    /// Check whether a wakeup bit `0..63` is enabled in `WUPEN0` / `WUPEN1`.
    pub fn wakesFromStandby(self: *const Icu, bit_index: u6) bool {
        if (bit_index < 32) return (self.wupen0 & (@as(u32, 1) << @intCast(bit_index))) != 0;
        return (self.wupen1 & (@as(u32, 1) << @intCast(bit_index - 32))) != 0;
    }

    fn raiseThunk(
        ctx: *anyopaque,
        sink: irq_source.Sink,
        irq_lines: u16,
        event_no: u16,
    ) irq_source.SinkError!void {
        const self: *Icu = @ptrCast(@alignCast(ctx));
        self.raised +|= 1;
        if (event_no == 0 or event_no > ielsr_field.iels_mask) return;
        const cap = @min(irq_lines, @as(u16, ielsr_count));
        for (self.ielsr[0..cap], 0..) |*slot, line| {
            if ((slot.* & ielsr_field.iels_mask) != event_no) continue;
            const pended = try sink.pend(@intCast(line), irq_lines);
            slot.* |= ielsr_field.ir;
            if (pended) self.pends +|= 1;
        }
    }

    fn rependThunk(ctx: *anyopaque, sink: irq_source.Sink, irq_lines: u16) irq_source.SinkError!void {
        const self: *Icu = @ptrCast(@alignCast(ctx));
        const cap = @min(irq_lines, @as(u16, ielsr_count));
        for (self.ielsr[0..cap], 0..) |slot, line| {
            if ((slot & ielsr_field.ir) == 0) continue;
            const irq: u16 = @intCast(line);
            if (!(try sink.isPending(irq, irq_lines))) {
                if (try sink.pend(irq, irq_lines)) self.repends +|= 1;
            }
        }
    }

    fn assertedThunk(ctx: *anyopaque, line: u16) bool {
        const self: *const Icu = @ptrCast(@alignCast(ctx));
        if (line >= ielsr_count) return false;
        return (self.ielsr[line] & ielsr_field.ir) != 0;
    }

    fn acknowledgeThunk(_: *anyopaque, _: u16) void {}

    fn clearLatchesThunk(ctx: *anyopaque) void {
        const self: *Icu = @ptrCast(@alignCast(ctx));
        for (&self.ielsr) |*slot| {
            slot.* &= ~ielsr_field.ir;
        }
        self.nmisr = 0;
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Icu = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Icu = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Icu, address: u32, width: u3) u32 {
        if (address < win_base or address - win_base >= win_size) return 0;
        const off = address - win_base;
        if (off >= ofs.ielsr and off < ofs.ielsr + ielsr_count * 4) {
            const idx = (off - ofs.ielsr) / 4;
            const shift: u5 = @intCast((off & 3) * 8);
            return maskWidth(self.ielsr[idx] >> shift, width);
        }
        if (off >= ofs.delsr and off < ofs.delsr + delsr_count * 4) {
            const idx = (off - ofs.delsr) / 4;
            const shift: u5 = @intCast((off & 3) * 8);
            return maskWidth(self.delsr[idx] >> shift, width);
        }
        if (off < irqcr_count) return self.irqcr[off];
        return self.readSideReg(off, width);
    }

    fn readSideReg(self: *const Icu, off: u32, width: u3) u32 {
        const val: u32 = switch (off) {
            ofs.nmicr => self.nmicr,
            ofs.nmier => self.nmier,
            ofs.nmiclr => 0,
            ofs.nmisr => self.nmisr,
            ofs.wupen0 => self.wupen0,
            ofs.wupen1 => self.wupen1,
            ofs.selsr0 => self.selsr0,
            else => 0,
        };
        return maskWidth(val, width);
    }

    pub fn write(self: *Icu, address: u32, width: u3, value: u32) void {
        if (address < win_base or address - win_base >= win_size) return;
        const off = address - win_base;
        if (off >= ofs.ielsr and off < ofs.ielsr + ielsr_count * 4) {
            const idx = (off - ofs.ielsr) / 4;
            const merged = widenWrite(self.ielsr[idx], off & 3, width, value);
            const ir = (self.ielsr[idx] & merged) & ielsr_field.ir;
            self.ielsr[idx] = (merged & ielsr_field.writemask) | ir;
            return;
        }
        if (off >= ofs.delsr and off < ofs.delsr + delsr_count * 4) {
            const idx = (off - ofs.delsr) / 4;
            const merged = widenWrite(self.delsr[idx], off & 3, width, value);
            self.delsr[idx] = merged & ielsr_field.iels_mask;
            return;
        }
        if (off < irqcr_count) {
            self.irqcr[off] = @truncate(value);
            return;
        }
        self.writeSideReg(off, value);
    }

    fn writeSideReg(self: *Icu, off: u32, value: u32) void {
        switch (off) {
            ofs.nmicr => self.nmicr = @truncate(value),
            ofs.nmier => self.nmier |= @as(u16, @truncate(value)),
            ofs.nmiclr => self.nmisr &= ~@as(u16, @truncate(value)),
            ofs.wupen0 => self.wupen0 = value,
            ofs.wupen1 => self.wupen1 = value,
            ofs.selsr0 => self.selsr0 = @truncate(value & 0x01FF),
            else => {},
        }
    }
};

fn maskWidth(value: u32, width: u3) u32 {
    return switch (width) {
        0 => 0,
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}

fn widenWrite(current: u32, byte_off: u32, width: u3, value: u32) u32 {
    const shift: u5 = @intCast(byte_off * 8);
    const width_mask: u32 = switch (width) {
        0 => return current,
        1 => 0xFF,
        2 => 0xFFFF,
        else => return value,
    };
    const shifted = width_mask << shift;
    return (current & ~shifted) | ((value & width_mask) << shift);
}

const icu = @This();

test "ICU IELSR event linking sets IR, pends NVIC ISPR, and repends" {
    var unit = icu.Icu.init();
    var store = try chip_root.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    const guest = chip_root.core.cpu.memory.guest.Guest{ .store = &store };

    const ielsr5 = icu.win_base + icu.ofs.ielsr + 5 * 4;
    unit.write(ielsr5, 4, 0x1B7);
    const src = unit.irqSource();
    try src.raise(&guest, 98, 0x1B7);
    try std.testing.expect(src.asserted(5));

    try guest.writeWord(chip_root.core.memmap.nvic.icpr, 1 << 5);
    try src.repend(&guest, 98);
    const ispr_after = try guest.readWord(chip_root.core.memmap.nvic.ispr);
    try std.testing.expect((ispr_after & (1 << 5)) != 0);

    unit.write(ielsr5, 4, 0x1B7);
    try std.testing.expect(!src.asserted(5));
}

test "ICU IRQCR edge evaluation, DELSR matching, DTCE lookup, WUPEN, and NMI delivery work" {
    var unit = icu.Icu.init();
    var store = try chip_root.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    const guest = chip_root.core.cpu.memory.guest.Guest{ .store = &store };

    try std.testing.expectEqual(@as(?u16, 0x00A), unit.evaluatePinEdge(9, false));
    try std.testing.expectEqual(@as(?u16, null), unit.evaluatePinEdge(9, true));
    unit.write(icu.win_base + 9, 1, 0x01);
    try std.testing.expectEqual(@as(?u16, 0x00A), unit.evaluatePinEdge(9, true));

    unit.write(icu.win_base + icu.ofs.delsr + 2 * 4, 4, 0x160);
    try std.testing.expectEqual(@as(u8, 1 << 2), unit.dmacMaskFor(0x160));

    unit.write(icu.win_base + icu.ofs.ielsr + 3 * 4, 4, icu.ielsr_field.dtce | 0x0C6);
    try std.testing.expectEqual(@as(?usize, 3), unit.dtcSlotFor(0x0C6));
    unit.clearDtce(3);
    try std.testing.expectEqual(@as(?usize, null), unit.dtcSlotFor(0x0C6));

    unit.write(icu.win_base + icu.ofs.wupen0, 4, 1 << 9);
    try std.testing.expect(unit.wakesFromStandby(9));
    try std.testing.expect(!unit.wakesFromStandby(10));

    unit.write(icu.win_base + icu.ofs.nmier, 2, icu.nmi_bit.wdt);
    try std.testing.expect(unit.raiseNmi(icu.nmi_bit.wdt));
    try unit.pendNmi(&guest);
    try std.testing.expect(((try guest.readWord(memmap.scb.icsr)) & (1 << 31)) != 0);
}
