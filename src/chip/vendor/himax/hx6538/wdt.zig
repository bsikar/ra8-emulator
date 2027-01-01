//! Arm SP805 / CMSDK APB Watchdog (`WDT0..1`) for the Himax HX6538.
//!
//! Bases (`WE2_device_addr.h`):
//!   WDT0: 0x5500_0000 (IRQ 32)
//!   WDT1: 0x5500_1000 (IRQ 33)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");

pub const channel_count: usize = 2;
pub const window_size: u32 = 0x1000;
pub const unlock_key: u32 = 0x1ACC_E551;

pub const bases = [channel_count]u32{ 0x5500_0000, 0x5500_1000 };
pub const irqs = [channel_count]u16{ 32, 33 };

pub const regs = struct {
    pub const load: u32 = 0x000;
    pub const value: u32 = 0x004;
    pub const control: u32 = 0x008;
    pub const intclr: u32 = 0x00C;
    pub const ris: u32 = 0x010;
    pub const mis: u32 = 0x014;
    pub const lock: u32 = 0xC00;
};

pub const bits = struct {
    pub const ctrl_inten: u32 = 1 << 0;
    pub const ctrl_resen: u32 = 1 << 1;
};

pub const Channel = struct {
    load: u32 = 0xFFFF_FFFF,
    value: u32 = 0xFFFF_FFFF,
    control: u32 = 0,
    ris: u32 = 0,
    locked: bool = false,
    reset_requested: bool = false,

    pub fn block(self: *Channel, index: usize) registry.Block {
        return .{
            .name = "hx_wdt",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn irqAsserted(self: *const Channel) bool {
        return (self.ris & 1) != 0 and (self.control & bits.ctrl_inten) != 0;
    }

    pub fn read(self: *const Channel, offset: u32) u32 {
        return switch (offset) {
            regs.load => self.load,
            regs.value => self.value,
            regs.control => self.control,
            regs.ris => self.ris & 1,
            regs.mis => @intFromBool(self.irqAsserted()),
            regs.lock => @intFromBool(self.locked),
            0xFE0 => 0x05,
            0xFE4 => 0x18,
            0xFE8 => 0x14,
            0xFEC => 0x00,
            0xFF0 => 0x0D,
            0xFF4 => 0xF0,
            0xFF8 => 0x05,
            0xFFC => 0xB1,
            else => 0,
        };
    }

    pub fn write(self: *Channel, offset: u32, val: u32) void {
        if (offset == regs.lock) {
            self.locked = (val != unlock_key);
            return;
        }
        if (self.locked) return;
        switch (offset) {
            regs.load => {
                self.load = val;
                self.value = val;
            },
            regs.control => self.control = val & 0x3,
            regs.intclr => {
                self.ris = 0;
                self.value = self.load;
            },
            else => {},
        }
    }

    pub fn tickCycles(self: *Channel, cycles: u64) void {
        if ((self.control & bits.ctrl_inten) == 0 or cycles == 0) return;
        if (cycles <= self.value) {
            self.value -= @intCast(cycles);
            if (self.value == 0) self.onExpire();
            return;
        }
        const rem = cycles - self.value;
        self.onExpire();
        if (self.load == 0) {
            self.value = 0;
            return;
        }
        const period = @as(u64, self.load) + 1;
        if (rem >= period) self.onExpire();
        self.value = @intCast(self.load - ((rem - 1) % period));
    }

    fn onExpire(self: *Channel) void {
        if (self.ris != 0) {
            if ((self.control & bits.ctrl_resen) != 0) self.reset_requested = true;
        } else {
            self.ris = 1;
        }
        self.value = self.load;
    }
};

pub const Bank = struct {
    channels: [channel_count]Channel = @splat(.{}),

    pub fn tick(self: *Bank, cycles: u64) void {
        for (&self.channels) |*ch| {
            ch.tickCycles(cycles);
        }
    }

    pub fn takeResetRequested(self: *Bank) bool {
        var req = false;
        for (&self.channels) |*ch| {
            if (ch.reset_requested) {
                ch.reset_requested = false;
                req = true;
            }
        }
        return req;
    }
};

fn offsetOf(address: u32) ?u32 {
    for (bases) |base| {
        if (address >= base and address < base + window_size) return address - base;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.read(lanes.word(off)), lanes.lane(off), width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return;
    const woff = lanes.word(off);
    self.write(woff, lanes.merge(self.read(woff), lanes.lane(off), width, value));
}

test "HX6538 WDT enforces WDOGLOCK, asserts IRQ on first expiry, and requests reset on second" {
    var bank: Bank = .{};
    const w = &bank.channels[0];
    w.write(regs.load, 10);
    w.write(regs.control, bits.ctrl_inten | bits.ctrl_resen);
    w.write(regs.lock, 0x1234);
    try std.testing.expectEqual(@as(u32, 1), w.read(regs.lock));
    w.write(regs.load, 999);
    try std.testing.expectEqual(@as(u32, 10), w.read(regs.load));
    w.write(regs.lock, unlock_key);
    try std.testing.expectEqual(@as(u32, 0), w.read(regs.lock));

    bank.tick(10);
    try std.testing.expect(w.irqAsserted());
    try std.testing.expect(!bank.takeResetRequested());

    // Feeding clears IRQ and reloads.
    w.write(regs.intclr, 1);
    try std.testing.expect(!w.irqAsserted());
    try std.testing.expectEqual(@as(u32, 10), w.read(regs.value));

    // Two unserviced expiries trigger reset_requested.
    bank.tick(10);
    try std.testing.expect(w.irqAsserted());
    bank.tick(10);
    try std.testing.expect(bank.takeResetRequested());
}
