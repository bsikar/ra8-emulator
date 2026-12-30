//! RA4T1 System Control, Clock Generation, LVD, and Register Write Protection
//! (R01UH0999EJ0140 Rev.1.40 Ch. 8, Ch. 10, Ch. 11; RA8EMU-A-71, RA8EMU-1600).
//!
//! SYSC lives at `0x4001_E000` (`PRCR` at `+0x3FE`, `PRCRN` at `+0x3FA`,
//! `SCKDIVCR` resets to `0x2200_2222` `/4`, `SCKSCR` resets to `0x01` MOCO 8 MHz,
//! `HOCOCR2` resets to `0x03` prohibited until written while `HOCOCR.HCSTP == 1`,
//! `*OUTCR` trimming bytes at `+0x061/+0x062/+0x492`, and LVD1/2 at `+0x0E0..+0x41B`).
const std = @import("std");

const chip = @import("../../../root.zig");
const rw = @import("sysc_rw.zig");

const registry = chip.periph.registry;
const reset = chip.periph.reset;

pub const win_base: u32 = 0x4001_E000;
const win_size: u32 = 0x500;

pub const ofs = struct {
    pub const sbycr: u32 = 0x00C;
    pub const sckdivcr: u32 = 0x020;
    pub const sckscr: u32 = 0x026;
    pub const pllccr: u32 = 0x028;
    pub const pllcr: u32 = 0x02A;
    pub const mosccr: u32 = 0x032;
    pub const hococr: u32 = 0x036;
    pub const hococr2: u32 = 0x037;
    pub const mococr: u32 = 0x038;
    pub const oscsf: u32 = 0x03C;
    pub const ckocr: u32 = 0x03E;
    pub const mocoutcr: u32 = 0x061;
    pub const hocoutcr: u32 = 0x062;
    pub const rstsr1: u32 = 0x0C0;
    pub const lvd1cr1: u32 = 0x0E0;
    pub const lvd1sr: u32 = 0x0E1;
    pub const lvd2cr1: u32 = 0x0E2;
    pub const lvd2sr: u32 = 0x0E3;
    pub const lvdsar: u32 = 0x3CC;
    pub const prcrn: u32 = 0x3FA;
    pub const prcr: u32 = 0x3FE;
    pub const rstsr0: u32 = 0x410;
    pub const rstsr2: u32 = 0x411;
    pub const momcr: u32 = 0x413;
    pub const lvd1cmpcr: u32 = 0x417;
    pub const lvd2cmpcr: u32 = 0x418;
    pub const lvd1cr0: u32 = 0x41A;
    pub const lvd2cr0: u32 = 0x41B;
    pub const sosccr: u32 = 0x480;
    pub const somcr: u32 = 0x481;
    pub const lococr: u32 = 0x490;
    pub const locoutcr: u32 = 0x492;
};

pub const rstsr1_bit = struct {
    pub const iwdtrf: u16 = 1 << 0;
    pub const wdtrf: u16 = 1 << 1;
    pub const swrf: u16 = 1 << 2;
};

pub const rstsr0_bit = struct {
    pub const porf: u8 = 1 << 0;
    pub const lvd1rf: u8 = 1 << 2;
    pub const lvd2rf: u8 = 1 << 3;
};

const prcr_key: u16 = 0xA500;
pub const prcr_mask: u16 = 0x001B; // PRC0 | PRC1 | PRC3 | PRC4
pub const prcrn_mask: u16 = 0x000B; // PRC0 | PRC1 | PRC3

pub const prc = struct {
    pub const clock: u16 = 1 << 0; // PRC0
    pub const low_power: u16 = 1 << 1; // PRC1
    pub const lvd: u16 = 1 << 3; // PRC3
    pub const security: u16 = 1 << 4; // PRC4
};

pub const cksel = struct {
    pub const hoco: u8 = 0;
    pub const moco: u8 = 1;
    pub const loco: u8 = 2;
    const mosc: u8 = 3;
    const sosc: u8 = 4;
    pub const pll: u8 = 5;
};

const oscsf_bit = struct {
    pub const hoco: u8 = 1 << 0;
    const mosc: u8 = 1 << 3;
    const pll: u8 = 1 << 5;
};

