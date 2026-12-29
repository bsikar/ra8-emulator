//! Bus Initiator MPU (MMPU) register geometry and constants (HUM Ch 16.3,
//! ra8_hal/regs/mpu.zig).
//!
//! On RA8D2/RA8P1, RMPU sits at 0x4000_0000..0x4000_1030. Because ra8_hal
//! defines SPMON at 0x4000_0D00 (`ra8_mpu_spmon_base_addr`) where HUM Ch 16
//! places `MMPUENCEU`, MMPU attaches two non-overlapping bus windows:
//!   - Window 0: 0x4000_0000..0x4000_0D00 (MMPUOAD/PT, DMAC0/1, EDMAC, GLCDC, DRW, MIPI-DSI)
//!   - Window 1: 0x4000_0E00..0x4000_1030 (CEU regions, MIPI-CSI/VIN enable/protect/regions)
//! leaving 0x4000_0D00..0x4000_0D20 cleanly to `spmon.zig`.

pub const win_base: u32 = 0x4000_0000;

pub const Window = struct {
    base: u32,
    size: u32,
    name: []const u8,
};

pub const windows = [_]Window{
    .{ .base = 0x4000_0000, .size = 0x0D00, .name = "MMPU-LO" },
    .{ .base = 0x4000_0E00, .size = 0x0230, .name = "MMPU-HI" },
};

pub const key_mask: u16 = 0xFF00;
pub const key_value: u16 = 0xA500;
pub const bit_enable: u16 = 0x0001;
pub const bit_protect: u16 = 0x0001;
pub const bit_oad: u16 = 0x0001;

pub const ac = struct {
    pub const enable: u16 = 0x0001;
    pub const rp: u16 = 0x0002;
    pub const wp: u16 = 0x0004;
    pub const pp: u16 = 0x0008;
    pub const mask_dmac: u16 = enable | rp | wp | pp;
    pub const mask_other: u16 = enable | rp | wp;
};

pub const off = struct {
    pub const oad: u32 = 0x0000;
    pub const oadpt: u32 = 0x0004;
};

/// Bus initiator groups per HUM Ch 16 Table 16.3.
pub const Group = enum(u8) {
    dmac0 = 0,
    dmac1 = 1,
    edmac = 2,
    glcdc = 3,
    drw = 4,
    mipi_dsi = 5,
    ceu = 6,
    mipi_csi = 7,
};

pub const group_count: usize = 8;
pub const max_regions: usize = 8;

pub const GroupSpec = struct {
    ctrl_off: u32,
    region_off: u32,
    regions: u8,
    granularity: u32,
    has_sec_rpt: bool,
    has_pp: bool,
};

fn spec(ctrl: u32, reg: u32, regions: u8, gran: u32, dmac: bool) GroupSpec {
    return .{
        .ctrl_off = ctrl,
        .region_off = reg,
        .regions = regions,
        .granularity = gran,
        .has_sec_rpt = dmac,
        .has_pp = dmac,
    };
}

pub const specs = [group_count]GroupSpec{
    spec(0x0100, 0x0200, 8, 32, true),
    spec(0x0300, 0x0400, 8, 32, true),
    spec(0x0500, 0x0600, 5, 32, false),
    spec(0x0700, 0x0800, 2, 1024, false),
    spec(0x0900, 0x0A00, 3, 1024, false),
    spec(0x0B00, 0x0C00, 1, 4096, false),
    spec(0x0D00, 0x0E00, 2, 4096, false),
    spec(0x0F00, 0x1000, 3, 4096, false),
};

pub fn keyed(value: u16) bool {
    return (value & key_mask) == key_value;
}

pub fn keyedWord(bit: u16) u16 {
    return key_value | (bit & 1);
}
