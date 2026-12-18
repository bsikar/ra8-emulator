//! The RA8 IDAU (RA8EMU-277): what the part itself says about an address
//! before the SAU is asked.
//!
//! ADDRESS BIT 28 DECIDES IT below 0x5000_0000 (HUM 51.3.3.1, p3265). With
//! bit 28 clear code and SRAM are Secure, and the SAU may make them
//! Non-secure callable but never Non-secure; Secure peripherals (0x4..) stay
//! Secure. With bit 28 set, or from 0x5000_0000 on, it is Non-secure. That is why the
//! firmware's trustzone_init.c runs Non-secure code from the bit-28 aliases
//! (0x12.. code, 0x32.. SRAM, 0x5.. peripherals) and marks exactly those
//! ranges Non-secure in the SAU (HUM p3267).
//!
//! SRAM IS SPLIT AT RUN TIME by SRAMSABAR0..3 (HUM 58.2.1, p3527; modelled
//! in cpscu/sram.zig). Each word holds an offset from the SRAM base: in its
//! bank, below the boundary is Secure and at or above it is Non-secure. So
//! the Non-secure SRAM alias is Non-secure only above the boundary of the
//! bank it falls in.
//!
//! The code MRAM split comes from option-setting memory and is not
//! modelled; the bit-28 rule alone answers for code.
//!
//! EVERY ANSWER NAMES ITS REGION (RA8EMU-392), so TT sets IRVALID and
//! IREGION. RA8D2 HUM 51.3.3.4 "Region Number", Figure 51.5 p3268 (RA8P1
//! HUM Figure 52.5 is the same): code 1 (Secure alias) and 2 (Non-secure),
//! SRAM 3 and 4, peripherals 5 (Secure) and 6, where 6 runs on through
//! external RAM and device space to 0xDFFF_FFFF; the exempt space from
//! 0xE000_0000 is region 0.

const std = @import("std");

const cpscu_sram = @import("cpscu/sram.zig");
const sau = @import("sau/sau.zig");
const sau_attr = @import("sau/attribution.zig");

const chip_root = @import("../root.zig");

pub const alias_bit: u32 = 1 << 28;
pub const sram_ns_base: u32 = 0x3200_0000;

/// One SRAM bank as an offset span from the SRAM base.
pub const Bank = struct { first: u32, size: u32 };

/// RA8D2: SRAM0..2 512 KiB each and SRAM3 128 KiB, 0x2200_0000..0x221A_0000
/// (ra8_board_ek_ra8d2, ereader_m33.h).
pub const ra8d2_banks = [cpscu_sram.bank_count]Bank{
    .{ .first = 0x00_0000, .size = 0x8_0000 },
    .{ .first = 0x08_0000, .size = 0x8_0000 },
    .{ .first = 0x10_0000, .size = 0x8_0000 },
    .{ .first = 0x18_0000, .size = 0x2_0000 },
};

/// RA8P1 (RA8EMU-390): SRAM0 1024 KiB and SRAM1 640 KiB, 0x2200_0000..
/// 0x221A_0000, the datasheet's 1664 KB (ra8_board_ra8p1 linker_script.ld
/// and ra8_board_memmap.h). SRAMSABARn guards SRAMn, as the RA8D2 HUM 58.2.1
/// names each word after its bank; the RA8P1 HUM is not in hand, so that
/// pairing is carried over. With no SRAM2 or SRAM3, words 2 and 3 guard
/// nothing (an empty span never matches).
pub const ra8p1_banks = [cpscu_sram.bank_count]Bank{
    .{ .first = 0x00_0000, .size = 0x10_0000 },
    .{ .first = 0x10_0000, .size = 0xA_0000 },
    .{ .first = 0x1A_0000, .size = 0 },
    .{ .first = 0x1A_0000, .size = 0 },
};

/// The IDAU region number of `address`, HUM Figure 51.5.
pub fn regionOf(address: u32) u8 {
    if (address >= exempt_base) return 0;
    if (address >= last_region_base) return 6;
    return @as(u8, @intCast(address >> 28)) + 1;
}

pub const exempt_base: u32 = 0xE000_0000;

