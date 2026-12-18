//! Which Security state an exception is taken to (RA8EMU-168).
//!
//! From Secure, an interrupt whose NVIC_ITNS bit is set is Non-secure and
//! every other exception stays Secure. From Non-secure, SecureFault is
//! always Secure, and HardFault, NMI and BusFault are Secure unless
//! AIRCR.BFHFNMINS hands them to Non-secure; interrupts stay Non-secure
//! (ITNS clear on an interrupt pended from Non-secure is not modelled).
//! PendSV is banked: the copy it was pended in decides (RA8EMU-439).
//! SysTick is banked the same way now that each Security state has its own
//! timer (RA8EMU-438, RA8EMU-154).
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const memmap = @import("../../memmap.zig");

const fixture = @import("test_ram.zig");

/// AIRCR.BFHFNMINS.
pub const bfhfnmins: u32 = 1 << 13;

/// NVIC_ITNS0; one bit per interrupt, 32 to a word. A bus with no NVIC
/// behind it reads zero, so every interrupt stays Secure.
pub const itns: u32 = 0xE000_E380;

pub fn secure(cpu: *const Cpu, number: u9) bool {
    if (number == 14) return !cpu.entering_non_secure;
    if (number == 15) return !cpu.entering_non_secure;
    if (cpu.banked.current == .secure) return number < 16 or !nonSecureIrq(cpu, number - 16);
    return switch (number) {
        7 => true,
        2, 3, 5 => blk: {
            const aircr = cpu.bus.readWord(memmap.scb.aircr) catch 0;
            break :blk aircr & bfhfnmins == 0;
        },
        else => false,
    };
}

fn nonSecureIrq(cpu: *const Cpu, irq: u9) bool {
    if (irq >= cpu.profile.irq_lines) return false;
    const word = cpu.bus.readWord(itns +% @as(u32, irq / 32) * 4) catch 0;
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
    for ([_]u9{ 4, 6, 11, 12, 16, 60 }) |number| {
        try std.testing.expect(!target.secure(&cpu, number));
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
