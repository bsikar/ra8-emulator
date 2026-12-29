//! VIN0 register map and bitfield constants (HUM Ch 67, ra8_hal/regs/vin.zig).

/// VIN0 Secure base address (Non-secure alias 0x5034_7400 folded by Bus).
pub const win_base: u32 = 0x4034_7400;
/// Covers MC (+0x000) through CSCE4 (+0x30C).
pub const win_span: u32 = 0x310;
pub const word_count: usize = win_span / 4;

pub const off = struct {
    pub const mc: u32 = 0x000;
    pub const ms: u32 = 0x004;
    pub const fc: u32 = 0x008;
    pub const slprc: u32 = 0x00C;
    pub const elprc: u32 = 0x010;
    pub const spprc: u32 = 0x014;
    pub const epprc: u32 = 0x018;
    pub const csi_ifmd: u32 = 0x020;
    pub const csifld: u32 = 0x024;
    pub const is: u32 = 0x02C;
    pub const mb1: u32 = 0x030;
    pub const mb2: u32 = 0x034;
    pub const mb3: u32 = 0x038;
    pub const lc: u32 = 0x03C;
    pub const ie: u32 = 0x040;
    pub const ints: u32 = 0x044;
    pub const si: u32 = 0x048;
    pub const mtcstop: u32 = 0x054;
    pub const dmr: u32 = 0x058;
    pub const uvaof: u32 = 0x060;
    pub const uds_ctrl: u32 = 0x080;
    pub const uds_scale: u32 = 0x084;
    pub const uds_pass_bwidth: u32 = 0x090;
    pub const uds_clip_size: u32 = 0x0A4;
    pub const lutp: u32 = 0x100;
    pub const lutd: u32 = 0x104;
    pub const yccr1: u32 = 0x228;
    pub const yccr2: u32 = 0x22C;
    pub const yccr3: u32 = 0x230;
    pub const cbccr1: u32 = 0x234;
    pub const cbccr2: u32 = 0x238;
    pub const cbccr3: u32 = 0x23C;
    pub const crccr1: u32 = 0x240;
    pub const crccr2: u32 = 0x244;
    pub const crccr3: u32 = 0x248;
    pub const csce1: u32 = 0x300;
    pub const csce2: u32 = 0x304;
    pub const csce3: u32 = 0x308;
    pub const csce4: u32 = 0x30C;
};

pub const mc = struct {
    pub const me: u32 = 0x0000_0001;
    pub const bps: u32 = 0x0000_0002;
    pub const im: u32 = 0x0000_0018;
    pub const en: u32 = 0x0000_0040;
    pub const dc: u32 = 0x0000_C000;
    pub const inf: u32 = 0x0007_0000;
    pub const lute: u32 = 0x0010_0000;
    pub const st: u32 = 0x0040_0000;
    pub const dc2: u32 = 0x0100_0000;
    pub const yuv444: u32 = 0x0200_0000;
    pub const scle: u32 = 0x0400_0000;
    pub const clp: u32 = 0x3000_0000;
};

pub const fc = struct {
    pub const single: u32 = 0x0000_0001;
    pub const cc: u32 = 0x0000_0002;
    pub const mask: u32 = single | cc;
};

pub const ms = struct {
    pub const ca: u32 = 0x0000_0001;
    pub const av: u32 = 0x0000_0002;
    pub const fs: u32 = 0x0000_0004;
    pub const fbs_shift: u5 = 3;
    pub const ma: u32 = 0x0001_0000;
    pub const fms_shift: u5 = 19;
};

pub const int = struct {
    pub const fos: u32 = 0x0000_0001;
    pub const eof: u32 = 0x0000_0002;
    pub const scanline: u32 = 0x0000_0004;
    pub const field: u32 = 0x0000_0010;
    pub const fme: u32 = 0x0000_0020;
    pub const prcliph: u32 = 0x0000_0100;
    pub const prclipv: u32 = 0x0000_0200;
    pub const resp_ovf: u32 = 0x0000_4000;
    pub const axi_err: u32 = 0x0000_8000;
    pub const vsync_d: u32 = 0x0001_0000;
    pub const vsync_a: u32 = 0x0002_0000;
    pub const field2: u32 = 0x8000_0000;
    pub const w1c_mask: u32 = 0x8000_8001;
    pub const all: u32 = 0x8003_C737;
};

pub const mtcstop = struct {
    pub const req: u32 = 0x0000_0001;
    pub const ack: u32 = 0x0000_0002;
    pub const outstand: u32 = 0x003F_0000;
};

pub const lut = struct {
    pub const entries: usize = 256;
    pub const ptr_mask: u32 = 0x3FF;
    pub const cr_shift: u5 = 0;
    pub const cb_shift: u5 = 10;
    pub const y_shift: u5 = 20;
    pub const data_cr_shift: u5 = 0;
    pub const data_cb_shift: u5 = 8;
    pub const data_y_shift: u5 = 16;
};

pub const addr_mask: u32 = 0xFFFF_FF80;
pub const preclip_mask: u32 = 0x0000_0FFF;
pub const stride_mask: u32 = 0x0000_1FFF;

/// Hardware reset defaults for CSC registers (HUM Ch 67.2.21 & 67.2.25).
pub const defaults = struct {
    pub const yccr3: u32 = 0x0080_0000;
    pub const csce1: u32 = 0x0001_129F;
    pub const csce2: u32 = 0x0100_0800;
};
