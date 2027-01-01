//! What hangs off the RIIC lines: the device seam and the small registry the
//! controller resolves an address byte through.
//!
//! The RIIC controller in riic.zig drives the bus; it does not know what is on
//! it. A device is three callbacks and a 7-bit address, the same shape the SPI
//! and SCI seams use, so a board decides which parts answer and the controller
//! stays one file about transfers.

const std = @import("std");

/// How an address byte sits on the wire: the 7-bit address in bits 7:1 and the
/// direction in bit 0 (HUM Ch 39.3.2).
pub const wire = struct {
    pub const addr_shift: u3 = 1;
    const rnw: u8 = 0x01;
    pub const addr_mask: u8 = 0x7F;

    /// The address byte a controller puts on the line for this target.
    pub fn byte(address: u7, reading: bool) u8 {
        return (@as(u8, address) << addr_shift) | (if (reading) rnw else 0);
    }

    pub fn addressOf(address_byte: u8) u7 {
        return @truncate((address_byte >> addr_shift) & addr_mask);
    }

    pub fn readingOf(address_byte: u8) bool {
        return address_byte & rnw != 0;
    }
};

/// Addresses I2C keeps for itself (I2C-bus specification Rev 7, Table 3):
/// 0x00 is the general call / start byte, and 0x78..0x7F are reserved for
/// 10-bit addressing and device ID. Nothing on a board owns one, so nothing
/// may be registered at one.
pub const reserved = struct {
    const general_call: u7 = 0x00;
    const first_high: u7 = 0x78;

    pub fn holds(address: u7) bool {
        return address == general_call or address >= first_high;
    }
};

/// Something on the bus. A write hands over one byte; a read fills as much of
/// the caller's buffer as the device has to say and returns how much that was;
/// a stop tells the device the transaction ended, which is where a register
/// pointer usually resets.
pub const Device = struct {
    address: u7,
    context: *anyopaque,
    writeFn: *const fn (*anyopaque, u8) void,
    readFn: *const fn (*anyopaque, []u8) usize,
    stopFn: *const fn (*anyopaque) void,
    /// Whether this address phase is acknowledged. Null is always: a part
    /// that is on the bus answers. A fault wrapper (src/components/fault/fault.zig) uses it
    /// to drop off the bus or NACK some phases (RA8EMU-522).
    ackFn: ?*const fn (*anyopaque) bool = null,
    /// Virtual ns the part holds SCL low before each byte it sends: clock
    /// stretching (RA8EMU-532). Null is none.
    stretchFn: ?*const fn (*anyopaque) u64 = null,

    pub fn stretch(self: Device) u64 {
        const hold = self.stretchFn orelse return 0;
        return hold(self.context);
    }

    pub fn acks(self: Device) bool {
        const ack = self.ackFn orelse return true;
        return ack(self.context);
    }

    pub fn write(self: Device, byte: u8) void {
        self.writeFn(self.context, byte);
    }

    pub fn read(self: Device, into: []u8) usize {
        return self.readFn(self.context, into);
    }

    pub fn stop(self: Device) void {
        self.stopFn(self.context);
    }
};

/// A board's worth of I2C targets across built-in and custom-part boards.
pub const max_devices: usize = 16;

pub const Error = error{
    BusFull,
    ReservedAddress,
    AddressTaken,
};

/// The address -> device map. Nothing here interprets bytes; it only says who
/// answers.
pub const Registry = struct {
    devices: [max_devices]?Device = @splat(null),
    /// Something is holding SDA/SCL low (RA8EMU-519). The bus is a shared
    /// line, so this is the bus's fact, not one part's: every channel sees
    /// it busy until it is let go.
    held_low: bool = false,

    pub fn hold(self: *Registry, on: bool) void {
        self.held_low = on;
    }

    pub fn attach(self: *Registry, device: Device) Error!void {
        if (reserved.holds(device.address)) return Error.ReservedAddress;
        if (self.find(device.address) != null) return Error.AddressTaken;
        for (&self.devices) |*slot| {
            if (slot.* == null) {
                slot.* = device;
                return;
            }
        }
        return Error.BusFull;
    }

    /// Take the part at `address` off the bus (a hot unplug, RA8EMU-212):
    /// its address phase goes unacknowledged from now on. Gives back what
    /// was there, or null when nothing was.
    pub fn detach(self: *Registry, address: u7) ?Device {
        for (&self.devices) |*slot| {
            const device = slot.* orelse continue;
            if (device.address != address) continue;
            slot.* = null;
            return device;
        }
        return null;
    }

    pub fn find(self: *Registry, address: u7) ?*Device {
        for (&self.devices) |*slot| {
            if (slot.*) |*device| {
                if (device.address == address) return device;
            }
        }
        return null;
    }

    /// The device that acknowledges an address phase to `address`, if one
    /// does. Asked once per phase, so a device counting phases sees each.
    pub fn answering(self: *Registry, address: u7) ?*Device {
        const device = self.find(address) orelse return null;
        return if (device.acks()) device else null;
    }

    pub fn count(self: *const Registry) usize {
        var total: usize = 0;
        for (&self.devices) |slot| {
            if (slot != null) total += 1;
        }
        return total;
    }
};

