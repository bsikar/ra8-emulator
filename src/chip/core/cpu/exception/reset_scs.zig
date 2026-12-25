//! Reset guest interrupt state at reboot, after the reset tick's pends.
const std = @import("std");

const alias = @import("../../../periph/scs_alias.zig");
const bus = @import("../bus.zig");
const memmap = @import("../../memmap.zig");
const nvic = @import("../../../periph/nvic/nvic.zig");
const scs_mod = @import("../../machine/scs.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

/// Standalone CPU buses may omit SCS. Every mapped bank is reset; failures
/// other than an absent bank remain errors, rather than a partial success.
pub fn clear(memory: bus.Bus) bus.Error!void {
    return clearFor(memory, nvic.irq_lines, null);
}

pub fn clearFor(memory: bus.Bus, irq_lines: u16, init_vtor: ?u32) bus.Error!void {
    try bank(memory, 0, irq_lines, init_vtor orelse 0);
    try bank(memory, alias.offset, irq_lines, 0);
}

/// Seed `SCB.VTOR` on cold reset when `init_vtor` is configured and SCS is mapped.
pub fn seedVtor(memory: bus.Bus, init_vtor: u32) bus.Error!void {
    _ = memory.readWord(memmap.scb.vtor) catch |err| switch (err) {
        error.Unmapped => return,
        else => return err,
    };
    try memory.registers().writeWord(memmap.scb.vtor, init_vtor);
}

fn bank(memory: bus.Bus, offset: u32, irq_lines: u16, reset_vtor: u32) bus.Error!void {
    _ = memory.readWord(memmap.scb.icsr + offset) catch |err| switch (err) {
        error.Unmapped => return,
        else => return err,
    };
    const words = scs_mod.irqWordsOf(irq_lines);
    const lines = [_]u32{ memmap.nvic.iser, memmap.nvic.icer, memmap.nvic.ispr, memmap.nvic.icpr, memmap.nvic.iabr };
    for (lines) |base| {
        for (0..words) |i| {
            try memory.registers().writeWord(base + offset + @as(u32, @intCast(i * 4)), 0);
        }
    }
    if (offset == 0) {
        for (0..words) |i| {
            try memory.registers().writeWord(nvic.itns.base + @as(u32, @intCast(i * 4)), 0);
        }
    }
    const ipr_words = (@min(irq_lines, nvic.max_irq_lines) + 3) / 4;
    for (0..ipr_words) |i| {
        try memory.registers().writeWord(memmap.nvic.ipr + offset + @as(u32, @intCast(i * 4)), 0);
    }
    const scb_words = [_]u32{
        memmap.scb.icsr,  memmap.scb.shcsr,
        memmap.scb.shpr1, memmap.scb.shpr2,
        memmap.scb.shpr3, memmap.syst.csr,
        memmap.syst.rvr,  memmap.syst.cvr,
    };
    for (scb_words) |at| {
        try memory.registers().writeWord(at + offset, 0);
    }
    try memory.registers().writeWord(memmap.scb.vtor + offset, reset_vtor);
}

const test_memmap = chip_root.core.memmap;

const reset = @This();

test "CPU foundation SCS reset clears last IRQ and priority words in both banks" {
    var ram = fixture.Ram{};
    const lines = [_]u32{
        test_memmap.nvic.iser,
        test_memmap.nvic.icer,
        test_memmap.nvic.ispr,
        test_memmap.nvic.icpr,
        test_memmap.nvic.iabr,
    };
    for ([_]u32{ 0, 0x20000 }) |offset| {
        for (lines) |base| {
            for (0..3) |i| {
                ram.putWord(base + offset + @as(u32, @intCast(i * 4)), 0xFFFF_FFFF);
            }
        }
        for (0..24) |i| {
            ram.putWord(test_memmap.nvic.ipr + offset + @as(u32, @intCast(i * 4)), 0xFFFF_FFFF);
        }
        ram.putWord(test_memmap.scb.shcsr + offset, 0xFFFF_FFFF);
        ram.putWord(test_memmap.scb.icsr + offset, 0xFFFF_FFFF);
    }
    for (0..3) |i| {
        ram.putWord(chip_root.periph.nvic.itns.base + @as(u32, @intCast(i * 4)), 0xFFFF_FFFF);
    }
    try reset.clear(ram.view());
    for ([_]u32{ 0, 0x20000 }) |offset| {
        for (lines) |base| {
            for (0..3) |i| {
                try std.testing.expectEqual(@as(u32, 0), ram.word(base + offset + @as(u32, @intCast(i * 4))));
            }
        }
        for (0..24) |i| {
            try std.testing.expectEqual(
                @as(u32, 0),
                ram.word(test_memmap.nvic.ipr + offset + @as(u32, @intCast(i * 4))),
            );
        }
        try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.shcsr + offset));
        try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.icsr + offset));
    }
    for (0..3) |i| {
        const addr = chip_root.periph.nvic.itns.base + @as(u32, @intCast(i * 4));
        try std.testing.expectEqual(@as(u32, 0), ram.word(addr));
    }
}

