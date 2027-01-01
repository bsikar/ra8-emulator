//! Arm PrimeCell PL031 Real-Time Clock (`RTC0..2`) for the Himax HX6538.
//!
//! Bases (`WE2_device_addr.h`):
//!   RTC0: 0x5610_7000 (IRQ 16)
//!   RTC1: 0x5610_8000 (IRQ 17)
//!   RTC2: 0x5610_9000 (IRQ 18)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");
const timebase = @import("../../../periph/time/timebase.zig");

pub const channel_count: usize = 3;
pub const window_size: u32 = 0x1000;

pub const bases = [channel_count]u32{ 0x5610_7000, 0x5610_8000, 0x5610_9000 };
pub const irqs = [channel_count]u16{ 16, 17, 18 };

pub const regs = struct {
    pub const dr: u32 = 0x000;
    pub const mr: u32 = 0x004;
    pub const lr: u32 = 0x008;
    pub const cr: u32 = 0x00C;
    pub const imsc: u32 = 0x010;
    pub const ris: u32 = 0x014;
    pub const mis: u32 = 0x018;
    pub const icr: u32 = 0x01C;
};

pub const Channel = struct {
    counter: u32 = 0,
    mr: u32 = 0,
    lr: u32 = 0,
    cr: u32 = 0,
    imsc: u32 = 0,
    ris: u32 = 0,
    rem_ns: u64 = 0,

    pub fn block(self: *Channel, index: usize) registry.Block {
        return .{
            .name = "hx_rtc",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn irqAsserted(self: *const Channel) bool {
        return (self.ris & self.imsc & 1) != 0;
    }

    pub fn read(self: *const Channel, offset: u32) u32 {
        return switch (offset) {
            regs.dr => self.counter,
            regs.mr => self.mr,
            regs.lr => self.lr,
            regs.cr => self.cr & 1,
            regs.imsc => self.imsc & 1,
            regs.ris => self.ris & 1,
            regs.mis => @intFromBool(self.irqAsserted()),
            0xFE0 => 0x31,
            0xFE4 => 0x10,
            0xFE8 => 0x04,
            0xFEC => 0x00,
            0xFF0 => 0x0D,
            0xFF4 => 0xF0,
            0xFF8 => 0x05,
            0xFFC => 0xB1,
            else => 0,
        };
    }

    pub fn write(self: *Channel, offset: u32, value: u32) void {
        switch (offset) {
            regs.mr => self.mr = value,
            regs.lr => {
                self.lr = value;
                self.counter = value;
            },
            regs.cr => self.cr = value & 1,
            regs.imsc => self.imsc = value & 1,
            regs.icr => if ((value & 1) != 0) {
                self.ris = 0;
            },
            else => {},
        }
    }

    pub fn tickNs(self: *Channel, elapsed_ns: u64) void {
        if ((self.cr & 1) == 0 or elapsed_ns == 0) return;
        const total = self.rem_ns + elapsed_ns;
        const secs: u64 = total / timebase.ns_per_s;
        self.rem_ns = total % timebase.ns_per_s;
        if (secs == 0) return;
        const before = self.counter;
        self.counter +%= @truncate(secs);
        const dist = self.mr -% before;
        if (dist > 0 and dist <= secs) self.ris = 1;
    }
};

pub const Bank = struct {
    channels: [channel_count]Channel = @splat(.{}),

    pub fn tickNs(self: *Bank, elapsed_ns: u64) void {
        for (&self.channels) |*ch| {
            ch.tickNs(elapsed_ns);
        }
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

test "HX6538 RTC ticks at 1 Hz, fires alarm on MR match, and clears via ICR" {
    var bank: Bank = .{};
    const r = &bank.channels[0];
    r.write(regs.lr, 100);
    r.write(regs.mr, 102);
    r.write(regs.imsc, 1);
    r.write(regs.cr, 1);

    bank.tickNs(1_500_000_000);
    try std.testing.expectEqual(@as(u32, 101), r.read(regs.dr));
    try std.testing.expect(!r.irqAsserted());

    bank.tickNs(500_000_000);
    try std.testing.expectEqual(@as(u32, 102), r.read(regs.dr));
    try std.testing.expect(r.irqAsserted());

    r.write(regs.icr, 1);
    try std.testing.expect(!r.irqAsserted());
}
