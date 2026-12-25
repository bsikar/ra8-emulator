//! RA4T1 Interrupt Controller Unit (`ICU = 0x4000_6000`, `IELSR0..95 = 0x4000_6300 + 4*n`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 12, pp. 222-255; RA8EMU-A-71).
//!
//! Connects 96 programmable event links (`IELSR0..95`) to NVIC external lines
//! `0..95` (while `IRQ96`/`IRQ97` are `CTIIRQ[0]`/`[1]`) via the chip's `IrqSource`
//! contract (`irq_source.zig`). Distinct from RA8, where `IELSR` sits at `0x4000_C300`.
const std = @import("std");

const chip = @import("../../../root.zig");

const chip_root = @import("../../../root.zig");

const irq_source = chip.periph.irq_source;
const registry = chip.periph.registry;

pub const win_base: u32 = 0x4000_6000;
const win_size: u32 = 0x500;
const ielsr_count: usize = 96;
const irqcr_count: usize = 15;
const delsr_count: usize = 8;

pub const ofs = struct {
    const irqcr: u32 = 0x000;
    pub const nmicr: u32 = 0x100;
    pub const nmier: u32 = 0x120;
    pub const nmiclr: u32 = 0x130;
    pub const nmisr: u32 = 0x140;
    pub const wupen0: u32 = 0x1A0;
    pub const wupen1: u32 = 0x1A4;
    const selsr0: u32 = 0x200;
    const delsr: u32 = 0x280;
    const ielsr: u32 = 0x300;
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
            // HUM section 12.2.3 Note 2: NMIER bits are write-once to 1 until reset.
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

    // Bind IELSR5 to SCI9 TXI (0x1B7).
    const ielsr5 = icu.win_base + icu.ofs.ielsr + 5 * 4;
    unit.write(ielsr5, 4, 0x1B7);
    try std.testing.expectEqual(@as(u32, 0x1B7), unit.read(ielsr5, 4));

    const src = unit.irqSource();
    try src.raise(&guest, 98, 0x1B7);
    try std.testing.expect((unit.read(ielsr5, 4) & icu.ielsr_field.ir) != 0);
    try std.testing.expect(src.asserted(5));

    const ispr0 = try guest.readWord(chip_root.core.memmap.nvic.ispr);
    try std.testing.expect((ispr0 & (1 << 5)) != 0);

    // Clear NVIC pending manually; repend re-asserts because IR stays latched.
    try guest.writeWord(chip_root.core.memmap.nvic.icpr, 1 << 5);
    try src.repend(&guest, 98);
    const ispr_after = try guest.readWord(chip_root.core.memmap.nvic.ispr);
    try std.testing.expect((ispr_after & (1 << 5)) != 0);

    // Writing 0 to IR clears the latch; writing 1 preserves IR.
    unit.write(ielsr5, 4, icu.ielsr_field.ir | 0x1B7);
    try std.testing.expect(src.asserted(5));
    unit.write(ielsr5, 4, 0x1B7);
    try std.testing.expect(!src.asserted(5));
}

test "ICU NMIER bits are write-once until clearLatches" {
    var unit = icu.Icu.init();
    unit.write(icu.win_base + icu.ofs.nmier, 2, 0x0080);
    unit.write(icu.win_base + icu.ofs.nmier, 2, 0x0000);
    try std.testing.expectEqual(@as(u32, 0x0080), unit.read(icu.win_base + icu.ofs.nmier, 2));
}

