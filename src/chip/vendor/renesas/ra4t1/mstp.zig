//! RA4T1 Module-Stop Control Registers `MSTPCRA`..`MSTPCRE` (`MSTP = 0x4008_4000`)
//! and bus clock gate (R01UH0999EJ0140 Rev.1.40 Ch. 10, pp. 186-191; RA8EMU-A-71, RA8EMU-1600).
//!
//! Reset values leave SRAM0 + DMAC/DTC active in `MSTPCRA = 0xFFBF_FF7E` and
//! peripheral modules stopped (`0xFFFF_FFFF` in `MSTPCRB..E`). Gated peripherals
//! refuse register access while their corresponding MSTP bit is 1.
const std = @import("std");

const chip = @import("../../../root.zig");

const registry = chip.periph.registry;

pub const win_base: u32 = 0x4008_4000;
const win_size: u32 = 0x20;

pub const ofs = struct {
    pub const a: u32 = 0x000;
    pub const b: u32 = 0x004;
    pub const c: u32 = 0x008;
    pub const d: u32 = 0x00C;
    pub const e: u32 = 0x010;
};

pub const bit = struct {
    pub const dma: u32 = 1 << 22; // MSTPCRA
    pub const i3c0: u32 = 1 << 4; // MSTPCRB
    pub const spi1: u32 = 1 << 18; // MSTPCRB
    pub const spi0: u32 = 1 << 19; // MSTPCRB
    pub const sci9: u32 = 1 << 22; // MSTPCRB
    pub const sci0: u32 = 1 << 31; // MSTPCRB
    pub const cac: u32 = 1 << 0; // MSTPCRC
    pub const crc: u32 = 1 << 1; // MSTPCRC
    pub const doc: u32 = 1 << 13; // MSTPCRC
    pub const elc: u32 = 1 << 14; // MSTPCRC
    pub const tfu: u32 = 1 << 20; // MSTPCRC
    pub const canfd0: u32 = 1 << 27; // MSTPCRC
    pub const agt1: u32 = 1 << 2; // MSTPCRD
    pub const agt0: u32 = 1 << 3; // MSTPCRD
    pub const poeg3: u32 = 1 << 11; // MSTPCRD
    pub const poeg2: u32 = 1 << 12; // MSTPCRD
    pub const poeg1: u32 = 1 << 13; // MSTPCRD
    pub const poeg0: u32 = 1 << 14; // MSTPCRD
    pub const adc0: u32 = 1 << 16; // MSTPCRD
    pub const dac12: u32 = 1 << 20; // MSTPCRD
    pub const tsn: u32 = 1 << 22; // MSTPCRD
    pub const acmphs2: u32 = 1 << 26; // MSTPCRD
    pub const acmphs1: u32 = 1 << 27; // MSTPCRD
    pub const acmphs0: u32 = 1 << 28; // MSTPCRD
};

