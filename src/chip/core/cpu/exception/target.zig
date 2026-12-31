//! Which Security state an exception is taken to (RA8EMU-168).
//!
//! External interrupts (number >= 16) always follow NVIC_ITNS regardless of
//! the current Security state: ITNS == 0 targets Secure (VTOR_S) and ITNS == 1
//! targets Non-secure (VTOR_NS). From Secure, all other exceptions stay Secure.
//! From Non-secure, SecureFault is always Secure, and HardFault, NMI and
//! BusFault are Secure unless AIRCR.BFHFNMINS hands them to Non-secure.
//! PendSV is banked: the copy it was pended in decides (RA8EMU-439).
//! SysTick is banked the same way now that each Security state has its own
//! timer (RA8EMU-438, RA8EMU-154).
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const memmap = @import("../../memmap.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");
const test_entry = @import("entry.zig");
const test_regs = @import("../regs.zig");

/// AIRCR.BFHFNMINS.
const bfhfnmins: u32 = 1 << 13;

/// NVIC_ITNS0; one bit per interrupt, 32 to a word. A bus with no NVIC
/// behind it reads zero, so every interrupt stays Secure.
pub const itns: u32 = 0xE000_E380;

pub fn secure(cpu: *const Cpu, number: u9) bool {
    if (number == 14) return !cpu.entering_non_secure;
    if (number == 15) return !cpu.entering_non_secure;
    if (number >= 16) return !nonSecureIrq(cpu, number - 16);
    if (cpu.banked.current == .secure) return true;
    return switch (number) {
        7 => true,
        2, 3, 5 => blk: {
            const aircr = cpu.bus.registers().readWord(memmap.scb.aircr) catch 0;
            break :blk aircr & bfhfnmins == 0;
        },
        else => false,
    };
}

fn nonSecureIrq(cpu: *const Cpu, irq: u9) bool {
    if (irq >= cpu.profile.irq_lines) return false;
    const word = cpu.bus.registers().readWord(itns +% @as(u32, irq / 32) * 4) catch 0;
    return word >> @intCast(irq % 32) & 1 != 0;
}

const target = @This();

const test_aircr: u32 = 0xE000_ED0C;

test "from Secure every exception stays Secure" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    for ([_]u9{ 2, 3, 5, 7, 11, 14, 15, 16, 60 }) |number| {
        try std.testing.expect(target.secure(&cpu, number));
    }
}

test "from Non-secure SecureFault, HardFault, NMI and BusFault go Secure" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    for ([_]u9{ 2, 3, 5, 7 }) |number| {
        try std.testing.expect(target.secure(&cpu, number));
    }
    for ([_]u9{ 4, 6, 11, 12 }) |number| {
        try std.testing.expect(!target.secure(&cpu, number));
    }
    // External IRQs with NVIC_ITNS == 0 target Secure even while Non-secure runs.
    for ([_]u9{ 16, 60 }) |number| {
        try std.testing.expect(target.secure(&cpu, number));
    }
    // PendSV and SysTick from the Secure copy stay Secure (RA8EMU-439,
    // RA8EMU-154).
    for ([_]u9{ 14, 15 }) |number| {
        try std.testing.expect(target.secure(&cpu, number));
    }
}

test "BFHFNMINS hands HardFault, NMI and BusFault to Non-secure" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    ram.putWord(test_aircr, target.bfhfnmins);
    for ([_]u9{ 2, 3, 5 }) |number| {
        try std.testing.expect(!target.secure(&cpu, number));
    }
    try std.testing.expect(target.secure(&cpu, 7));
}

test "SysTick and PendSV from the Non-secure copy go Non-secure from Secure" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.entering_non_secure = true;
    for ([_]u9{ 14, 15 }) |number| {
        try std.testing.expect(!target.secure(&cpu, number));
    }
    for ([_]u9{ 3, 11, 16 }) |number| {
        try std.testing.expect(target.secure(&cpu, number));
    }
}

test "Secure external IRQ arriving during Non-secure execution routes to Secure state and VTOR_S" {
    const BoardBus = chip_root.core.cpu.board_bus.BoardBus;
    const Store = chip_root.core.cpu.memory.store.Store;
    const registry = chip_root.periph.registry;

    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();

    const s_table: u32 = 0x2000_0000;
    const ns_table: u32 = 0x2000_0400;
    const s_handler: u32 = 0x2000_0800;
    const ns_handler: u32 = 0x2000_0900;
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
    };
    var cpu: Cpu = .{ .bus = board.view() };
    board.security = &cpu.banked;
    try cpu.bus.writeWord(memmap.scb.vtor, s_table);
    try cpu.bus.writeWord(memmap.scb.vtor_ns, ns_table);
    try cpu.bus.writeWord(s_table + 16 * 4, s_handler | 1);
    try cpu.bus.writeWord(ns_table + 16 * 4, ns_handler | 1);
    try cpu.bus.writeWord(s_table + 17 * 4, s_handler | 1);
    try cpu.bus.writeWord(ns_table + 17 * 4, ns_handler | 1);
    try cpu.bus.writeWord(target.itns, 1 << 1);

    cpu.regs.msp = 0x2000_2000;
    cpu.banked.other.msp = 0x2000_3000;
    cpu.regs.xpsr = test_regs.xpsr_bits.thumb;
    cpu.banked.switchTo(&cpu.regs, .non_secure);

    try std.testing.expect(target.secure(&cpu, 16));
    try std.testing.expect(!target.secure(&cpu, 17));
    try std.testing.expectEqual(s_handler | 1, try test_entry.handlerOf(&cpu, 16));
    try std.testing.expectEqual(ns_handler | 1, try test_entry.handlerOf(&cpu, 17));

    _ = try test_entry.take(&cpu, 16, 0x2000_1000);
    try std.testing.expectEqual(chip_root.core.banked.State.secure, cpu.banked.current);
    try std.testing.expectEqual(s_handler, cpu.regs.pc);
}

test "Non-secure IRQ arriving during Non-secure execution stays Non-secure and uses VTOR_NS" {
    const BoardBus = chip_root.core.cpu.board_bus.BoardBus;
    const Store = chip_root.core.cpu.memory.store.Store;
    const registry = chip_root.periph.registry;

    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();

    const s_table: u32 = 0x2000_0000;
    const ns_table: u32 = 0x2000_0400;
    const s_handler: u32 = 0x2000_0800;
    const ns_handler: u32 = 0x2000_0900;
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
    };
    var cpu: Cpu = .{ .bus = board.view() };
    board.security = &cpu.banked;
    try cpu.bus.writeWord(memmap.scb.vtor, s_table);
    try cpu.bus.writeWord(memmap.scb.vtor_ns, ns_table);
    try cpu.bus.writeWord(s_table + 17 * 4, s_handler | 1);
    try cpu.bus.writeWord(ns_table + 17 * 4, ns_handler | 1);
    try cpu.bus.writeWord(target.itns, 1 << 1);

    cpu.regs.msp = 0x2000_2000;
    cpu.banked.other.msp = 0x2000_3000;
    cpu.regs.xpsr = test_regs.xpsr_bits.thumb;
    cpu.banked.switchTo(&cpu.regs, .non_secure);

    _ = try test_entry.take(&cpu, 17, 0x2000_1000);
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(ns_handler, cpu.regs.pc);
}
