//! RA4T1 Peripheral Security Control Unit (`PSCU = 0x400E_0000`) and
//! 8-region hardware IDAU attribution (R01UH0999EJ0140 Rev.1.40 section 2.4, section 40.2-40.4;
//! RA8EMU-A-71).
//!
//! RA4T1 implements 0 SAU regions, so IDAU boundary registers alone decide the
//! Secure / Non-secure callable / Non-secure split across 256 KB code flash,
//! 4 KB data flash, and 40 KB SRAM0. At reset all code flash (`IREGION = 0x07`),
//! data flash (`0x0B`), and SRAM0 (`0x0F`) are Secure, while Type-1 peripherals
//! (`PSARB..PSARE`, `MSSAR`) reset to `0xFFFF_FFFF` (Non-secure).
const std = @import("std");

const chip = @import("../../../root.zig");
const sysc = @import("sysc.zig");

const chip_root = @import("../../../root.zig");

const idau = chip.periph.sau.idau;
const registry = chip.periph.registry;
const sau_attr = chip.periph.sau.attribution;

pub const win_base: u32 = 0x400E_0000;
const win_size: u32 = 0x100;

pub const ofs = struct {
    const psarb: u32 = 0x04;
    const psarc: u32 = 0x08;
    const psard: u32 = 0x0C;
    const psare: u32 = 0x10;
    const mssar: u32 = 0x14;
    const cfsamona: u32 = 0x18;
    const cfsamonb: u32 = 0x1C;
    const dfsamon: u32 = 0x20;
    const ssamona: u32 = 0x24;
    const ssamonb: u32 = 0x28;
};

const iregion = struct {
    const code_ns: u8 = 0x05;
    const code_nsc: u8 = 0x06;
    const code_s: u8 = 0x07;
    const data_ns: u8 = 0x09;
    const data_s: u8 = 0x0B;
    const sram_ns: u8 = 0x0D;
    const sram_nsc: u8 = 0x0E;
    const sram_s: u8 = 0x0F;
};

pub const range = struct {
    pub const code_base: u32 = 0x0000_0000;
    pub const code_size: u32 = 256 * 1024;
    pub const data_base: u32 = 0x0800_0000;
    pub const data_size: u32 = 4 * 1024;
    pub const sram_base: u32 = 0x2000_0000;
    pub const sram_size: u32 = 40 * 1024;
};

const reset_val = struct {
    const cfsamona: u32 = 0x00FF_8000;
    const cfsamonb: u32 = 0x00FF_FC00;
    const dfsamon: u32 = 0x0000_FC00;
    const ssamona: u32 = 0x001F_E000;
    const ssamonb: u32 = 0x001F_FC00;
};