pub const Sysc = struct {
    sckdivcr: u32 = 0x2200_2222,
    sckscr: u8 = cksel.moco,
    pllccr: u16 = 0x1300,
    pllcr: u8 = 0x01,
    mosccr: u8 = 0x01,
    hococr: u8 = 0x01,
    hococr2: u8 = 0x03,
    mococr: u8 = 0x00,
    ckocr: u8 = 0x00,
    mocoutcr: u8 = 0x00,
    hocoutcr: u8 = 0x00,
    locoutcr: u8 = 0x00,
    sbycr: u16 = 0x0000,
    prcr: u16 = 0x0000,
    momcr: u8 = 0x00,
    sosccr: u8 = 0x00,
    somcr: u8 = 0x00,
    lococr: u8 = 0x00,
    rstsr0: u8 = rstsr0_bit.porf,
    rstsr1: u16 = 0x0000,
    rstsr2: u8 = 0x00,
    lvd1cr1: u8 = 0x01,
    lvd1sr: u8 = 0x02, // MON=1 (VCC >= Vdet1)
    lvd2cr1: u8 = 0x01,
    lvd2sr: u8 = 0x02, // MON=1 (VCC >= Vdet2)
    lvd1cmpcr: u8 = 0x07,
    lvd2cmpcr: u8 = 0x07,
    lvd1cr0: u8 = 0x80,
    lvd2cr0: u8 = 0x80,
    lvdsar: u32 = 0x0000_0003,
    rail_mv: u16 = 3300,
    ignored_protected: u32 = 0,
    bad_keys: u32 = 0,

    pub fn init() Sysc {
        return .{};
    }

    pub fn block(self: *Sysc) registry.Block {
        return .{
            .name = "RA4T1 SYSC",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn allows(self: *const Sysc, mask: u16) bool {
        return (self.prcr & mask) != 0;
    }

    /// Record a chip reset cause into RA4T1 `RSTSR0`/`RSTSR1` (HUM Ch. 5).
    pub fn recordReset(self: *Sysc, source: reset.Source) void {
        self.rstsr0 &= ~rstsr0_bit.porf;
        self.rstsr2 |= 0x01; // CWSF: warm start
        switch (source) {
            .software => self.rstsr1 |= rstsr1_bit.swrf,
            .watchdog => self.rstsr1 |= rstsr1_bit.wdtrf,
            .iwdt => self.rstsr1 |= rstsr1_bit.iwdtrf,
            .lvd1 => self.rstsr0 |= reset.cause.lvd1rf,
            .lvd2 => self.rstsr0 |= reset.cause.lvd2rf,
            .lvd4 => self.rstsr0 |= reset.cause.lvd4rf,
            .lvd5 => self.rstsr0 |= reset.cause.lvd5rf,
            .deep_standby => self.rstsr0 |= reset.cause.dpsrstf,
        }
    }

    /// Update simulated VCC rail in millivolts and latch LVD1/2 detection flags if enabled.
    pub fn setRailMv(self: *Sysc, mv: u16) u8 {
        self.rail_mv = mv;
        var fired: u8 = 0;
        if (rw.updateLvdMon(&self.lvd1sr, self.lvd1cmpcr, self.lvd1cr0, mv, 2900)) fired |= 1;
        if (rw.updateLvdMon(&self.lvd2sr, self.lvd2cmpcr, self.lvd2cr0, mv, 2700)) fired |= 2;
        return fired;
    }

    pub fn oscsf(self: *const Sysc) u8 {
        var bits: u8 = 0;
        if ((self.hococr & 0x01) == 0 and (self.hococr2 & 0x03) != 0x03) bits |= oscsf_bit.hoco;
        if ((self.mosccr & 0x01) == 0) bits |= oscsf_bit.mosc;
        if ((self.pllcr & 0x01) == 0) bits |= oscsf_bit.pll;
        return bits;
    }

    pub fn sourceHz(self: *const Sysc) u32 {
        return switch (self.sckscr & 0x07) {
            cksel.hoco => switch (self.hococr2 & 0x03) {
                0 => 16_000_000,
                1 => 18_000_000,
                2 => 20_000_000,
                else => 0,
            },
            cksel.moco => 8_000_000,
            cksel.loco, cksel.sosc => 32_768,
            cksel.mosc => 24_000_000,
            cksel.pll => self.pllHz(),
            else => 8_000_000,
        };
    }

    fn pllHz(self: *const Sysc) u32 {
        const src: u64 = if ((self.pllccr & (1 << 4)) != 0) self.hocoHz() else 24_000_000;
        const div: u64 = @as(u64, (self.pllccr & 0x03)) + 1;
        const raw_mul: u64 = ((self.pllccr >> 8) & 0x3F) + 1;
        return @intCast(@min((src * raw_mul) / (2 * div), 100_000_000));
    }

    fn hocoHz(self: *const Sysc) u64 {
        return switch (self.hococr2 & 0x03) {
            0 => 16_000_000,
            1 => 18_000_000,
            else => 20_000_000,
        };
    }

    fn dividerFor(self: *const Sysc, bit_shift: u5) u32 {
        const code: u3 = @truncate(self.sckdivcr >> bit_shift);
        return if (code > 6) 1 else @as(u32, 1) << code;
    }

    pub fn iclkHz(self: *const Sysc) u32 {
        return @max(@as(u32, 1), self.sourceHz() / self.dividerFor(24));
    }

    pub fn pclkdHz(self: *const Sysc) u32 {
        return @max(@as(u32, 1), self.sourceHz() / self.dividerFor(0));
    }

    pub fn pclkbHz(self: *const Sysc) u32 {
        return @max(@as(u32, 1), self.sourceHz() / self.dividerFor(8));
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Sysc = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Sysc = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Sysc, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const offset = address - win_base;
        var out: u32 = 0;
        const count: usize = if (width == 1) 1 else if (width == 2) 2 else 4;
        for (0..count) |i| {
            const byte_off = offset + @as(u32, @intCast(i));
            if (byte_off >= win_size) break;
            out |= @as(u32, rw.readByte(self, byte_off)) << @intCast(i * 8);
        }
        return out;
    }

    pub fn write(self: *Sysc, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_size) return;
        const offset = address - win_base;
        if (rw.writeSpecial(self, offset, width, value)) return;
        const count: usize = if (width == 1) 1 else if (width == 2) 2 else 4;
        for (0..count) |i| {
            const byte_off = offset + @as(u32, @intCast(i));
            if (byte_off >= win_size) break;
            rw.writeByte(self, byte_off, @truncate(value >> @intCast(i * 8)));
        }
    }

    pub fn writeProtected16(self: *Sysc, target: *u16, gate: u16, value: u16) void {
        if (!self.allows(gate)) {
            self.ignored_protected +|= 1;
            return;
        }
        target.* = value;
    }

    pub fn writePrcr(self: *Sysc, non_secure_view: bool, value: u16) void {
        if ((value & 0xFF00) != prcr_key) {
            self.bad_keys +|= 1;
            return;
        }
        if (non_secure_view) {
            self.prcr = (value & prcrn_mask) | (self.prcr & prc.security);
            return;
        }
        self.prcr = value & prcr_mask;
    }

    pub fn writeCgcWord(self: *Sysc, target: *u32, value: u32) void {
        if (!self.allows(prc.clock)) {
            self.ignored_protected +|= 1;
            return;
        }
        target.* = value;
    }

    pub fn writeSckscr(self: *Sysc, byte: u8) void {
        if (!self.allows(prc.clock)) {
            self.ignored_protected +|= 1;
            return;
        }
        const next = byte & 0x07;
        if (self.sourceReady(next)) self.sckscr = next;
    }

    fn sourceReady(self: *const Sysc, source: u8) bool {
        return switch (source) {
            cksel.hoco => (self.oscsf() & oscsf_bit.hoco) != 0,
            cksel.moco => (self.mococr & 0x01) == 0,
            cksel.loco => (self.lococr & 0x01) == 0,
            cksel.mosc => (self.oscsf() & oscsf_bit.mosc) != 0,
            cksel.sosc => (self.sosccr & 0x01) == 0,
            cksel.pll => (self.oscsf() & oscsf_bit.pll) != 0,
            else => false,
        };
    }

    pub fn writeProtectedByte(self: *Sysc, target: *u8, gate: u16, byte: u8) void {
        if (!self.allows(gate)) {
            self.ignored_protected +|= 1;
            return;
        }
        target.* = byte;
    }

    pub fn writeHococr2(self: *Sysc, byte: u8) void {
        if (!self.allows(prc.clock)) {
            self.ignored_protected +|= 1;
            return;
        }
        if ((self.hococr & 0x01) == 0) return;
        self.hococr2 = byte & 0x03;
    }

    pub fn writeLpmByte(self: *Sysc, target: *u16, byte: u8, shift: u4) void {
        if (!self.allows(prc.low_power)) {
            self.ignored_protected +|= 1;
            return;
        }
        const mask_16: u16 = @as(u16, 0xFF) << shift;
        target.* = (target.* & ~mask_16) | (@as(u16, byte) << shift);
    }
};

const sysc = @This();

test "SYSC reset clocks and register defaults match RA4T1 HUM" {
    const unit = sysc.Sysc.init();
    try std.testing.expectEqual(@as(u32, 0x2200_2222), unit.read(sysc.win_base + sysc.ofs.sckdivcr, 4));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(sysc.win_base + sysc.ofs.sckscr, 1));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(sysc.win_base + sysc.ofs.hococr, 1));
    try std.testing.expectEqual(@as(u32, 0x03), unit.read(sysc.win_base + sysc.ofs.hococr2, 1));
    try std.testing.expectEqual(@as(u32, 0x00), unit.read(sysc.win_base + sysc.ofs.oscsf, 1));
    try std.testing.expectEqual(@as(u32, 8_000_000), unit.sourceHz());
    try std.testing.expectEqual(@as(u32, 2_000_000), unit.iclkHz());
}