/// Code MRAM's Non-secure alias base (HUM Table 51.1 p3270).
pub const code_ns_base: u32 = 0x1200_0000;
/// CMSAMON.CMS counts 32 KB units (HUM Table 51.1, 51.8.11 p3299).
pub const cms_unit: u32 = 32 * 1024;

/// Bytes of Secure code MRAM a CMSAMON.CMS value names. A blank part reads
/// 0x1FF, which covers the whole MRAM.
pub fn cmsBytes(area: u9) u32 {
    return @as(u32, area) * cms_unit;
}
const last_region_base: u32 = 0x5000_0000;

pub const Callback = struct {
    context: ?*const anyopaque = null,
    answerFn: *const fn (context: ?*const anyopaque, address: u32) sau_attr.Idau,

    pub fn answer(self: Callback, address: u32) sau_attr.Idau {
        return self.answerFn(self.context, address);
    }
};

pub const Map = struct {
    /// Pluggable vendor IDAU attribution callback (RA8EMU-1343); null uses
    /// the RA8 bit-28 + SRAMSABARn/CMSAMON model below.
    custom: ?Callback = null,
    /// The SRAMSABARn words. With none, SRAM follows the bit-28 rule alone.
    sram: ?*const cpscu_sram.Unit = null,
    banks: *const [cpscu_sram.bank_count]Bank = &ra8d2_banks,
    /// Bytes of Secure code MRAM from CMSAMON.CMS (cmsBytes). Null leaves
    /// code to the bit-28 rule, the emulator default (RA8EMU-389).
    code_secure: ?u32 = null,

    /// The map for one part: RA8P1 banks when `ra8p1`, RA8D2 otherwise.
    pub fn forPart(sram: *const cpscu_sram.Unit, ra8p1: bool) Map {
        return .{ .sram = sram, .banks = if (ra8p1) &ra8p1_banks else &ra8d2_banks };
    }

    /// The IDAU's answer for `address`.
    pub fn answer(self: Map, address: u32) sau_attr.Idau {
        if (self.custom) |cb| return cb.answer(address);
        const region = regionOf(address);
        return .{ .state = self.stateOf(address, region), .region = region };
    }

    /// Figure 51.5's attribute per region: only Secure code (1) and SRAM (3)
    /// may become callable, peripherals (5) stay Secure (RA8EMU-417), and
    /// everything from 0x5000_0000 up to the exempt space is Non-secure.
    fn stateOf(self: Map, address: u32, region: u8) sau_attr.State {
        return switch (region) {
            1, 3 => .callable,
            5 => .secure,
            2 => self.codeState(address),
            4 => self.sramState(address),
            0 => if (address & alias_bit == 0) .callable else .non_secure,
            else => .non_secure,
        };
    }

    /// The SAU and this IDAU together, as sau_attr.attribute combines them.
    pub fn attribute(self: Map, unit: *const sau.Sau, address: u32) sau_attr.Attribution {
        return sau_attr.attribute(unit, self.answer(address), address);
    }

    /// The Non-secure code alias below the CMSAMON boundary is Secure code
    /// MRAM (HUM Table 51.1, RA8EMU-389). With no boundary set it follows
    /// the bit-28 rule alone.
    fn codeState(self: Map, address: u32) sau_attr.State {
        const bytes = self.code_secure orelse return .non_secure;
        if (address < code_ns_base) return .non_secure;
        return if (address - code_ns_base < bytes) .secure else .non_secure;
    }

    fn sramState(self: Map, address: u32) sau_attr.State {
        const words = self.sram orelse return .non_secure;
        if (address < sram_ns_base) return .non_secure;
        const offset = address - sram_ns_base;
        for (self.banks, 0..) |bank, index| {
            if (offset < bank.first or offset - bank.first >= bank.size) continue;
            return if (offset < words.sabar[index]) .secure else .non_secure;
        }
        return .non_secure;
    }
};

const test_sau = chip_root.periph.sau;

const idau = test_sau.idau;

const test_State = test_sau.attribution.State;

const SramUnit = chip_root.periph.cpscu.sram.Unit;

const enable: u32 = 1 << 0;

const allns: u32 = 1 << 1;

fn program(unit: *test_sau.Sau, index: usize, base: u32, limit: u32, nsc: bool) void {
    const rlar = (limit & 0xFFFF_FFE0) | (if (nsc) @as(u32, 2) else 0) | 1;
    unit.table[index] = test_sau.Region.fromPair(base, rlar);
}

