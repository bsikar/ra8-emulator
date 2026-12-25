//! Vendor board wiring profiles outside shared RA8 board wiring (ADR 0004).
const std = @import("std");

pub const himax = @import("vendor/himax/himax.zig");
pub const renesas = @import("vendor/renesas/renesas.zig");

test {
    std.testing.refAllDecls(@This());
}

test "vendor board namespace exports Renesas and Himax board wiring" {
    try std.testing.expect(@TypeOf(renesas.fpb_ra8e1.attach) != void);
    try std.testing.expect(@TypeOf(renesas.fpb_ra4t1.attachBlocks) != void);
    try std.testing.expectEqual(@as(u64, 24_000_000), himax.grove_vision_ai_v2.timer_hz);
}

const test_board = @import("board.zig");
const test_chip = @import("ra8_chip");
const test_switches = @import("switches.zig");
const test_wiring = @import("wiring.zig");

test "every catalog machine attaches cleanly onto Bus with zero overlapping or out-of-window blocks" {
    const catalog = test_chip.core.machine.catalog;
    const registry = test_chip.periph.registry;
    const Store = test_chip.core.cpu.memory.store.Store;
    var ra8d2_blocks: usize = 0;
    var ra8p1_blocks: usize = 0;

    for (catalog.all) |machine| {
        var store = try Store.initFor(null, machine.memory);
        defer store.deinit();
        const board = try std.testing.allocator.create(test_board.Board);
        defer std.testing.allocator.destroy(board);
        board.* = test_board.Board.init(std.testing.allocator);
        defer board.deinit();
        board.machine = machine;

        try test_wiring.attachBlocks(board, .{ .store = &store });
        try std.testing.expect(board.bus.count <= registry.max_blocks);
        if (machine.memory.resolvedPeripherals() == .none) {
            try std.testing.expectEqual(@as(usize, 0), board.bus.count);
        } else {
            try std.testing.expect(board.bus.count > 0);
        }
        for (board.bus.blocks[0..board.bus.count], 0..) |b, i| {
            try std.testing.expect(b.name.len > 0);
            try std.testing.expect(b.size > 0);
            try std.testing.expect(b.end() <= (@as(u64, 1) << 32));
            try std.testing.expect(machine.memory.inMmio(b.base, b.size));
            for (board.bus.blocks[i + 1 .. board.bus.count]) |o| {
                try std.testing.expect(!(b.base < o.end() and o.base < b.end()));
            }
        }
        if (std.mem.eql(u8, machine.name, "ra8d2")) ra8d2_blocks = board.bus.count;
        if (std.mem.eql(u8, machine.name, "ra8p1")) ra8p1_blocks = board.bus.count;
    }
    try std.testing.expectEqual(ra8d2_blocks + 1, ra8p1_blocks);
}

test "EK-RA8D2 user switch table has unique names, pads, and IRQ numbers within port limits" {
    const sws = test_switches.user;
    try std.testing.expect(sws.len > 0);
    for (sws, 0..) |s, i| {
        try std.testing.expect(s.name.len > 0);
        try std.testing.expect(s.port < 12);
        try std.testing.expect(s.irq < 32);
        for (sws[i + 1 ..]) |o| {
            try std.testing.expect(!std.mem.eql(u8, s.name, o.name));
            try std.testing.expect(!(s.port == o.port and s.pin == o.pin));
            try std.testing.expect(s.irq != o.irq);
        }
    }
}