test "PRCR key and PRCRN PRC4 isolation control clock updates" {
    var unit = sysc.Sysc.init();
    unit.write(sysc.win_base + sysc.ofs.sckdivcr, 4, 0x0000_0000);
    try std.testing.expectEqual(@as(u32, 0x2200_2222), unit.sckdivcr);
    try std.testing.expectEqual(@as(u32, 1), unit.ignored_protected);

    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0x5A01);
    try std.testing.expectEqual(@as(u32, 1), unit.bad_keys);
    try std.testing.expect(!unit.allows(sysc.prc.clock));

    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA511);
    try std.testing.expect(unit.allows(sysc.prc.clock));
    try std.testing.expect(unit.allows(sysc.prc.security));
    unit.write(sysc.win_base + sysc.ofs.prcrn, 2, 0xA500);
    try std.testing.expect(!unit.allows(sysc.prc.clock));
    try std.testing.expect(unit.allows(sysc.prc.security));
}

test "HOCO 20 MHz sequence requires clearing prohibited HOCOCR2=3 while stopped" {
    var unit = sysc.Sysc.init();
    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA501);
    unit.write(sysc.win_base + sysc.ofs.hococr, 1, 0x00);
    try std.testing.expectEqual(@as(u8, 0), unit.oscsf() & oscsf_bit.hoco);
    unit.write(sysc.win_base + sysc.ofs.hococr2, 1, 0x02);
    try std.testing.expectEqual(@as(u8, 0x03), unit.hococr2);

    unit.write(sysc.win_base + sysc.ofs.hococr, 1, 0x01);
    unit.write(sysc.win_base + sysc.ofs.hococr2, 1, 0x02);
    unit.write(sysc.win_base + sysc.ofs.hococr, 1, 0x00);
    try std.testing.expectEqual(@as(u8, oscsf_bit.hoco), unit.oscsf() & oscsf_bit.hoco);

    unit.write(sysc.win_base + sysc.ofs.sckdivcr, 4, 0x0000_0000);
    unit.write(sysc.win_base + sysc.ofs.sckscr, 1, sysc.cksel.hoco);
    try std.testing.expectEqual(@as(u32, 20_000_000), unit.sourceHz());
    try std.testing.expectEqual(@as(u32, 20_000_000), unit.iclkHz());
}

