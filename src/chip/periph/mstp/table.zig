//! Address-to-MSTPCRx bit mapping table for RA8D2/RA8P1 and RA8E1 overrides
//! (HUM Ch 11.2.6..11.2.10; `ra8_hal/regs/mstp.zig`).
const std = @import("std");

/// Pack a module-stop id as `(register << 8) | bit`.
pub fn id(register: u16, bit: u16) u16 {
    return (register << 8) | bit;
}

pub const reg_a: u16 = 0;
pub const reg_b: u16 = 1;
pub const reg_c: u16 = 2;
pub const reg_d: u16 = 3;
pub const reg_e: u16 = 4;

pub const gpt_base: u32 = 0x4032_2000;
pub const acmphs_base: u32 = 0x4023_6000;

// MSTPCRA, HUM 11.2.6.
const ids_npu = [_]u16{id(reg_a, 16)};

// MSTPCRB, HUM 11.2.7: SCI0..SCI9 are bits 31 down to 22.
const ids_sci = [_]u16{
    id(reg_b, 31), id(reg_b, 30), id(reg_b, 29), id(reg_b, 28), id(reg_b, 27),
    id(reg_b, 26), id(reg_b, 25), id(reg_b, 24), id(reg_b, 23), id(reg_b, 22),
};
const ids_spi = [_]u16{ id(reg_b, 19), id(reg_b, 18) };
const ids_dotf = [_]u16{ id(reg_b, 16), id(reg_b, 17) };
const ids_xspi = [_]u16{id(reg_b, 16)};
const ids_usbhs = [_]u16{id(reg_b, 12)};
const ids_usbfs = [_]u16{id(reg_b, 11)};
const ids_riic = [_]u16{ id(reg_b, 9), id(reg_b, 8), id(reg_b, 7) };
const ids_i3c = [_]u16{id(reg_b, 4)};

// MSTPCRC, HUM 11.2.8.
const ids_rswitch = [_]u16{id(reg_c, 30)};
const ids_canfd0 = [_]u16{id(reg_c, 27)};
const ids_canfd1 = [_]u16{id(reg_c, 26)};
const ids_pdm = [_]u16{id(reg_c, 24)};
const ids_mipi_csi = [_]u16{id(reg_c, 17)};
const ids_ceu = [_]u16{id(reg_c, 16)};
const ids_doc = [_]u16{id(reg_c, 13)};
const ids_sdhi = [_]u16{id(reg_c, 12)};
const ids_sdhi1 = [_]u16{id(reg_c, 11)};
const ids_mipi_dsi = [_]u16{id(reg_c, 10)};
const ids_ssie = [_]u16{ id(reg_c, 8), id(reg_c, 7) };
const ids_drw = [_]u16{id(reg_c, 6)};
const ids_glcdc = [_]u16{id(reg_c, 4)};
const ids_crc = [_]u16{id(reg_c, 1)};
const ids_cac = [_]u16{id(reg_c, 0)};

// MSTPCRD, HUM 11.2.9.
const ids_acmphs = [_]u16{ id(reg_d, 28), id(reg_d, 27), id(reg_d, 26), id(reg_d, 25) };
// RA8E1 MSTPCRD (R01UH1129EJ0110 Â§10.2.4): ACMPHS0..1 -> b28..b27, ACMPHS2..3 absent.
const ids_acmphs_ra8e1 = [_]?u16{ id(reg_d, 28), id(reg_d, 27), null, null };
const ids_tsn = [_]u16{id(reg_d, 22)};
const ids_adc = [_]u16{id(reg_d, 21)};
const ids_dac = [_]u16{ id(reg_d, 20), id(reg_d, 19) };
const ids_poeg = [_]u16{ id(reg_d, 14), id(reg_d, 13), id(reg_d, 12), id(reg_d, 11) };
const ids_agt = [_]u16{ id(reg_d, 5), id(reg_d, 4) };

// MSTPCRE, HUM 11.2.10. GPT4..GPT9 share one bit, MSTPE27.
const ids_gpt = [_]u16{
    id(reg_e, 31), id(reg_e, 30), id(reg_e, 29), id(reg_e, 28), id(reg_e, 27),
    id(reg_e, 27), id(reg_e, 27), id(reg_e, 27), id(reg_e, 27), id(reg_e, 27),
    id(reg_e, 21), id(reg_e, 20), id(reg_e, 19), id(reg_e, 18),
};
// RA8E1 MSTPCRE (R01UH1129EJ0110 Â§10.2.5): GPT0..5 -> b31..b26, GPT6..9 absent.
const ids_gpt_ra8e1 = [_]?u16{
    id(reg_e, 31), id(reg_e, 30), id(reg_e, 29), id(reg_e, 28), id(reg_e, 27),
    id(reg_e, 26), null,          null,          null,          null,
    id(reg_e, 21), id(reg_e, 20), id(reg_e, 19), id(reg_e, 18),
};
const ids_ulpt = [_]u16{ id(reg_e, 9), id(reg_e, 8) };

/// One strided run of instances sharing a mapping shape: instance i lives at
/// `base + stride * i` and is governed by `ids[i]`.
pub const Family = struct {
    base: u32,
    stride: u32,
    ids: []const u16,
    name: []const u8,
    /// True when the peripheral does not exist on RA8E1 and must not be gated there.
    ra8e1_absent: bool = false,

    pub fn span(self: *const Family) u64 {
        return @as(u64, self.stride) * self.ids.len;
    }
};

