//! Renesas RA8P1 dual-core MCU definition (RA8D2 cores and memory map plus Ethos-U55 NPU).
const cores = @import("../../core/part/cores.zig");
const Machine = @import("../../core/machine/machine.zig").Machine;
const memory = @import("../../core/machine/memory.zig");

pub const machine: Machine = .{
    .name = "ra8p1",
    .label = "RA8P1",
    .cores = .{ .primary = cores.cpu0, .second = cores.cpu1 },
    .memory = &memory.ra8,
    .part = .ra8p1,
};

/// Silicon capacities and board-supported memory limits for RA8P1
/// (R7KA8P1KFLCAC), aligned with RA8P1 HUM R01UH1064EJ0130 Sec 2.1.1
/// (pp. 111-112), Sec 2.16.1.1 Table 2.34 (p. 160), and firmware
/// `ra8_board_ra8p1_limit_t` (RA8FW-336, RA8EMU-1373).
pub const limits = struct {
    pub const mram_bytes: u32 = 0x0010_0000;
    pub const user_sram_bytes: u32 = 0x001A_0000;
    pub const sram_island_bytes: u32 = 0x0020_0000;
    pub const m85_itcm_bytes: u32 = 0x0002_0000;
    pub const m85_dtcm_bytes: u32 = 0x0002_0000;
    pub const m85_icache_bytes: u32 = 0x0000_4000;
    pub const m85_dcache_bytes: u32 = 0x0000_4000;
    pub const m33_ctcm_bytes: u32 = 0x0001_0000;
    pub const m33_stcm_bytes: u32 = 0x0001_0000;
    pub const m33_ccache_bytes: u32 = 0x0000_4000;
    pub const m33_scache_bytes: u32 = 0x0000_4000;
    pub const m85_tcm_floor_bytes: u32 = 0x0001_0000;
    pub const sram0_bytes: u32 = 0x000F_FF00;
    pub const noinit_bytes: u32 = 0x0000_0100;
    pub const ns_sram_bytes: u32 = 0x000A_0000;
    pub const cpu1_mram_bytes: u32 = 0x0004_0000;
    pub const cpu1_sram_bytes: u32 = 0x0001_0000;
    pub const sdram_bytes: u32 = 0x0400_0000;
};