test "PLL multiplier decodes full 6-bit PLLMUL range above 16x" {
    var unit = sysc.Sysc.init();
    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA501);
    unit.write(sysc.win_base + sysc.ofs.hococr2, 1, 0x02);
    unit.write(sysc.win_base + sysc.ofs.hococr, 1, 0x00);
    unit.write(sysc.win_base + sysc.ofs.pllccr, 2, (39 << 8) | (1 << 4) | 0x03);
    unit.write(sysc.win_base + sysc.ofs.pllcr, 1, 0x00);
    unit.write(sysc.win_base + sysc.ofs.sckdivcr, 4, 0x0000_0000);
    unit.write(sysc.win_base + sysc.ofs.sckscr, 1, sysc.cksel.pll);
    try std.testing.expectEqual(@as(u32, 100_000_000), unit.iclkHz());
}

test "SYSC OUTCR trimming bytes (+0x061/+0x062/+0x492) honor PRC0 protection and round-trip" {
    var unit = sysc.Sysc.init();
    unit.write(sysc.win_base + sysc.ofs.mocoutcr, 1, 0x12);
    unit.write(sysc.win_base + sysc.ofs.hocoutcr, 1, 0x34);
    unit.write(sysc.win_base + sysc.ofs.locoutcr, 1, 0x56);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sysc.win_base + sysc.ofs.mocoutcr, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(sysc.win_base + sysc.ofs.hocoutcr, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(sysc.win_base + sysc.ofs.locoutcr, 1));

    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA501);
    unit.write(sysc.win_base + sysc.ofs.mocoutcr, 1, 0x12);
    unit.write(sysc.win_base + sysc.ofs.hocoutcr, 1, 0x34);
    unit.write(sysc.win_base + sysc.ofs.locoutcr, 1, 0x56);
    try std.testing.expectEqual(@as(u32, 0x12), unit.read(sysc.win_base + sysc.ofs.mocoutcr, 1));
    try std.testing.expectEqual(@as(u32, 0x34), unit.read(sysc.win_base + sysc.ofs.hocoutcr, 1));
    try std.testing.expectEqual(@as(u32, 0x56), unit.read(sysc.win_base + sysc.ofs.locoutcr, 1));
}

