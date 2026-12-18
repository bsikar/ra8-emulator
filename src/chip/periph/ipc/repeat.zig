//! Which IPC reads may be repeated without being stepped (RA8EMU-602).
//!
//! A channel's STA is composed from the ring and the error latches on every
//! read and changes nothing, so a repeat of it reads the same word until a
//! store lands. Within one stretch nothing stores: the other core is not
//! running, and a store by this core spoils the watched trip anyway. RXD
//! pops a stage and never repeats; ISET, TXD and CLR are actions; the
//! padding inside a window is shadow nobody polls. The semaphore and NMI
//! region below the windows answers through ipc_sync.
const std = @import("std");

const ipc = @import("ipc.zig");
const lanes = @import("../lanes.zig");

const chip_root = @import("../../root.zig");

/// Whether `times` more reads of `offset` would each answer what the last
/// one did; when so, anything they would count is counted. Times 0 asks.
pub fn repeat(unit: *ipc.Ipc, offset: u32, width: u3, times: u64) bool {
    if (offset >= ipc.win_span) return false;
    if (offset < ipc.ch0_offset) {
        return unit.locks.repeat(offset, lanes.named(offset % 4, width), times);
    }
    const relative = offset - ipc.ch0_offset;
    if (relative / ipc.ch_stride >= ipc.ch_count) return false;
    return relative % ipc.ch_stride & ~@as(u32, 3) == ipc.off_sta;
}

const test_ipc = chip_root.periph.ipc;

const sync = chip_root.periph.ipc.sync;

fn reg(channel: usize, offset: u32) u32 {
    return test_ipc.channelAddress(channel) + offset;
}

fn withBus(unit: *test_ipc.Ipc) !chip_root.periph.registry.Bus {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    errdefer bus.deinit();
    try bus.add(unit.block());
    return bus;
}

test "every channel's STA repeats at any width and changes nothing" {
    var unit = test_ipc.Ipc.init();
    var bus = try withBus(&unit);
    defer bus.deinit();
    bus.write(reg(0, test_ipc.off_txd), 4, 0x1234);
    const before = unit;
    for (0..ipc.ch_count) |index| {
        try std.testing.expect(bus.repeat(reg(index, test_ipc.off_sta), 4, 0));
        try std.testing.expect(bus.repeat(reg(index, test_ipc.off_sta), 4, 50));
        try std.testing.expect(bus.repeat(reg(index, test_ipc.off_sta) + 2, 1, 3));
    }
    try std.testing.expect(std.meta.eql(before.channels, unit.channels));
}

test "repeated STA reads are counted as reads" {
    var unit = test_ipc.Ipc.init();
    var bus = try withBus(&unit);
    defer bus.deinit();
    _ = bus.read(reg(2, test_ipc.off_sta), 4);
    const reads = bus.counters.reads;
    try std.testing.expect(bus.repeat(reg(2, test_ipc.off_sta), 4, 7));
    try std.testing.expectEqual(reads + 7, bus.counters.reads);
}

test "RXD, the actions and the window padding never repeat" {
    var unit = test_ipc.Ipc.init();
    var bus = try withBus(&unit);
    defer bus.deinit();
    const refused = [_]u32{ test_ipc.off_rxd, test_ipc.off_iset, test_ipc.off_txd, test_ipc.off_clr, 0x14, 0x1C };
    for (refused) |offset| {
        try std.testing.expect(!bus.repeat(reg(1, offset), 4, 4));
    }
}

test "the semaphore region still answers through the locks" {
    var unit = test_ipc.Ipc.init();
    var bus = try withBus(&unit);
    defer bus.deinit();
    const address = test_ipc.win_base + sync.semOffset(3);
    try std.testing.expect(!bus.repeat(address, 4, 2));
    _ = bus.read(address, 4);
    try std.testing.expect(bus.repeat(address, 4, 2));
    try std.testing.expectEqual(@as(u32, 2), unit.locks.semaphores[3].contentions);
}