/// Composite view over a channel-local registry with fallback to a shared bus.
pub const View = struct {
    local: *Registry,
    shared: ?*Registry = null,

    pub fn heldLow(self: View) bool {
        if (self.local.held_low) return true;
        return if (self.shared) |s| s.held_low else false;
    }

    pub fn find(self: View, address: u7) ?*Device {
        if (self.local.find(address)) |dev| return dev;
        return if (self.shared) |s| s.find(address) else null;
    }

    pub fn answering(self: View, address: u7) ?*Device {
        if (self.local.find(address)) |dev| return if (dev.acks()) dev else null;
        return if (self.shared) |s| s.answering(address) else null;
    }
};

const bus = @This();

/// A device that only records what it was given.
const Echo = struct {
    address: u7,
    last: u8 = 0,
    stops: u32 = 0,

    fn write(context: *anyopaque, byte: u8) void {
        const self: *Echo = @ptrCast(@alignCast(context));
        self.last = byte;
    }

    fn read(context: *anyopaque, into: []u8) usize {
        const self: *Echo = @ptrCast(@alignCast(context));
        if (into.len == 0) return 0;
        into[0] = self.last;
        return 1;
    }

    fn stop(context: *anyopaque) void {
        const self: *Echo = @ptrCast(@alignCast(context));
        self.stops += 1;
    }

    fn device(self: *Echo) bus.Device {
        return .{
            .address = self.address,
            .context = self,
            .writeFn = write,
            .readFn = read,
            .stopFn = stop,
        };
    }
};

test "an address byte carries the address and the direction" {
    try std.testing.expectEqual(@as(u8, 0x86), bus.wire.byte(0x43, false));
    try std.testing.expectEqual(@as(u8, 0x87), bus.wire.byte(0x43, true));
    try std.testing.expectEqual(@as(u7, 0x43), bus.wire.addressOf(0x87));
    try std.testing.expect(bus.wire.readingOf(0x87));
    try std.testing.expect(!bus.wire.readingOf(0x86));
}

test "the reserved ranges are reserved" {
    try std.testing.expect(bus.reserved.holds(0x00));
    try std.testing.expect(bus.reserved.holds(0x78));
    try std.testing.expect(bus.reserved.holds(0x7F));
    try std.testing.expect(!bus.reserved.holds(0x43));
    try std.testing.expect(!bus.reserved.holds(0x3C));
}

test "a device answers its own address and nothing else" {
    var echo = Echo{ .address = 0x43 };
    var registry = bus.Registry{};
    try registry.attach(echo.device());
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expect(registry.find(0x43) != null);
    try std.testing.expect(registry.find(0x44) == null);
}

test "nothing may sit on a reserved address" {
    var echo = Echo{ .address = 0x00 };
    var registry = bus.Registry{};
    try std.testing.expectError(bus.Error.ReservedAddress, registry.attach(echo.device()));
    var high = Echo{ .address = 0x7A };
    try std.testing.expectError(bus.Error.ReservedAddress, registry.attach(high.device()));
    try std.testing.expectEqual(@as(usize, 0), registry.count());
}

test "two devices may not share an address" {
    var first = Echo{ .address = 0x43 };
    var second = Echo{ .address = 0x43 };
    var registry = bus.Registry{};
    try registry.attach(first.device());
    try std.testing.expectError(bus.Error.AddressTaken, registry.attach(second.device()));
}

test "the registry is bounded" {
    var registry = bus.Registry{};
    var devices: [bus.max_devices + 1]Echo = undefined;
    for (&devices, 0..) |*echo, i| {
        echo.* = .{ .address = @intCast(0x10 + i) };
    }
    for (devices[0..bus.max_devices]) |*echo| {
        try registry.attach(echo.device());
    }
    try std.testing.expectError(bus.Error.BusFull, registry.attach(devices[bus.max_devices].device()));
    try std.testing.expectEqual(bus.max_devices, registry.count());
}

test "the seam carries bytes both ways and ends a transfer" {
    var echo = Echo{ .address = 0x43 };
    var registry = bus.Registry{};
    try registry.attach(echo.device());
    const device = registry.find(0x43).?;
    device.write(0x5A);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), device.read(buffer[0..]));
    try std.testing.expectEqual(@as(u8, 0x5A), buffer[0]);
    device.stop();
    try std.testing.expectEqual(@as(u32, 1), echo.stops);
}