/// The ereader boot's boundary set: SRAM2 Non-secure, the rest Secure.
fn ereaderSram() SramUnit {
    return .{ .sabar = .{ 0x0008_0000, 0x0010_0000, 0x0010_0000, 0x001A_0000 } };
}

test "bit-28-clear code and SRAM are Secure but may be made callable" {
    const map = idau.Map{};
    for ([_]u32{ 0x0200_0000, 0x2200_0000 }) |address| {
        try std.testing.expectEqual(test_State.callable, map.answer(address).state);
    }
}

test "Secure peripherals stay Secure even under an NSC SAU region" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x4000_0000, 0x4FFF_FFFF, true);
    const map = idau.Map{};
    try std.testing.expectEqual(test_State.secure, map.answer(0x4000_8000).state);
    try std.testing.expectEqual(test_State.secure, map.attribute(&unit, 0x4000_8000).state);
}

test "bit 28 set is Non-secure with no SRAM boundaries" {
    const map = idau.Map{};
    for ([_]u32{ 0x1200_0000, 0x3200_0000, 0x5000_0000, 0x6000_0000, 0x8000_0000 }) |address| {
        try std.testing.expectEqual(test_State.non_secure, map.answer(address).state);
    }
}

test "the SRAM alias follows each bank's boundary" {
    const sram = ereaderSram();
    const map = idau.Map{ .sram = &sram };
    try std.testing.expectEqual(test_State.secure, map.answer(0x3200_0000).state);
    try std.testing.expectEqual(test_State.secure, map.answer(0x3208_0000).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x3210_0000).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x3217_FFFC).state);
    try std.testing.expectEqual(test_State.secure, map.answer(0x3218_0000).state);
}

test "a boundary inside a bank splits it" {
    var sram = SramUnit{};
    sram.sabar[1] = 0x000C_0000;
    const map = idau.Map{ .sram = &sram };
    try std.testing.expectEqual(test_State.secure, map.answer(0x320B_FFFC).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x320C_0000).state);
}

test "SRAM past the last bank and other bit-28 space stay Non-secure" {
    const sram = ereaderSram();
    const map = idau.Map{ .sram = &sram };
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x321A_0000).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x1200_0000).state);
}

test "the SAU cannot make bit-28-clear code Non-secure, only callable" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x0200_0000, 0x0200_FFFF, false);
    program(&unit, 1, 0x0201_0000, 0x0201_0FFF, true);
    const map = idau.Map{};
    try std.testing.expectEqual(test_State.callable, map.attribute(&unit, 0x0200_0100).state);
    try std.testing.expectEqual(test_State.callable, map.attribute(&unit, 0x0201_0000).state);
    try std.testing.expectEqual(test_State.secure, map.attribute(&unit, 0x0300_0000).state);
}

test "attribution is never looser than the IDAU" {
    const sram = ereaderSram();
    const map = idau.Map{ .sram = &sram };
    const units = [_]test_sau.Sau{ .{}, .{ .ctrl = allns } };
    const addresses = [_]u32{
        0x0200_0000,
        0x1200_0000,
        0x2200_0000,
        0x3200_0000,
        0x3210_0000,
        0x3218_0000,
        0x5000_0000,
    };
    for (units) |unit| {
        for (addresses) |address| {
            const got = map.attribute(&unit, address);
            if (got.exempt) continue;
            const floor = map.answer(address).state;
            try std.testing.expect(@backingInt(got.state) >= @backingInt(floor));
        }
    }
}

test "the debug and system ranges stay exempt" {
    const map = idau.Map{};
    const unit = test_sau.Sau{ .ctrl = allns };
    try std.testing.expect(map.attribute(&unit, 0xE000_ED00).exempt);
}