/// Every peripheral family this gate governs.
pub const families = [_]Family{
    .{ .base = 0x4014_0000, .stride = 0x1000, .ids = &ids_npu, .name = "NPU", .ra8e1_absent = true },
    .{ .base = 0x4035_8000, .stride = 0x100, .ids = &ids_sci, .name = "SCI" },
    .{ .base = 0x4035_C000, .stride = 0x100, .ids = &ids_spi, .name = "SPI" },
    .{ .base = 0x4025_E000, .stride = 0x100, .ids = &ids_riic, .name = "RIIC" },
    .{ .base = 0x4035_F000, .stride = 0x400, .ids = &ids_i3c, .name = "I3C" },
    .{ .base = 0x4025_0000, .stride = 0x200, .ids = &ids_usbfs, .name = "USBFS" },
    .{ .base = 0x4035_1000, .stride = 0x200, .ids = &ids_usbhs, .name = "USBHS", .ra8e1_absent = true },
    .{ .base = 0x4022_1000, .stride = 0x100, .ids = &ids_agt, .name = "AGT" },
    .{ .base = gpt_base, .stride = 0x100, .ids = &ids_gpt, .name = "GPT" },
    .{ .base = 0x4022_0000, .stride = 0x100, .ids = &ids_ulpt, .name = "ULPT" },
    .{ .base = 0x4023_3000, .stride = 0x100, .ids = &ids_dac, .name = "DAC_B" },
    .{ .base = acmphs_base, .stride = 0x100, .ids = &ids_acmphs, .name = "ACMPHS" },
    .{ .base = 0x4025_D000, .stride = 0x100, .ids = &ids_ssie, .name = "SSIE" },
    .{ .base = 0x4021_2000, .stride = 0x100, .ids = &ids_poeg, .name = "POEG" },
    .{ .base = 0x4038_0000, .stride = 0x1920, .ids = &ids_canfd0, .name = "CANFD0" },
    .{ .base = 0x4038_2000, .stride = 0x1920, .ids = &ids_canfd1, .name = "CANFD1" },
    .{ .base = 0x4020_2400, .stride = 0x10, .ids = &ids_cac, .name = "CAC" },
    .{ .base = 0x4031_0000, .stride = 0x20, .ids = &ids_crc, .name = "CRC" },
    .{ .base = 0x4031_1000, .stride = 0x20, .ids = &ids_doc, .name = "DOC" },
    .{ .base = 0x4034_2000, .stride = 0x1500, .ids = &ids_glcdc, .name = "GLCDC", .ra8e1_absent = true },
    .{ .base = 0x4034_6000, .stride = 0x880, .ids = &ids_mipi_dsi, .name = "MIPI-DSI", .ra8e1_absent = true },
    .{ .base = 0x4034_7000, .stride = 0x298, .ids = &ids_mipi_csi, .name = "MIPI-CSI", .ra8e1_absent = true },
    .{ .base = 0x4034_8000, .stride = 0x100, .ids = &ids_ceu, .name = "CEU" },
    .{ .base = 0x4025_6000, .stride = 0x400, .ids = &ids_pdm, .name = "PDM-IF" },
    .{ .base = 0x4033_8000, .stride = 0x2224, .ids = &ids_adc, .name = "ADC_B" },
    .{ .base = 0x4023_5000, .stride = 0x4, .ids = &ids_tsn, .name = "TSN" },
    .{ .base = 0x4025_2000, .stride = 0x200, .ids = &ids_sdhi, .name = "SDHI0" },
    .{ .base = 0x4025_2400, .stride = 0x200, .ids = &ids_sdhi1, .name = "SDHI1" },
    .{ .base = 0x4026_8000, .stride = 0x200, .ids = &ids_xspi, .name = "XSPI0" },
    .{ .base = 0x4026_8800, .stride = 0x100, .ids = &ids_dotf, .name = "DOTF", .ra8e1_absent = true },
    .{ .base = 0x403C_0000, .stride = 0x10000, .ids = &ids_rswitch, .name = "RSWITCH", .ra8e1_absent = true },
    .{ .base = 0x403E_0000, .stride = 0x2000, .ids = &ids_rswitch, .name = "GPTP", .ra8e1_absent = true },
    .{ .base = 0x4044_4000, .stride = 0x104, .ids = &ids_drw, .name = "DRW" },
};

pub const Owner = struct {
    family: *const Family,
    index: usize,
};

pub fn ownerOf(address: u32) ?Owner {
    for (&families) |*family| {
        const offset = @as(u64, address) -% family.base;
        if (address >= family.base and offset < family.span()) {
            return .{ .family = family, .index = @intCast(offset / family.stride) };
        }
    }
    return null;
}

pub fn packedId(owner: Owner, ra8e1: bool) ?u16 {
    if (ra8e1) {
        if (owner.family.ra8e1_absent) return null;
        if (owner.family.base == gpt_base) return ids_gpt_ra8e1[owner.index];
        if (owner.family.base == acmphs_base) return ids_acmphs_ra8e1[owner.index];
    }
    return owner.family.ids[owner.index];
}

test "no two MSTP families overlap in address space" {
    for (&families, 0..) |a, i| {
        const a_end = @as(u64, a.base) + a.span();
        for (families[i + 1 ..]) |b| {
            const b_end = @as(u64, b.base) + b.span();
            const disjoint = a_end <= b.base or b_end <= a.base;
            try std.testing.expect(disjoint);
        }
    }
}
