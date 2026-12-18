//! The Zig core's memory bus over a memory.Guest (RA8EMU-534).
const std = @import("std");

const bus = @import("../../bus.zig");
const Guest = @import("guest.zig").Guest;
const MemoryBus = @import("../bus.zig").MemoryBus;

const chip_root = @import("../../../../root.zig");

pub const GuestBus = union(enum) {
    store: MemoryBus,

    /// The bus over `memory`. `fast` opens direct internal MRAM/SRAM only;
    /// external memory remains on the vtable so timing is never bypassed.
    pub fn of(memory: *const Guest, fast: bool) GuestBus {
        return .{ .store = .{ .store = memory.store, .initiator = memory.initiator, .fast_enabled = fast } };
    }

    pub fn view(self: *GuestBus) bus.Bus {
        return switch (self.*) {
            .store => |*memory| memory.view(),
        };
    }
};

const memmap = chip_root.core.memmap;

const registry = chip_root.periph.registry;

const Store = chip_root.core.cpu.memory.store.Store;

const test_Guest = chip_root.core.cpu.memory.guest.Guest;

const BoardBus = chip_root.core.cpu.board_bus.BoardBus;

test "a store guest gives a bus over the store, with no engine open" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest: test_Guest = .{ .store = &store };
    var memory = GuestBus.of(&guest, false);
    const view = memory.view();
    try view.writeWord(memmap.sram_base + 0x40, 0xCAFE_F00D);
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), try guest.readWord(memmap.sram_base + 0x40));
    try std.testing.expect(!view.direct.?.enabled);
}

test "the board bus runs over a store: memory and the SCS go to it" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const guest: test_Guest = .{ .store = &store };
    var board: BoardBus = .{ .memory = GuestBus.of(&guest, false), .periph = &periph };
    const view = board.view();
    try view.writeWord(memmap.sram_base + 4, 0x0BAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0x0BAD_BEEF), try guest.readWord(memmap.sram_base + 4));
    try std.testing.expectEqual(@as(u32, 0x0BAD_BEEF), try view.readWord(memmap.ns_sram_base + 4));
}
