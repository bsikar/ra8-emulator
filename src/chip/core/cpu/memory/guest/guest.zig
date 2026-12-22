//! A handle on the Zig core's store with the bus-initiator identity used by the
//! shared external-memory fabric.
const std = @import("std");

const chip_root = @import("../../../../root.zig");

pub const bus = @import("bus.zig");
const Initiator = @import("../initiator.zig").Initiator;
const Store = @import("../store.zig").Store;

pub const Error = error{Unmapped};
pub const MapError = error{ Mapped, Full, OutOfMemory };
pub const ReadFn = *const fn (ctx: *anyopaque, address: u32, into: []u8) Error!void;

pub const Guest = struct {
    store: *Store,
    initiator: Initiator = .none,
    read_fn: ?ReadFn = null,
    read_ctx: ?*anyopaque = null,

    pub fn asInitiator(self: Guest, initiator: Initiator) Guest {
        return .{
            .store = self.store,
            .initiator = initiator,
            .read_fn = self.read_fn,
            .read_ctx = self.read_ctx,
        };
    }

    pub fn read(self: Guest, address: u32, into: []u8) Error!void {
        if (self.read_fn) |rf| return rf(self.read_ctx orelse return Error.Unmapped, address, into);
        self.store.read(self.initiator, address, into) catch return Error.Unmapped;
    }

    pub fn write(self: Guest, address: u32, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        self.store.write(self.initiator, address, bytes) catch return Error.Unmapped;
        self.store.fan().notify(address, bytes.len);
    }

    /// Program initial ELF segment bytes into backing storage (including
    /// read-only flash regions).
    pub fn program(self: Guest, address: u32, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        self.store.program(self.initiator, address, bytes) catch return Error.Unmapped;
        self.store.fan().notify(address, bytes.len);
    }

    pub fn allowsExtraPages(self: Guest) bool {
        return self.store.map_desc.allow_extra_pages;
    }

    pub fn backed(self: Guest, address: u32, len: usize) bool {
        return self.store.backed(address, len);
    }

    pub fn map(self: Guest, base: u32, size: u32) MapError!void {
        try self.store.map(base, size);
    }

    pub fn readWord(self: Guest, address: u32) Error!u32 {
        var bytes: [4]u8 = undefined;
        try self.read(address, &bytes);
        return std.mem.readInt(u32, &bytes, .little);
    }

    pub fn writeWord(self: Guest, address: u32, value: u32) Error!void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        try self.write(address, &bytes);
    }
};

const memmap = chip_root.core.memmap;

const test_Store = chip_root.core.cpu.memory.store.Store;

test "a store guest reads back what it wrote, bytes and words" {
    var store = try test_Store.init(null);
    defer store.deinit();
    const guest = Guest{ .store = &store };
    try guest.writeWord(memmap.sram_base + 8, 0xCAFE_F00D);
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), try guest.readWord(memmap.sram_base + 8));
    var byte: [1]u8 = undefined;
    try guest.read(memmap.sram_base + 8, &byte);
    try std.testing.expectEqual(@as(u8, 0x0D), byte[0]);
}

test "a store guest sees a Non-secure alias as the same bytes" {
    var store = try test_Store.init(null);
    defer store.deinit();
    const guest = Guest{ .store = &store };
    try guest.writeWord(memmap.sram_base, 0x1234_5678);
    const view = memmap.sram_base + memmap.ns_offset;
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try guest.readWord(view));
}

test "a store guest refuses unmapped and region-straddling access" {
    var store = try test_Store.init(null);
    defer store.deinit();
    const guest = Guest{ .store = &store };
    try std.testing.expectError(Error.Unmapped, guest.readWord(0x9000_0000));
    try std.testing.expectError(Error.Unmapped, guest.writeWord(0x9000_0000, 1));
    const last = memmap.dtcm_end - 2;
    try std.testing.expectError(Error.Unmapped, guest.readWord(last));
}

test "a store guest maps a window once and reads and writes through it" {
    var store = try test_Store.init(null);
    defer store.deinit();
    const guest = Guest{ .store = &store };
    try std.testing.expectError(Error.Unmapped, guest.readWord(0x02E0_7600));
    try guest.map(0x02E0_7000, 0x1000);
    try guest.writeWord(0x02E0_7600, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try guest.readWord(0x02E0_7600));
    // HUM Table 59.15 extra-MRAM holes remain unmapped even inside a mapped page.
    try std.testing.expectError(Error.Unmapped, guest.readWord(0x02E0_75FC));
    try std.testing.expectError(Error.Unmapped, guest.readWord(0x02E0_7700));
    try std.testing.expectError(Error.Unmapped, guest.readWord(0x02E0_7840));
    try std.testing.expectError(Error.Unmapped, guest.writeWord(0x02E0_7700, 0));
    try std.testing.expectError(error.Mapped, guest.map(0x02E0_7000, 0x1000));
}

test {
    _ = bus;
}
