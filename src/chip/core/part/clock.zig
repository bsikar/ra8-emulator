//! The maximum core clock of each core on each part, cited.
//!
//! Both datasheets' function-comparison tables give the same rows for the
//! dual-core parts the emulator models: CPU0 (Cortex-M85) 1 GHz max and
//! CPU1 (Cortex-M33) 250 MHz max. RA8D2 R01DS0493EJ0130 Table 1.14 p 11,
//! RA8P1 R01DS0439EJ0130 Table 1.15 p 11. These are ceilings, not the rate
//! a run's clock setup picks; per-core time accounting divides down from
//! them once the clock tree (SCKDIVCR/SCKDIVCR2) is modelled per part.

const std = @import("std");

const Part = @import("part.zig").Part;

const chip_root = @import("../../root.zig");

pub const Core = enum { cpu0, cpu1 };

pub const Clocks = struct {
    cpu0_max_hz: u32,
    cpu1_max_hz: u32,
    /// Where the ceilings come from.
    source: []const u8,

    fn maxHz(self: Clocks, core: Core) u32 {
        return switch (core) {
            .cpu0 => self.cpu0_max_hz,
            .cpu1 => self.cpu1_max_hz,
        };
    }
};

const cpu0_max_hz: u32 = 1_000_000_000;
const cpu1_max_hz: u32 = 250_000_000;

/// The core clock ceilings of `part`.
pub fn of(part: Part) Clocks {
    return switch (part) {
        .ra8d2 => .{
            .cpu0_max_hz = cpu0_max_hz,
            .cpu1_max_hz = cpu1_max_hz,
            .source = "RA8D2 DS R01DS0493EJ0130 Table 1.14 p 11",
        },
        .ra8p1 => .{
            .cpu0_max_hz = cpu0_max_hz,
            .cpu1_max_hz = cpu1_max_hz,
            .source = "RA8P1 DS R01DS0439EJ0130 Table 1.15 p 11",
        },
        .ra8e1 => .{
            .cpu0_max_hz = 360_000_000,
            .cpu1_max_hz = 0,
            .source = "RA8E1 HUM R01UH1129EJ0110 Ch 8",
        },
        .ra4t1 => .{
            .cpu0_max_hz = 100_000_000,
            .cpu1_max_hz = 0,
            .source = "RA4T1 HUM R01UH0999EJ0140 Ch 8",
        },
        .hx6538 => .{
            .cpu0_max_hz = 400_000_000,
            .cpu1_max_hz = 150_000_000,
            .source = "Himax WE2 HX6538 TRM",
        },
        .generic => .{
            .cpu0_max_hz = 100_000_000,
            .cpu1_max_hz = 0,
            .source = "Generic Cortex-M profile",
        },
    };
}

const part_clock = @This();

test "the RA8D2 runs CPU0 at up to 1 GHz and CPU1 at up to 250 MHz" {
    const clocks = part_clock.of(.ra8d2);
    try std.testing.expectEqual(@as(u32, 1_000_000_000), clocks.maxHz(.cpu0));
    try std.testing.expectEqual(@as(u32, 250_000_000), clocks.maxHz(.cpu1));
    try std.testing.expect(std.mem.indexOf(u8, clocks.source, "Table 1.14") != null);
}

test "the RA8P1 runs CPU0 at up to 1 GHz and CPU1 at up to 250 MHz" {
    const clocks = part_clock.of(.ra8p1);
    try std.testing.expectEqual(@as(u32, 1_000_000_000), clocks.maxHz(.cpu0));
    try std.testing.expectEqual(@as(u32, 250_000_000), clocks.maxHz(.cpu1));
    try std.testing.expect(std.mem.indexOf(u8, clocks.source, "Table 1.15") != null);
}

test "CPU1 tops out at a quarter of CPU0 on both parts" {
    for ([_]chip_root.core.part.Part{ .ra8d2, .ra8p1 }) |part| {
        const clocks = part_clock.of(part);
        try std.testing.expectEqual(clocks.maxHz(.cpu0), 4 * clocks.maxHz(.cpu1));
    }
}
