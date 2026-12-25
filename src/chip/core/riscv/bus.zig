//! Clean memory/MMIO bus interface for the standalone RV32IMC core (RA8EMU-1466).
//!
//! Uses a thin vtable so the RISC-V CPU can attach to flat RAM, the ESP32-C6
//! peripheral subsystem, or a custom test harness without heap allocation or
//! host I/O.
const std = @import("std");

pub const BusError = error{
    Unmapped,
    Misaligned,
    ReadOnly,
};

pub const Bus = struct {
    context: *anyopaque,
    read8Fn: *const fn (ctx: *anyopaque, addr: u32) BusError!u8,
    read16Fn: *const fn (ctx: *anyopaque, addr: u32) BusError!u16,
    read32Fn: *const fn (ctx: *anyopaque, addr: u32) BusError!u32,
    write8Fn: *const fn (ctx: *anyopaque, addr: u32, val: u8) BusError!void,
    write16Fn: *const fn (ctx: *anyopaque, addr: u32, val: u16) BusError!void,
    write32Fn: *const fn (ctx: *anyopaque, addr: u32, val: u32) BusError!void,

    pub fn read8(self: Bus, addr: u32) BusError!u8 {
        return self.read8Fn(self.context, addr);
    }

    pub fn read16(self: Bus, addr: u32) BusError!u16 {
        return self.read16Fn(self.context, addr);
    }

    pub fn read32(self: Bus, addr: u32) BusError!u32 {
        return self.read32Fn(self.context, addr);
    }

    pub fn write8(self: Bus, addr: u32, val: u8) BusError!void {
        return self.write8Fn(self.context, addr, val);
    }

    pub fn write16(self: Bus, addr: u32, val: u16) BusError!void {
        return self.write16Fn(self.context, addr, val);
    }

    pub fn write32(self: Bus, addr: u32, val: u32) BusError!void {
        return self.write32Fn(self.context, addr, val);
    }
};

/// Simple little-endian slice-backed RAM implementing `Bus`.
pub const SliceRam = struct {
    base: u32,
    data: []u8,

    pub fn bus(self: *SliceRam) Bus {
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

    pub fn loadSlice(self: *SliceRam, addr: u32, bytes: []const u8) BusError!void {
        const off = try self.offset(addr, bytes.len);
        @memcpy(self.data[off .. off + bytes.len], bytes);
    }

    pub fn loadWords(self: *SliceRam, addr: u32, words: []const u32) BusError!void {
        const byte_len = std.math.mul(usize, words.len, 4) catch return error.Unmapped;
        const off = try self.offset(addr, byte_len);
        for (words, 0..) |word, i| {
            std.mem.writeInt(u32, self.data[off + i * 4 ..][0..4], word, .little);
        }
    }

    pub fn offset(self: SliceRam, addr: u32, len: usize) BusError!usize {
        if (addr < self.base) return error.Unmapped;
        if (len > (@as(u64, 1) << 32) - addr) return error.Unmapped;
        const off: usize = @intCast(addr - self.base);
        if (off > self.data.len or len > self.data.len - off) return error.Unmapped;
        return off;
    }

    fn read8(ctx: *anyopaque, addr: u32) BusError!u8 {
        const self: *SliceRam = @ptrCast(@alignCast(ctx));
        const off = try self.offset(addr, 1);
        return self.data[off];
    }

    fn read16(ctx: *anyopaque, addr: u32) BusError!u16 {
        if ((addr & 1) != 0) return error.Misaligned;
        const self: *SliceRam = @ptrCast(@alignCast(ctx));
        const off = try self.offset(addr, 2);
        return std.mem.readInt(u16, self.data[off..][0..2], .little);
    }

    fn read32(ctx: *anyopaque, addr: u32) BusError!u32 {
        if ((addr & 3) != 0) return error.Misaligned;
        const self: *SliceRam = @ptrCast(@alignCast(ctx));
        const off = try self.offset(addr, 4);
        return std.mem.readInt(u32, self.data[off..][0..4], .little);
    }

    fn write8(ctx: *anyopaque, addr: u32, val: u8) BusError!void {
        const self: *SliceRam = @ptrCast(@alignCast(ctx));
        const off = try self.offset(addr, 1);
        self.data[off] = val;
    }

    fn write16(ctx: *anyopaque, addr: u32, val: u16) BusError!void {
        if ((addr & 1) != 0) return error.Misaligned;
        const self: *SliceRam = @ptrCast(@alignCast(ctx));
        const off = try self.offset(addr, 2);
        std.mem.writeInt(u16, self.data[off..][0..2], val, .little);
    }

    fn write32(ctx: *anyopaque, addr: u32, val: u32) BusError!void {
        if ((addr & 3) != 0) return error.Misaligned;
        const self: *SliceRam = @ptrCast(@alignCast(ctx));
        const off = try self.offset(addr, 4);
        std.mem.writeInt(u32, self.data[off..][0..4], val, .little);
    }
};

test "SliceRam enforces alignment, bounds, and little-endian layout" {
    var backing: [64]u8 = @splat(0);
    var ram: SliceRam = .{ .base = 0x4080_0000, .data = &backing };
    const b = ram.bus();

    try b.write32(0x4080_0000, 0x1234_5678);
    try std.testing.expectEqual(@as(u8, 0x78), try b.read8(0x4080_0000));
    try std.testing.expectEqual(@as(u16, 0x1234), try b.read16(0x4080_0002));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try b.read32(0x4080_0000));
    try std.testing.expectError(error.Misaligned, b.read32(0x4080_0002));
    try std.testing.expectError(error.Misaligned, b.write16(0x4080_0001, 0xAA55));
    try std.testing.expectError(error.Unmapped, b.read8(0x4080_0040));
}

test "SliceRam rejects 4 GiB wraparound at top of address space" {
    var backing: [32]u8 = @splat(0);
    var ram: SliceRam = .{ .base = 0xFFFF_FFF0, .data = &backing };
    try std.testing.expectEqual(@as(usize, 0xC), try ram.offset(0xFFFF_FFFC, 4));
    try std.testing.expectError(error.Unmapped, ram.offset(0xFFFF_FFFC, 8));
}