test "each address names its HUM Figure 51.5 region" {
    const map = idau.Map{};
    const cases = [_]struct { address: u32, region: u8 }{
        .{ .address = 0x0200_0000, .region = 1 }, .{ .address = 0x0FFF_FFFF, .region = 1 },
        .{ .address = 0x1200_0000, .region = 2 }, .{ .address = 0x2200_0000, .region = 3 },
        .{ .address = 0x3210_0000, .region = 4 }, .{ .address = 0x4000_8000, .region = 5 },
        .{ .address = 0x5000_0000, .region = 6 }, .{ .address = 0x6000_0000, .region = 6 },
        .{ .address = 0xDFFF_FFFF, .region = 6 }, .{ .address = 0xE000_ED00, .region = 0 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(?u8, case.region), map.answer(case.address).region);
    }
}

test "TT from the Secure state reports IRVALID and IREGION" {
    const tt = chip_root.core.csel.tt;
    const map = idau.Map{};
    const unit = test_sau.Sau{ .ctrl = enable };
    const word = tt.respondWith(&unit, map.answer(0x3210_0000), 0x3210_0000, true);
    try std.testing.expect(word & tt.field.irvalid != 0);
    try std.testing.expectEqual(@as(u32, 4), word >> tt.field.iregion_shift);
    const code = tt.respondWith(&unit, map.answer(0x0200_0100), 0x0200_0100, true);
    try std.testing.expectEqual(@as(u32, 1), code >> tt.field.iregion_shift);
}

test "TT from the Non-secure state hides the IDAU region" {
    const tt = chip_root.core.csel.tt;
    const map = idau.Map{};
    const unit = test_sau.Sau{ .ctrl = enable };
    const word = tt.respondWith(&unit, map.answer(0x3210_0000), 0x3210_0000, false);
    try std.testing.expectEqual(@as(u32, 0), word & tt.field.irvalid);
    try std.testing.expectEqual(@as(u32, 0), word >> tt.field.iregion_shift);
}

test "RA8P1 SRAM0 and SRAM1 each follow their own boundary" {
    var sram = SramUnit{};
    sram.sabar = .{ 0x000C_0000, 0x0014_0000, 0x001F_E000, 0x001F_E000 };
    const map = idau.Map.forPart(&sram, true);
    try std.testing.expectEqual(test_State.secure, map.answer(0x320B_FFFC).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x320C_0000).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x320F_FFFC).state);
    try std.testing.expectEqual(test_State.secure, map.answer(0x3210_0000).state);
    try std.testing.expectEqual(test_State.secure, map.answer(0x3213_FFFC).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x3214_0000).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x3219_FFFC).state);
}

test "RA8P1 words 2 and 3 guard nothing past SRAM1" {
    var sram = SramUnit{};
    sram.sabar = .{ 0, 0, 0x001F_E000, 0x001F_E000 };
    const map = idau.Map.forPart(&sram, true);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x321A_0000).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x3218_0000).state);
}

test "the RA8D2 map reads the same address through a different bank" {
    var sram = SramUnit{};
    sram.sabar = .{ 0x0008_0000, 0x0014_0000, 0x0010_0000, 0x0018_0000 };
    try std.testing.expectEqual(test_State.non_secure, idau.Map.forPart(&sram, false).answer(0x3210_0000).state);
    try std.testing.expectEqual(test_State.secure, idau.Map.forPart(&sram, true).answer(0x3210_0000).state);
}

test "the code NS alias below the CMSAMON boundary answers Secure" {
    const map = idau.Map{ .code_secure = idau.cmsBytes(2) };
    try std.testing.expectEqual(test_State.secure, map.answer(0x1200_0000).state);
    try std.testing.expectEqual(test_State.secure, map.answer(0x1200_FFFF).state);
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x1201_0000).state);
    try std.testing.expectEqual(test_State.callable, map.answer(0x0200_0000).state);
}

test "an NS SAU region cannot loosen Secure code MRAM" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x1200_0000, 0x120F_FFFF, false);
    const map = idau.Map{ .code_secure = idau.cmsBytes(1) };
    try std.testing.expectEqual(test_State.secure, map.attribute(&unit, 0x1200_7FFF).state);
    try std.testing.expectEqual(test_State.non_secure, map.attribute(&unit, 0x1200_8000).state);
}

test "no boundary keeps code on the bit-28 rule, a blank part covers 1 MB" {
    const map = idau.Map{};
    try std.testing.expectEqual(test_State.non_secure, map.answer(0x1200_0000).state);
    try std.testing.expect(idau.cmsBytes(0x1FF) >= 1024 * 1024);
}
