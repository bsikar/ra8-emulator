//! Per-MCU ELC event number table parameterized by `PeripheralSet`.
//!
//! Dual-core RA8D2/RA8P1 values match HUM R01UH1065EJ / FSP `bsp_elc.h`.
//! Single-core RA8E1 values match HUM R01UH1129EJ0110 Table 13.4 and
//! Renesas FSP `ra/fsp/src/bsp/mcu/ra8e1/bsp_elc.h`.
const std = @import("std");

const PeripheralSet = @import("../../core/machine/memory.zig").PeripheralSet;

/// Event IDs emitted by on-chip peripherals that vary between RA8 families.
pub const ChipEventTable = struct {
    gpt0_overflow: u16,
    agt0_int: u16,
    ulpt0_int: u16,
    rtc_alarm: u16,
    rtc_periodic: u16,
    dmac0_int: u16,
    elc_swevt0: u16,
    can0_rxf: u16,
    usbfs_int: u16,
    sci_console_channel: usize,
    sci_rxi: u16,
    sci_txi: u16,
    sci_tei: u16,

    /// Canonical RA8D2 / RA8P1 dual-core ELC event table.
    pub const ra8_dual: ChipEventTable = .{
        .gpt0_overflow = 0x0C1,
        .agt0_int = 0x0DF,
        .ulpt0_int = 0x080,
        .rtc_alarm = 0x0BB,
        .rtc_periodic = 0x0BC,
        .dmac0_int = 0x0E0,
        .elc_swevt0 = 0x0CC,
        .can0_rxf = 0x33D,
        .usbfs_int = 0x09A,
        .sci_console_channel = 8,
        .sci_rxi = 0x122,
        .sci_txi = 0x123,
        .sci_tei = 0x124,
    };

    /// Single-core RA8E1 ELC event table (`R01UH1129EJ0110` Table 13.4).
    pub const ra8e1: ChipEventTable = .{
        .gpt0_overflow = 0x0A7,
        .agt0_int = 0x046,
        .ulpt0_int = 0x040,
        .rtc_alarm = 0x055,
        .rtc_periodic = 0x056,
        .dmac0_int = 0x011,
        .elc_swevt0 = 0x083,
        .can0_rxf = 0x185,
        .usbfs_int = 0x05A,
        .sci_console_channel = 9,
        .sci_rxi = 0x163,
        .sci_txi = 0x164,
        .sci_tei = 0x165,
    };

    pub fn forPeripheralSet(set: PeripheralSet) ChipEventTable {
        return switch (set) {
            .ra8e1 => ra8e1,
            else => ra8_dual,
        };
    }
};

test "ChipEventTable returns distinct RA8D2/RA8P1 and RA8E1 ELC event tables" {
    const dual = ChipEventTable.forPeripheralSet(.ra8_dual);
    const e1 = ChipEventTable.forPeripheralSet(.ra8e1);

    try std.testing.expectEqual(@as(u16, 0x0C1), dual.gpt0_overflow);
    try std.testing.expectEqual(@as(u16, 0x0DF), dual.agt0_int);
    try std.testing.expectEqual(@as(u16, 0x080), dual.ulpt0_int);
    try std.testing.expectEqual(@as(u16, 0x0BB), dual.rtc_alarm);
    try std.testing.expectEqual(@as(u16, 0x0BC), dual.rtc_periodic);
    try std.testing.expectEqual(@as(u16, 0x0E0), dual.dmac0_int);
    try std.testing.expectEqual(@as(u16, 0x0CC), dual.elc_swevt0);
    try std.testing.expectEqual(@as(u16, 0x33D), dual.can0_rxf);
    try std.testing.expectEqual(@as(u16, 0x09A), dual.usbfs_int);
    try std.testing.expectEqual(@as(usize, 8), dual.sci_console_channel);

    try std.testing.expectEqual(@as(u16, 0x0A7), e1.gpt0_overflow);
    try std.testing.expectEqual(@as(u16, 0x046), e1.agt0_int);
    try std.testing.expectEqual(@as(u16, 0x040), e1.ulpt0_int);
    try std.testing.expectEqual(@as(u16, 0x055), e1.rtc_alarm);
    try std.testing.expectEqual(@as(u16, 0x056), e1.rtc_periodic);
    try std.testing.expectEqual(@as(u16, 0x011), e1.dmac0_int);
    try std.testing.expectEqual(@as(u16, 0x083), e1.elc_swevt0);
    try std.testing.expectEqual(@as(u16, 0x185), e1.can0_rxf);
    try std.testing.expectEqual(@as(u16, 0x05A), e1.usbfs_int);
    try std.testing.expectEqual(@as(usize, 9), e1.sci_console_channel);
    try std.testing.expectEqual(@as(u16, 0x163), e1.sci_rxi);
}