pub const Pscu = struct {
    psarb: u32 = 0xFFFF_FFFF,
    psarc: u32 = 0xFFFF_FFFF,
    psard: u32 = 0xFFFF_FFFF,
    psare: u32 = 0xFFFF_FFFF,
    mssar: u32 = 0xFFFF_FFFF,
    cfsamona: u32 = reset_val.cfsamona,
    cfsamonb: u32 = reset_val.cfsamonb,
    dfsamon: u32 = reset_val.dfsamon,
    ssamona: u32 = reset_val.ssamona,
    ssamonb: u32 = reset_val.ssamonb,
    ignored_protected: u32 = 0,
    protection: ?*const sysc.Sysc = null,

    pub fn init(protection: ?*const sysc.Sysc) Pscu {
        return .{ .protection = protection };
    }

    pub fn block(self: *Pscu) registry.Block {
        return .{
            .name = "RA4T1 PSCU",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    /// Static reset-state IDAU callback for `MemoryMap` descriptors without a live `Board`.
    pub fn resetCallback() idau.Callback {
        return .{ .context = null, .answerFn = answerThunk };
    }

    /// Live IDAU callback reflecting programmed `CFSAMONA/B`, `DFSAMON`, `SSAMONA/B` boundaries.
    pub fn callback(self: *const Pscu) idau.Callback {
        return .{ .context = self, .answerFn = answerThunk };
    }

    fn answerThunk(context: ?*const anyopaque, address: u32) sau_attr.Idau {
        if (context) |ptr| {
            const self: *const Pscu = @ptrCast(@alignCast(ptr));
            return self.idauAt(address);
        }
        const default_pscu: Pscu = .{};
        return default_pscu.idauAt(address);
    }

    /// Hardware IDAU region and security attribution for `address` (HUM Table 2.3, Table 40.1, Table 40.6).
    pub fn idauAt(self: *const Pscu, address: u32) sau_attr.Idau {
        if (address < range.code_size) {
            return classifyTri(address, self.codeSecBytes(), self.codeNscEndBytes(), .{
                .s = iregion.code_s,
                .nsc = iregion.code_nsc,
                .ns = iregion.code_ns,
            });
        }
        if (address >= range.data_base and address - range.data_base < range.data_size) {
            const offset = address - range.data_base;
            if (offset < self.dataSecBytes()) {
                return .{ .state = .secure, .region = iregion.data_s };
            }
            return .{ .state = .non_secure, .region = iregion.data_ns };
        }
        if (address >= range.sram_base and address - range.sram_base < range.sram_size) {
            const offset = address - range.sram_base;
            return classifyTri(offset, self.sramSecBytes(), self.sramNscEndBytes(), .{
                .s = iregion.sram_s,
                .nsc = iregion.sram_nsc,
                .ns = iregion.sram_ns,
            });
        }
        return .{ .state = .non_secure, .exempt = true, .region = null };
    }

    fn codeSecBytes(self: *const Pscu) u32 {
        const units = (self.cfsamonb >> 10) & 0x3FFF;
        return @min(range.code_size, units * 1024);
    }

    fn codeNscEndBytes(self: *const Pscu) u32 {
        const units = (self.cfsamona >> 15) & 0x1FF;
        return @min(range.code_size, units * 32 * 1024);
    }

    fn dataSecBytes(self: *const Pscu) u32 {
        const units = (self.dfsamon >> 10) & 0x3F;
        return @min(range.data_size, units * 1024);
    }

    fn sramSecBytes(self: *const Pscu) u32 {
        const units = (self.ssamonb >> 10) & 0x7FF;
        return @min(range.sram_size, units * 1024);
    }

    fn sramNscEndBytes(self: *const Pscu) u32 {
        const units = (self.ssamona >> 13) & 0xFF;
        return @min(range.sram_size, units * 8 * 1024);
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Pscu = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Pscu = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Pscu, address: u32, width: u3) u32 {
        if (address < win_base or address - win_base >= win_size) return 0;
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        const word: u32 = switch (aligned) {
            ofs.psarb => self.psarb,
            ofs.psarc => self.psarc,
            ofs.psard => self.psard,
            ofs.psare => self.psare,
            ofs.mssar => self.mssar,
            ofs.cfsamona => self.cfsamona,
            ofs.cfsamonb => self.cfsamonb,
            ofs.dfsamon => self.dfsamon,
            ofs.ssamona => self.ssamona,
            ofs.ssamonb => self.ssamonb,
            else => 0,
        };
        const shift: u5 = @intCast((offset & 3) * 8);
        return maskWidth(word >> shift, width);
    }

    pub fn write(self: *Pscu, address: u32, width: u3, value: u32) void {
        if (address < win_base or address - win_base >= win_size) return;
        if (self.protection) |guard| {
            if (!guard.allows(sysc.prc.security)) {
                self.ignored_protected +|= 1;
                return;
            }
        }
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        const target: *u32 = switch (aligned) {
            ofs.psarb => &self.psarb,
            ofs.psarc => &self.psarc,
            ofs.psard => &self.psard,
            ofs.psare => &self.psare,
            ofs.mssar => &self.mssar,
            ofs.cfsamona => &self.cfsamona,
            ofs.cfsamonb => &self.cfsamonb,
            ofs.dfsamon => &self.dfsamon,
            ofs.ssamona => &self.ssamona,
            ofs.ssamonb => &self.ssamonb,
            else => return,
        };
        const merged = mergeSubword(target.*, offset & 3, width, value);
        target.* = sanitizeWord(aligned, merged);
    }
};

const TriIds = struct { s: u8, nsc: u8, ns: u8 };

fn classifyTri(offset: u32, sec_end: u32, nsc_end: u32, ids: TriIds) sau_attr.Idau {
    if (offset < sec_end) return .{ .state = .secure, .region = ids.s };
    if (offset < nsc_end) return .{ .state = .callable, .region = ids.nsc };
    return .{ .state = .non_secure, .region = ids.ns };
}

fn sanitizeWord(aligned: u32, raw: u32) u32 {
    return switch (aligned) {
        ofs.psarb => raw | ~@as(u32, 0x804C_0010),
        ofs.psarc => raw | ~@as(u32, 0x1810_2003),
        ofs.psard => raw | ~@as(u32, 0x1C51_780C),
        ofs.psare => raw | ~@as(u32, 0xFC00_0007),
        ofs.mssar => raw | ~@as(u32, 0x0000_0003),
        ofs.cfsamona => raw & reset_val.cfsamona,
        ofs.cfsamonb => raw & reset_val.cfsamonb,
        ofs.dfsamon => raw & reset_val.dfsamon,
        ofs.ssamona => raw & reset_val.ssamona,
        ofs.ssamonb => raw & reset_val.ssamonb,
        else => raw,
    };
}

fn maskWidth(value: u32, width: u3) u32 {
    return switch (width) {
        0 => 0,
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}

fn mergeSubword(current: u32, byte_off: u32, width: u3, value: u32) u32 {
    const shift: u5 = @intCast(byte_off * 8);
    const width_mask: u32 = switch (width) {
        0 => return current,
        1 => 0xFF,
        2 => 0xFFFF,
        else => return value,
    };
    const shifted_mask = width_mask << shift;
    return (current & ~shifted_mask) | ((value & width_mask) << shift);
}

const pscu = @This();

const test_sysc = chip_root.vendor.renesas.ra4t1.sysc;

test "PSCU reset assigns all flash and SRAM Secure and peripherals Non-secure" {
    const unit = pscu.Pscu.init(null);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), unit.read(pscu.win_base + pscu.ofs.psarb, 4));
    try std.testing.expectEqual(pscu.reset_val.cfsamona, unit.read(pscu.win_base + pscu.ofs.cfsamona, 4));
    try std.testing.expectEqual(pscu.reset_val.ssamona, unit.read(pscu.win_base + pscu.ofs.ssamona, 4));

    const cb = pscu.Pscu.resetCallback();
    const cf = cb.answer(0x0000_1000);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.secure, cf.state);
    try std.testing.expectEqual(@as(?u8, 0x07), cf.region);

    const df = cb.answer(0x0800_0400);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.secure, df.state);
    try std.testing.expectEqual(@as(?u8, 0x0B), df.region);

    const sram = cb.answer(0x2000_4000);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.secure, sram.state);
    try std.testing.expectEqual(@as(?u8, 0x0F), sram.region);

    const mmio = cb.answer(0x4011_8900);
    try std.testing.expect(mmio.exempt);
    try std.testing.expectEqual(@as(?u8, null), mmio.region);
}

