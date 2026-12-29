//! Simple I2C mode on an SCI_B channel (CCR3.MOD = 0b100; HUM Ch 38.7).
//!
//! Models ICR (+0x20), ISR (+0x4C), and ICFCLR (+0x6C): start/restart/stop
//! requests self-clear and latch ISR.IICSTIF (cleared via ICFCLR.IICSTIFC),
//! and TDR transfers probe an attached device to drive ISR.IICACKR (0=ACK,
//! 1=NACK) and queue any returned byte into the channel's receive ring.
const std = @import("std");

const lanes = @import("../lanes.zig");
const sci_device = @import("device.zig");
const sci_spi = @import("spi.zig");

const chip_root = @import("../../root.zig");

pub const off = struct {
    pub const icr: u32 = 0x20;
    pub const isr: u32 = 0x4C;
    pub const icfclr: u32 = 0x6C;
};

pub const icr = struct {
    pub const iicackt: u32 = 1 << 13;
    pub const iicstareq: u32 = 1 << 16;
    pub const iicrstareq: u32 = 1 << 17;
    pub const iicstpreq: u32 = 1 << 18;
    pub const req_mask: u32 = iicstareq | iicrstareq | iicstpreq;
};

pub const isr = struct {
    pub const iicackr: u32 = 1 << 0;
    pub const iicstif: u32 = 1 << 3;
};

pub const icfclr = struct {
    pub const iicstifc: u32 = 1 << 3;
};

pub fn activeMode(ccr3: u32) bool {
    return (ccr3 >> sci_spi.mod.shift) & sci_spi.mod.mask == sci_spi.mod.simple_iic;
}

pub fn owns(offset: u32) bool {
    return offset == off.icr or offset == off.isr or offset == off.icfclr;
}

pub fn readOnly(offset: u32) bool {
    return offset == off.isr;
}

pub const TransferResult = struct {
    reply: []const u8 = &.{},
    ack: bool = false,
};

pub const SimpleI2c = struct {
    control: u32 = 0,
    status: u32 = 0,
    bus_active: bool = false,
    address_pending: bool = false,
    target_addr: u7 = 0,
    reading: bool = false,
    starts: u32 = 0,
    restarts: u32 = 0,
    stops: u32 = 0,

    pub fn quiet(self: *const SimpleI2c) bool {
        return self.starts == 0 and self.restarts == 0 and self.stops == 0;
    }

    pub fn read(self: *const SimpleI2c, offset: u32) u32 {
        return switch (offset) {
            off.icr => self.control,
            off.isr => self.status,
            off.icfclr => 0,
            else => 0,
        };
    }

    pub fn write(self: *SimpleI2c, offset: u32, lane: u32, width: u3, value: u32) void {
        if (offset == off.icfclr) {
            if (lanes.merge(0, lane, width, value) & icfclr.iicstifc != 0) {
                self.status &= ~isr.iicstif;
            }
            return;
        }
        if (offset != off.icr) return;
        const merged = lanes.merge(self.control, lane, width, value);
        self.applyConditions(merged);
        self.control = merged & ~icr.req_mask;
    }

    fn applyConditions(self: *SimpleI2c, merged: u32) void {
        if (merged & icr.iicstareq != 0) {
            self.bus_active = true;
            self.address_pending = true;
            self.starts +%= 1;
            self.status |= isr.iicstif;
        }
        if (merged & icr.iicrstareq != 0) {
            self.bus_active = true;
            self.address_pending = true;
            self.restarts +%= 1;
            self.status |= isr.iicstif;
        }
        if (merged & icr.iicstpreq != 0) {
            self.bus_active = false;
            self.address_pending = false;
            self.stops +%= 1;
            self.status |= isr.iicstif;
        }
    }

    pub fn transferByte(self: *SimpleI2c, byte: u8, device: ?sci_device.Device) TransferResult {
        if (self.address_pending) {
            self.target_addr = @truncate(byte >> 1);
            self.reading = (byte & 1) != 0;
            self.address_pending = false;
        }
        const dev = device orelse {
            self.status |= isr.iicackr;
            return .{ .reply = &.{}, .ack = false };
        };
        if (dev.spi_only) {
            self.status |= isr.iicackr;
            return .{ .reply = &.{}, .ack = false };
        }
        self.status &= ~isr.iicackr;
        return .{ .reply = dev.feed(byte), .ack = true };
    }
};

const test_i2c = @This();

const DummyTarget = struct {
    last: u8 = 0,
    buf: [1]u8 = .{0x42},

    fn feed(ctx: *anyopaque, byte: u8) []const u8 {
        const self: *DummyTarget = @ptrCast(@alignCast(ctx));
        self.last = byte;
        return self.buf[0..1];
    }

    fn device(self: *DummyTarget) sci_device.Device {
        return .{ .context = self, .feedFn = feed, .spi_only = false };
    }
};

test "START, RESTART, and STOP self-clear and raise IICSTIF" {
    var bus: test_i2c.SimpleI2c = .{};
    bus.write(test_i2c.off.icr, 0, 4, test_i2c.icr.iicstareq);
    try std.testing.expectEqual(@as(u32, 0), bus.read(test_i2c.off.icr) & test_i2c.icr.iicstareq);
    try std.testing.expect(bus.read(test_i2c.off.isr) & test_i2c.isr.iicstif != 0);
    try std.testing.expectEqual(@as(u32, 1), bus.starts);

    bus.write(test_i2c.off.icfclr, 0, 4, test_i2c.icfclr.iicstifc);
    try std.testing.expectEqual(@as(u32, 0), bus.read(test_i2c.off.isr) & test_i2c.isr.iicstif);

    bus.write(test_i2c.off.icr, 0, 4, test_i2c.icr.iicrstareq);
    try std.testing.expectEqual(@as(u32, 1), bus.restarts);
    bus.write(test_i2c.off.icr, 0, 4, test_i2c.icr.iicstpreq);
    try std.testing.expectEqual(@as(u32, 1), bus.stops);
    try std.testing.expect(!bus.bus_active);
}

test "transferByte NACKs empty bus and ACKs attached target" {
    var bus: test_i2c.SimpleI2c = .{};
    bus.write(test_i2c.off.icr, 0, 4, test_i2c.icr.iicstareq);
    const miss = bus.transferByte(0xA0, null);
    try std.testing.expect(!miss.ack);
    try std.testing.expect(bus.read(test_i2c.off.isr) & test_i2c.isr.iicackr != 0);
    try std.testing.expectEqual(@as(u7, 0x50), bus.target_addr);

    var target: DummyTarget = .{};
    bus.write(test_i2c.off.icr, 0, 4, test_i2c.icr.iicrstareq);
    const hit = bus.transferByte(0xA1, target.device());
    try std.testing.expect(hit.ack);
    try std.testing.expect(bus.reading);
    try std.testing.expectEqual(@as(u32, 0), bus.read(test_i2c.off.isr) & test_i2c.isr.iicackr);
    try std.testing.expectEqualSlices(u8, &.{0x42}, hit.reply);
    _ = chip_root;
}