test "SYSC recordReset latches RSTSR1 bits, clears PORF, and supports W0C clears and LVD" {
    var unit = sysc.Sysc.init();
    try std.testing.expectEqual(@as(u8, sysc.rstsr0_bit.porf), unit.rstsr0);
    unit.recordReset(.software);
    unit.recordReset(.watchdog);
    try std.testing.expectEqual(@as(u8, 0), unit.rstsr0);
    try std.testing.expectEqual(
        @as(u32, sysc.rstsr1_bit.swrf | sysc.rstsr1_bit.wdtrf),
        unit.read(sysc.win_base + sysc.ofs.rstsr1, 2),
    );
    unit.write(sysc.win_base + sysc.ofs.rstsr1, 2, ~@as(u32, sysc.rstsr1_bit.swrf));
    try std.testing.expectEqual(@as(u32, sysc.rstsr1_bit.wdtrf), unit.read(sysc.win_base + sysc.ofs.rstsr1, 2));

    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA508);
    unit.write(sysc.win_base + sysc.ofs.lvd1cmpcr, 1, 0x80);
    unit.write(sysc.win_base + sysc.ofs.lvd1cr0, 1, 0x05);
    try std.testing.expectEqual(@as(u8, 1), unit.setRailMv(2500));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(sysc.win_base + sysc.ofs.lvd1sr, 1));
}

test "SCKDIVCR byte 2 stays reserved zero and SBYCR/PRCRN/sourceReady behave per HUM" {
    var unit = sysc.Sysc.init();
    unit.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA503);
    unit.write(sysc.win_base + sysc.ofs.sckdivcr + 2, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(sysc.win_base + sysc.ofs.sckdivcr + 2, 1));
    unit.write(sysc.win_base + sysc.ofs.sbycr, 2, 0x8000);
    try std.testing.expectEqual(@as(u32, 0x8000), unit.read(sysc.win_base + sysc.ofs.sbycr, 2));
    unit.write(sysc.win_base + sysc.ofs.mosccr, 1, 0x00);
    unit.write(sysc.win_base + sysc.ofs.sckscr, 1, 3);
    try std.testing.expectEqual(@as(u32, 24_000_000), unit.sourceHz());
}