test "SCS reset bypasses firmware NVIC commands on a board bus" {
    var store = try chip_root.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    var periph = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: chip_root.core.cpu.board_bus.BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
    };
    const through = board.view();
    for ([_]u32{ 0, 0x20000 }) |offset| {
        for ([_]u32{ test_memmap.nvic.iser, test_memmap.nvic.ispr }) |base| {
            for (0..3) |i| {
                try through.registers().writeWord(base + offset + @as(u32, @intCast(i * 4)), 0xFFFF_FFFF);
            }
        }
    }
    try reset.clear(through);
    for ([_]u32{ 0, 0x20000 }) |offset| {
        for ([_]u32{ test_memmap.nvic.iser, test_memmap.nvic.ispr }) |base| {
            for (0..3) |i| {
                try std.testing.expectEqual(
                    @as(u32, 0),
                    try through.registers().readWord(base + offset + @as(u32, @intCast(i * 4))),
                );
            }
        }
    }
}

test "reset_scs clearFor seeds Secure VTOR, zeroes NS VTOR, and clears SysTick and SHPR" {
    var ram = fixture.Ram{};
    ram.putWord(test_memmap.scb.vtor, 0xDEAD_BEEF);
    ram.putWord(test_memmap.scb.vtor + 0x20000, 0xCAFE_BABE);
    ram.putWord(test_memmap.scb.shpr1, 0x1122_3344);
    ram.putWord(test_memmap.scb.shpr2, 0x5566_7788);
    ram.putWord(test_memmap.scb.shpr3, 0x99AA_BBCC);
    ram.putWord(test_memmap.syst.csr, 7);
    ram.putWord(test_memmap.syst.rvr, 1000);
    ram.putWord(test_memmap.syst.cvr, 500);

    try reset.clearFor(ram.view(), 32, 0x1000_0000);
    try std.testing.expectEqual(@as(u32, 0x1000_0000), ram.word(test_memmap.scb.vtor));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.vtor + 0x20000));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.shpr1));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.shpr2));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.shpr3));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.syst.csr));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.syst.rvr));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.syst.cvr));
}

test "reset_scs clearFor handles zero irq_lines and caps oversized irq_lines safely" {
    var ram = fixture.Ram{};
    ram.putWord(test_memmap.scb.icsr, 0xFFFF_FFFF);
    try reset.clearFor(ram.view(), 0, 0x0800_0000);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.icsr));
    try std.testing.expectEqual(@as(u32, 0x0800_0000), ram.word(test_memmap.scb.vtor));

    ram.putWord(test_memmap.nvic.ipr + 119 * 4, 0xAAAA_AAAA);
    try reset.clearFor(ram.view(), 1000, null);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.nvic.ipr + 119 * 4));
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.vtor));
}

test "reset_scs clear and seedVtor silently skip unmapped SCS bus" {
    var empty: UnmappedBus = .{};
    try reset.clear(empty.view());
    try reset.clearFor(empty.view(), 96, 0x1000_0000);
    try reset.seedVtor(empty.view(), 0x1000_0000);
}

test "reset_scs seedVtor writes VTOR on mapped SCS through registers view" {
    var ram = fixture.Ram{};
    try reset.seedVtor(ram.view(), 0x3401_0000);
    try std.testing.expectEqual(@as(u32, 0x3401_0000), ram.word(test_memmap.scb.vtor));
}

const UnmappedBus = struct {
    fn view(self: *UnmappedBus) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(_: *anyopaque, _: u32, _: []u8) bus.Error!void {
        return bus.Error.Unmapped;
    }

    fn write(_: *anyopaque, _: u32, _: []const u8) bus.Error!void {
        return bus.Error.Unmapped;
    }
};