test "ICU subword IELSR writes preserve IR and DTCE, and DELSR, IRQCR, and side registers round-trip" {
    var unit = icu.Icu.init();
    const blk = unit.block();
    const ielsr2 = icu.win_base + icu.ofs.ielsr + 2 * 4;
    blk.writeFn(blk.context, ielsr2, 4, icu.ielsr_field.dtce | 0x055);
    unit.ielsr[2] |= icu.ielsr_field.ir;

    // Low-byte write updates IELS low bits while preserving IR and DTCE.
    blk.writeFn(blk.context, ielsr2, 1, 0x0AA);
    try std.testing.expectEqual(icu.ielsr_field.dtce | icu.ielsr_field.ir | 0x0AA, blk.readFn(blk.context, ielsr2, 4));
    try std.testing.expectEqual(@as(u32, 0x01), blk.readFn(blk.context, ielsr2 + 2, 1));

    // DELSR masks to 9-bit IELS field; IRQCR, WUPEN0/1, SELSR0, NMICR, NMICLR work cleanly.
    const delsr3 = icu.win_base + icu.ofs.delsr + 3 * 4;
    unit.write(delsr3, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x01FF), unit.read(delsr3, 4));

    unit.write(icu.win_base + 4, 1, 0x5A);
    try std.testing.expectEqual(@as(u32, 0x5A), unit.read(icu.win_base + 4, 1));
    unit.write(icu.win_base + icu.ofs.wupen0, 4, 0x1234_5678);
    unit.write(icu.win_base + icu.ofs.wupen1, 4, 0x9ABC_DEF0);
    unit.write(icu.win_base + icu.ofs.selsr0, 2, 0xFFFF);
    unit.write(icu.win_base + icu.ofs.nmicr, 1, 0x09);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.read(icu.win_base + icu.ofs.wupen0, 4));
    try std.testing.expectEqual(@as(u32, 0x9ABC_DEF0), unit.read(icu.win_base + icu.ofs.wupen1, 4));
    try std.testing.expectEqual(@as(u32, 0x01FF), unit.read(icu.win_base + icu.ofs.selsr0, 2));
    try std.testing.expectEqual(@as(u32, 0x09), unit.read(icu.win_base + icu.ofs.nmicr, 1));

    unit.nmisr = 0x000F;
    unit.write(icu.win_base + icu.ofs.nmiclr, 2, 0x0005);
    try std.testing.expectEqual(@as(u32, 0x000A), unit.read(icu.win_base + icu.ofs.nmisr, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(icu.win_base + icu.ofs.nmiclr, 2));
}

test "ICU raise does not latch IR when sink pend fails and ignores event 0 or out-of-range events" {
    var unit = icu.Icu.init();
    const ielsr1 = icu.win_base + icu.ofs.ielsr + 1 * 4;
    unit.write(ielsr1, 4, 0x042);

    var flaky: FlakyNvic = .{ .fail = true };
    const src = unit.irqSource();
    try std.testing.expectError(irq_source.SinkError.Unmapped, src.raise(&flaky, 96, 0x042));
    try std.testing.expect(!src.asserted(1));
    try std.testing.expectEqual(@as(u64, 0), unit.pends);

    // Event 0 and events above 9-bit IELS mask are ignored without touching sink.
    try src.raise(&flaky, 96, 0);
    try src.raise(&flaky, 96, 0x200);
    try std.testing.expect(!src.asserted(1));

    flaky.fail = false;
    try src.raise(&flaky, 96, 0x042);
    try std.testing.expect(src.asserted(1));
    try std.testing.expectEqual(@as(u64, 1), unit.pends);
}

test "ICU zero-width and out-of-window accesses do not corrupt registers" {
    var unit = icu.Icu.init();
    const ielsr0 = icu.win_base + icu.ofs.ielsr;
    unit.write(ielsr0, 4, 0x123);
    unit.write(ielsr0, 0, 0x000);
    try std.testing.expectEqual(@as(u32, 0x123), unit.read(ielsr0, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(ielsr0, 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(icu.win_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(icu.win_base + icu.win_size, 4));
    unit.write(icu.win_base + icu.win_size, 4, 0xFFFF);
}

test "ICU clearLatches clears all IELSR.IR and NMISR bits and asserted guards out-of-range lines" {
    var unit = icu.Icu.init();
    unit.ielsr[0] = icu.ielsr_field.ir | 0x011;
    unit.ielsr[95] = icu.ielsr_field.ir | 0x022;
    unit.nmisr = 0x00FF;
    const src = unit.irqSource();

    try std.testing.expect(src.asserted(0));
    try std.testing.expect(src.asserted(95));
    try std.testing.expect(!src.asserted(96));

    src.clearLatches();
    try std.testing.expect(!src.asserted(0));
    try std.testing.expect(!src.asserted(95));
    try std.testing.expectEqual(@as(u16, 0), unit.nmisr);
    try std.testing.expectEqual(@as(u32, 0x011), unit.ielsr[0]);
}

const FlakyNvic = struct {
    ispr: [16]u32 = @splat(0),
    fail: bool = false,

    pub fn readWord(self: *const FlakyNvic, address: u32) !u32 {
        if (self.fail) return error.Unmapped;
        return self.ispr[(address - chip_root.core.memmap.nvic.ispr) / 4];
    }

    pub fn writeWord(self: *FlakyNvic, address: u32, value: u32) !void {
        if (self.fail) return error.Unmapped;
        self.ispr[(address - chip_root.core.memmap.nvic.ispr) / 4] = value;
    }
};