test "PSCU splits all 8 IDAU regions when unlocked via PRCR.PRC4" {
    var guard = test_sysc.Sysc.init();
    var unit = pscu.Pscu.init(&guard);

    // Locked without PRC4.
    unit.write(pscu.win_base + pscu.ofs.cfsamonb, 4, 32 << 10);
    try std.testing.expectEqual(pscu.reset_val.cfsamonb, unit.cfsamonb);
    try std.testing.expectEqual(@as(u32, 1), unit.ignored_protected);

    guard.write(test_sysc.win_base + test_sysc.ofs.prcr, 2, 0xA510);
    // Code flash: 32 KB S, 32 KB NSC (total 64 KB), rest NS.
    unit.write(pscu.win_base + pscu.ofs.cfsamonb, 4, 32 << 10);
    unit.write(pscu.win_base + pscu.ofs.cfsamona, 4, 2 << 15);
    // Data flash: 2 KB S, 2 KB NS.
    unit.write(pscu.win_base + pscu.ofs.dfsamon, 4, 2 << 10);
    // SRAM0: 8 KB S, 8 KB NSC (total 16 KB), rest NS.
    unit.write(pscu.win_base + pscu.ofs.ssamonb, 4, 8 << 10);
    unit.write(pscu.win_base + pscu.ofs.ssamona, 4, 2 << 13);

    const cb = unit.callback();
    try std.testing.expectEqual(@as(?u8, 0x07), cb.answer(0x0000_7FFC).region);
    try std.testing.expectEqual(@as(?u8, 0x06), cb.answer(0x0000_8000).region);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.callable, cb.answer(0x0000_8000).state);
    try std.testing.expectEqual(@as(?u8, 0x05), cb.answer(0x0001_0000).region);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.non_secure, cb.answer(0x0001_0000).state);

    try std.testing.expectEqual(@as(?u8, 0x0B), cb.answer(0x0800_07FF).region);
    try std.testing.expectEqual(@as(?u8, 0x09), cb.answer(0x0800_0800).region);

    try std.testing.expectEqual(@as(?u8, 0x0F), cb.answer(0x2000_1FFF).region);
    try std.testing.expectEqual(@as(?u8, 0x0E), cb.answer(0x2000_2000).region);
    try std.testing.expectEqual(@as(?u8, 0x0D), cb.answer(0x2000_4000).region);
}

