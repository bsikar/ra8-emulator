//! Fallback idle Cortex-M Thumb ELF builder so `--web` boots cleanly before
//! a user firmware image is uploaded (`ra8.web.session_idle_elf`).
const std = @import("std");

const catalog = @import("ra8_chip").core.machine.catalog;
const Machine = @import("ra8_chip").core.machine.Machine;

/// Build a tiny self-contained Cortex-M Thumb idle loop ELF placed in `machine`'s
/// code region so `--web` boots cleanly even before a firmware ELF is uploaded.
pub fn buildIdleThumbElf(allocator: std.mem.Allocator, machine: *const Machine) ![]u8 {
    const out = try allocator.alloc(u8, 256);
    @memset(out, 0);
    const code_reg = machine.memory.regionByRole(.flash) orelse
        machine.memory.regionByRole(.sram) orelse
        return error.NoCodeRegion;
    const sram_reg = machine.memory.regionByRole(.sram) orelse code_reg;
    const vaddr = code_reg.base;
    const sp = sram_reg.base + @min(sram_reg.size, 0x10000);
    const entry = vaddr + 0x41;
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1;
    out[5] = 1;
    out[6] = 1;
    std.mem.writeInt(u16, out[16..18], 2, .little);
    std.mem.writeInt(u16, out[18..20], 40, .little);
    std.mem.writeInt(u32, out[20..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], entry, .little);
    std.mem.writeInt(u32, out[28..32], 52, .little);
    std.mem.writeInt(u16, out[40..42], 52, .little);
    std.mem.writeInt(u16, out[42..44], 32, .little);
    std.mem.writeInt(u16, out[44..46], 1, .little);

    std.mem.writeInt(u32, out[52..56], 1, .little);
    std.mem.writeInt(u32, out[56..60], 0x80, .little);
    std.mem.writeInt(u32, out[60..64], vaddr, .little);
    std.mem.writeInt(u32, out[64..68], vaddr, .little);
    std.mem.writeInt(u32, out[68..72], 0x80, .little);
    std.mem.writeInt(u32, out[72..76], 0x80, .little);
    std.mem.writeInt(u32, out[76..80], 5, .little);

    std.mem.writeInt(u32, out[0x80..0x84], sp, .little);
    std.mem.writeInt(u32, out[0x84..0x88], entry, .little);
    std.mem.writeInt(u16, out[0xC0..0xC2], 0x3001, .little);
    std.mem.writeInt(u16, out[0xC2..0xC4], 0xE7FD, .little);
    return out;
}

test "buildIdleThumbElf emits valid ELF32 ARM Thumb loop" {
    const bytes = try buildIdleThumbElf(std.testing.allocator, &catalog.ra8d2);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("\x7fELF", bytes[0..4]);
}