pub const Mstp = struct {
    a: u32 = 0xFFBF_FF7E,
    b: u32 = 0xFFFF_FFFF,
    c: u32 = 0xFFFF_FFFF,
    d: u32 = 0xFFFF_FFFF,
    e: u32 = 0xFFFF_FFFF,
    stopped_reads: u64 = 0,
    stopped_writes: u64 = 0,

    pub fn init() Mstp {
        return .{};
    }

    pub fn block(self: *Mstp) registry.Block {
        return .{
            .name = "RA4T1 MSTP",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn gate(self: *Mstp) registry.Gate {
        return .{
            .context = self,
            .stoppedFn = stoppedThunk,
            .noteFn = noteThunk,
        };
    }

    fn sciActive(self: *const Mstp, channel: u1) bool {
        return (self.b & (if (channel == 0) bit.sci0 else bit.sci9)) == 0;
    }

    fn agtActive(self: *const Mstp, channel: u1) bool {
        return (self.d & (if (channel == 0) bit.agt0 else bit.agt1)) == 0;
    }

    fn gptActive(self: *const Mstp, channel: u3) bool {
        if (channel > 5) return false;
        const shift: u5 = @intCast(31 - @as(u5, channel));
        return (self.e & (@as(u32, 1) << shift)) == 0;
    }

    fn poegActive(self: *const Mstp, grp: u2) bool {
        const shift: u5 = @intCast(14 - @as(u5, grp));
        return (self.d & (@as(u32, 1) << shift)) == 0;
    }

    fn acmphsActive(self: *const Mstp, ch: u2) bool {
        if (ch > 2) return false;
        const shift: u5 = @intCast(28 - @as(u5, ch));
        return (self.d & (@as(u32, 1) << shift)) == 0;
    }

    fn isStoppedAddress(self: *const Mstp, address: u32) bool {
        if (address < 0x4008_0000) return self.stoppedLowBus(address);
        if (address < 0x4010_0000) return self.stoppedMidBus(address);
        return self.stoppedHighBus(address);
    }

    fn stoppedLowBus(self: *const Mstp, address: u32) bool {
        if (address >= 0x4000_5000 and address < 0x4000_5440) return (self.a & bit.dma) != 0;
        if (address >= 0x4002_1000 and address < 0x4002_1020) return (self.c & bit.tfu) != 0;
        return false;
    }

    fn stoppedMidBus(self: *const Mstp, address: u32) bool {
        if (address >= 0x4008_2000 and address < 0x4008_2100) return (self.c & bit.elc) != 0;
        if (address >= 0x4008_3600 and address < 0x4008_3610) return (self.c & bit.cac) != 0;
        if (address >= 0x4008_A000 and address < 0x4008_A400) {
            return !self.poegActive(@truncate((address - 0x4008_A000) >> 8));
        }
        if (address >= 0x400B_0000 and address < 0x400B_1920) return (self.c & bit.canfd0) != 0;
        if (address >= 0x400E_8000 and address < 0x400E_8200) {
            return !self.agtActive(@truncate((address - 0x400E_8000) >> 8));
        }
        if (address >= 0x400F_3000 and address < 0x400F_3004) return (self.d & bit.tsn) != 0;
        if (address >= 0x400F_4000 and address < 0x400F_4300) {
            return !self.acmphsActive(@truncate((address - 0x400F_4000) >> 8));
        }
        return false;
    }

    fn stoppedHighBus(self: *const Mstp, address: u32) bool {
        if (address >= 0x4016_0000) return self.stoppedAnalogTimerBus(address);
        if (address >= 0x4010_8000 and address < 0x4010_8010) return (self.c & bit.crc) != 0;
        if (address >= 0x4010_9000 and address < 0x4010_9010) return (self.c & bit.doc) != 0;
        if (address >= 0x4011_8000 and address < 0x4011_8100) return !self.sciActive(0);
        if (address >= 0x4011_8900 and address < 0x4011_8A00) return !self.sciActive(1);
        if (address >= 0x4011_A000 and address < 0x4011_A100) return (self.b & bit.spi0) != 0;
        if (address >= 0x4011_A100 and address < 0x4011_A200) return (self.b & bit.spi1) != 0;
        if (address >= 0x4011_F000 and address < 0x4011_F400) return (self.b & bit.i3c0) != 0;
        return false;
    }

    fn stoppedAnalogTimerBus(self: *const Mstp, address: u32) bool {
        if (address >= 0x4016_9000 and address < 0x4016_9600) {
            return !self.gptActive(@truncate((address - 0x4016_9000) >> 8));
        }
        if (address >= 0x4017_0000 and address < 0x4017_0200) return (self.d & bit.adc0) != 0;
        if (address >= 0x4017_1000 and address < 0x4017_1100) return (self.d & bit.dac12) != 0;
        return false;
    }

    fn stoppedThunk(ctx: *anyopaque, address: u32) bool {
        const self: *const Mstp = @ptrCast(@alignCast(ctx));
        return self.isStoppedAddress(address);
    }

    fn noteThunk(ctx: *anyopaque, _: u32, access: registry.Access) void {
        const self: *Mstp = @ptrCast(@alignCast(ctx));
        switch (access) {
            .read => self.stopped_reads +%= 1,
            .write => self.stopped_writes +%= 1,
        }
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Mstp = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Mstp = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Mstp, address: u32, width: u3) u32 {
        if (address < win_base or address - win_base >= win_size) return 0;
        const offset = address - win_base;
        const word = switch (offset & ~@as(u32, 3)) {
            ofs.a => self.a,
            ofs.b => self.b,
            ofs.c => self.c,
            ofs.d => self.d,
            ofs.e => self.e,
            else => 0,
        };
        const shift: u5 = @intCast((offset & 3) * 8);
        return switch (width) {
            1 => (word >> shift) & 0xFF,
            2 => (word >> shift) & 0xFFFF,
            else => word,
        };
    }

    pub fn write(self: *Mstp, address: u32, width: u3, value: u32) void {
        if (address < win_base or address - win_base >= win_size) return;
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        const target: *u32 = switch (aligned) {
            ofs.a => &self.a,
            ofs.b => &self.b,
            ofs.c => &self.c,
            ofs.d => &self.d,
            ofs.e => &self.e,
            else => return,
        };
        const shift: u5 = @intCast((offset & 3) * 8);
        const mask_w: u32 = switch (width) {
            1 => 0xFF,
            2 => 0xFFFF,
            else => {
                target.* = value;
                return;
            },
        };
        const shifted = mask_w << shift;
        target.* = (target.* & ~shifted) | ((value & mask_w) << shift);
    }
};

const mstp = @This();

test "MSTP reset values and peripheral gating match RA4T1 HUM Ch 10" {
    var unit = mstp.Mstp.init();
    try std.testing.expectEqual(@as(u32, 0xFFBF_FF7E), unit.read(mstp.win_base + mstp.ofs.a, 4));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), unit.read(mstp.win_base + mstp.ofs.b, 4));
    try std.testing.expect(!unit.isStoppedAddress(0x4000_5000)); // DMAC active at reset
    try std.testing.expect(unit.isStoppedAddress(0x4011_8900));
    try std.testing.expect(unit.isStoppedAddress(0x4016_9000));
    try std.testing.expect(unit.isStoppedAddress(0x4017_0000)); // ADC120 stopped
    try std.testing.expect(unit.isStoppedAddress(0x4002_1000)); // TFU stopped
    try std.testing.expect(!unit.isStoppedAddress(0x4008_0040)); // PORT2 never gated
    try std.testing.expect(!unit.isStoppedAddress(0x4008_3400)); // WDT never gated

    unit.write(mstp.win_base + mstp.ofs.b, 4, ~mstp.bit.sci9);
    try std.testing.expect(!unit.isStoppedAddress(0x4011_8900));
    unit.write(mstp.win_base + mstp.ofs.d, 4, ~mstp.bit.adc0);
    try std.testing.expect(!unit.isStoppedAddress(0x4017_0000));
    unit.write(mstp.win_base + mstp.ofs.c, 4, ~mstp.bit.tfu);
    try std.testing.expect(!unit.isStoppedAddress(0x4002_1000));
}

test "MSTP sub-word and word writes preserve unaddressed bytes symmetrically with reads" {
    var unit = mstp.Mstp.init();
    unit.write(mstp.win_base + mstp.ofs.b + 2, 1, 0xBF);
    try std.testing.expectEqual(@as(u32, 0xFFBF_FFFF), unit.read(mstp.win_base + mstp.ofs.b, 4));
    try std.testing.expectEqual(@as(u32, 0xBF), unit.read(mstp.win_base + mstp.ofs.b + 2, 1));
    unit.write(mstp.win_base + mstp.ofs.b + 1, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.read(mstp.win_base + mstp.ofs.b, 4));
}