test "PSCU preserves reserved-1 bits on PSARB..PSARE and MSSAR across subword writes" {
    var unit = pscu.Pscu.init(null);
    unit.write(pscu.win_base + pscu.ofs.psarb, 4, 0);
    try std.testing.expectEqual(~@as(u32, 0x804C_0010), unit.read(pscu.win_base + pscu.ofs.psarb, 4));

    // Narrow byte write to byte 0 sets bit 4 back to 1 while leaving upper bytes intact.
    unit.write(pscu.win_base + pscu.ofs.psarb, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0xFF), unit.read(pscu.win_base + pscu.ofs.psarb, 1));
    try std.testing.expectEqual(~@as(u32, 0x804C_0000), unit.read(pscu.win_base + pscu.ofs.psarb, 4));

    unit.write(pscu.win_base + pscu.ofs.psarc, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.psard, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.psare, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.mssar, 4, 0);
    try std.testing.expectEqual(~@as(u32, 0x1810_2003), unit.read(pscu.win_base + pscu.ofs.psarc, 4));
    try std.testing.expectEqual(~@as(u32, 0x1C51_780C), unit.read(pscu.win_base + pscu.ofs.psard, 4));
    try std.testing.expectEqual(~@as(u32, 0xFC00_0007), unit.read(pscu.win_base + pscu.ofs.psare, 4));
    try std.testing.expectEqual(~@as(u32, 0x0000_0003), unit.read(pscu.win_base + pscu.ofs.mssar, 4));
}

test "PSCU zero-width accesses and out-of-window addresses do not mutate or leak state" {
    var unit = pscu.Pscu.init(null);
    unit.write(pscu.win_base + pscu.ofs.cfsamonb, 0, 0);
    try std.testing.expectEqual(pscu.reset_val.cfsamonb, unit.cfsamonb);
    try std.testing.expectEqual(@as(u32, 0), unit.read(pscu.win_base + pscu.ofs.cfsamonb, 0));

    // Out-of-window addresses return 0 and do not increment ignored_protected.
    try std.testing.expectEqual(@as(u32, 0), unit.read(pscu.win_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(pscu.win_base + pscu.win_size, 4));
    unit.write(pscu.win_base + pscu.win_size, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.ignored_protected);
}

test "PSCU saturates ignored_protected counter and exposes working block thunks" {
    var guard = test_sysc.Sysc.init();
    var unit = pscu.Pscu.init(&guard);
    unit.ignored_protected = std.math.maxInt(u32);
    const blk = unit.block();

    blk.writeFn(blk.context, pscu.win_base + pscu.ofs.cfsamona, 4, 0);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.ignored_protected);
    try std.testing.expectEqual(pscu.reset_val.cfsamona, blk.readFn(blk.context, pscu.win_base + pscu.ofs.cfsamona, 4));
}

test "PSCU IDAU handles all-NS zero boundaries and nsc_end <= sec_end cleanly" {
    var unit = pscu.Pscu.init(null);
    // All flash and SRAM set to Non-secure (sec=0, nsc=0).
    unit.write(pscu.win_base + pscu.ofs.cfsamonb, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.cfsamona, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.dfsamon, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.ssamonb, 4, 0);
    unit.write(pscu.win_base + pscu.ofs.ssamona, 4, 0);

    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.non_secure, unit.idauAt(0).state);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.non_secure, unit.idauAt(0x0800_0000).state);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.non_secure, unit.idauAt(0x2000_0000).state);

    // When sec_end >= nsc_end, there is no NSC band: addresses go directly from Secure to NS.
    unit.write(pscu.win_base + pscu.ofs.ssamonb, 4, 16 << 10);
    unit.write(pscu.win_base + pscu.ofs.ssamona, 4, 1 << 13); // 8 KB < 16 KB
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.secure, unit.idauAt(0x2000_3FFF).state);
    try std.testing.expectEqual(chip_root.periph.sau.attribution.State.non_secure, unit.idauAt(0x2000_4000).state);
}
