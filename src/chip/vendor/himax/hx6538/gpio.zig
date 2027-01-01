//! Synopsys DesignWare APB GPIO (`GPIO0..5`) for the Himax HX6538 (`WE2_device_addr.h`).
//!
//! Groups:
//!   GPIO0..3: 0x5400_6000..0x5400_9000 (IRQs 107..110)
//!   GPIO4 SB: 0x5600_2000 (IRQ 42)
//!   GPIO5 AON: 0x5610_3000 (IRQ 19)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");

pub const group_count: usize = 6;
pub const window_size: u32 = 0x1000;

pub const bases = [group_count]u32{
    0x5400_6000,
    0x5400_7000,
    0x5400_8000,
    0x5400_9000,
    0x5600_2000,
    0x5610_3000,
};

pub const irqs = [group_count]u16{ 107, 108, 109, 110, 42, 19 };

pub const regs = struct {
    pub const swporta_dr: u32 = 0x00;
    pub const swporta_ddr: u32 = 0x04;
    pub const swporta_ctl: u32 = 0x08;
    pub const inten: u32 = 0x30;
    pub const intmask: u32 = 0x34;
    pub const inttype_level: u32 = 0x38;
    pub const int_polarity: u32 = 0x3C;
    pub const intstatus: u32 = 0x40;
    pub const raw_intstatus: u32 = 0x44;
    pub const debounce: u32 = 0x48;
    pub const porta_eoi: u32 = 0x4C;
    pub const ext_porta: u32 = 0x50;
    pub const ls_sync: u32 = 0x60;
};

pub const Port = struct {
    dr: u32 = 0,
    ddr: u32 = 0,
    ctl: u32 = 0,
    inten: u32 = 0,
    intmask: u32 = 0,
    inttype_level: u32 = 0,
    int_polarity: u32 = 0,
    edge_raw: u32 = 0,
    debounce: u32 = 0,
    ls_sync: u32 = 0,
    ext_in: u32 = 0,

    pub fn block(self: *Port, index: usize) registry.Block {
        return .{
            .name = "hx_gpio",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn levels(self: *const Port) u32 {
        return (self.dr & self.ddr) | (self.ext_in & ~self.ddr);
    }

    pub fn rawIntStatus(self: *const Port) u32 {
        const cur = self.levels();
        const level_match = (cur & self.int_polarity) | (~cur & ~self.int_polarity);
        const level_bits = level_match & self.inten & ~self.inttype_level;
        const edge_bits = self.edge_raw & self.inten & self.inttype_level;
        return level_bits | edge_bits;
    }

    pub fn intStatus(self: *const Port) u32 {
        return self.rawIntStatus() & ~self.intmask;
    }

    pub fn irqAsserted(self: *const Port) bool {
        return self.intStatus() != 0;
    }

    pub fn setInput(self: *Port, pin: u5, high: bool) void {
        const bit = @as(u32, 1) << pin;
        const prev = self.levels();
        if (high) {
            self.ext_in |= bit;
        } else {
            self.ext_in &= ~bit;
        }
        self.latchEdges(prev, self.levels());
    }

    fn latchEdges(self: *Port, prev: u32, next: u32) void {
        const rising = ~prev & next;
        const falling = prev & ~next;
        const matched = (rising & self.int_polarity) | (falling & ~self.int_polarity);
        self.edge_raw |= matched & self.inten & self.inttype_level;
    }

    pub fn read(self: *const Port, offset: u32) u32 {
        return switch (offset) {
            regs.swporta_dr => self.dr,
            regs.swporta_ddr => self.ddr,
            regs.swporta_ctl => self.ctl,
            regs.inten => self.inten,
            regs.intmask => self.intmask,
            regs.inttype_level => self.inttype_level,
            regs.int_polarity => self.int_polarity,
            regs.intstatus => self.intStatus(),
            regs.raw_intstatus => self.rawIntStatus(),
            regs.debounce => self.debounce,
            regs.ext_porta => self.levels(),
            regs.ls_sync => self.ls_sync,
            else => 0,
        };
    }

    pub fn write(self: *Port, offset: u32, value: u32) void {
        const prev = self.levels();
        switch (offset) {
            regs.swporta_dr => self.dr = value,
            regs.swporta_ddr => self.ddr = value,
            regs.swporta_ctl => self.ctl = value,
            regs.inten => self.inten = value,
            regs.intmask => self.intmask = value,
            regs.inttype_level => self.inttype_level = value,
            regs.int_polarity => self.int_polarity = value,
            regs.debounce => self.debounce = value,
            regs.porta_eoi => self.edge_raw &= ~value,
            regs.ls_sync => self.ls_sync = value & 1,
            else => return,
        }
        self.latchEdges(prev, self.levels());
    }
};

pub const Bank = struct {
    ports: [group_count]Port = @splat(.{}),

    pub fn setInput(self: *Bank, group: usize, pin: u5, high: bool) void {
        if (group >= group_count) return;
        self.ports[group].setInput(pin, high);
    }

    pub fn pinLevel(self: *const Bank, group: usize, pin: u5) bool {
        if (group >= group_count) return false;
        return (self.ports[group].levels() & (@as(u32, 1) << pin)) != 0;
    }
};

fn offsetOf(address: u32) ?u32 {
    for (bases) |base| {
        if (address >= base and address < base + window_size) return address - base;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Port = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.read(lanes.word(off)), lanes.lane(off), width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Port = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return;
    const woff = lanes.word(off);
    self.write(woff, lanes.merge(self.read(woff), lanes.lane(off), width, value));
}

test "HX6538 DW GPIO tracks output/input levels and edge/level interrupts with EOI clear" {
    var bank: Bank = .{};
    const p = &bank.ports[0];
    p.write(regs.swporta_ddr, 0x03); // pins 0,1 output; pin 2 input
    p.write(regs.swporta_dr, 0x01);
    bank.setInput(0, 2, true);
    try std.testing.expectEqual(@as(u32, 0x05), p.read(regs.ext_porta));
    try std.testing.expect(bank.pinLevel(0, 0));
    try std.testing.expect(!bank.pinLevel(0, 1));
    try std.testing.expect(bank.pinLevel(0, 2));

    // Configure rising-edge interrupt on pin 3.
    p.write(regs.inttype_level, 1 << 3);
    p.write(regs.int_polarity, 1 << 3);
    p.write(regs.inten, 1 << 3);
    try std.testing.expect(!p.irqAsserted());

    bank.setInput(0, 3, true);
    try std.testing.expect(p.irqAsserted());
    try std.testing.expectEqual(@as(u32, 1 << 3), p.read(regs.intstatus));

    // Masking suppresses intstatus without clearing raw_intstatus.
    p.write(regs.intmask, 1 << 3);
    try std.testing.expect(!p.irqAsserted());
    try std.testing.expectEqual(@as(u32, 1 << 3), p.read(regs.raw_intstatus));
    p.write(regs.intmask, 0);
    try std.testing.expect(p.irqAsserted());

    // PORTA_EOI clears the latched edge interrupt.
    p.write(regs.porta_eoi, 1 << 3);
    try std.testing.expect(!p.irqAsserted());
    try std.testing.expectEqual(@as(u32, 0), p.read(regs.raw_intstatus));
}
