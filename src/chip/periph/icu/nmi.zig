//! The ICU's NMI and wake-up words (RA8EMU-305): NMIER, NMICLR, NMISR and
//! WUPEN0/WUPEN1.
//!
//! Offsets are ra8_hal/regs/icu.zig's, from the ICU base 0x4000_6000:
//!   NMIER  +0x6100 (32b)  which NMI sources are enabled
//!   NMICLR +0x6110 (32b)  write 1 to clear the matching NMISR bit
//!   NMISR  +0x6120 (32b)  latched NMI status, read only
//!   WUPEN0 +0x61A0 (32b)  wake-up enables, held as written
//!   WUPEN1 +0x61A4 (32b)
//!
//! NMIER is set-only: HUM Ch 14.2.14 makes each enable writable once, to 1,
//! so a zero store keeps what is already set. Raising an NMI source latches
//! its NMISR bit when enabled in NMIER and requests NMI via SCB.ICSR.NMIPENDSET.
const std = @import("std");

const lanes = @import("../lanes.zig");
const memmap = @import("../../core/memmap.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const base: u32 = 0x4000_6000 + 0x6100;

/// SCB.ICSR.NMIPENDSET (bit 31).
pub const icsr_nmipendset: u32 = 1 << 31;

/// NMIER / NMICLR / NMISR source bit positions (HUM Ch 14.2.14-16).
pub const bit = struct {
    pub const iwdt: u32 = 1 << 0;
    pub const wdt: u32 = 1 << 1;
    pub const pvd1: u32 = 1 << 2;
    pub const pvd2: u32 = 1 << 3;
    pub const nmi_pin: u32 = 1 << 7;
    pub const sram_ecc: u32 = 1 << 13;
    pub const ipc: u32 = 1 << 20;
};

pub const off = struct {
    pub const nmier: u32 = 0x00;
    pub const nmiclr: u32 = 0x10;
    pub const nmisr: u32 = 0x20;
    pub const wupen0: u32 = 0xA0;
    pub const wupen1: u32 = 0xA4;
    pub const span: u32 = 0xA8;
};

pub const Nmi = struct {
    enabled: u32 = 0,
    status: u32 = 0,
    wake: [2]u32 = .{ 0, 0 },
    writes: u32 = 0,

    pub fn quiet(self: *const Nmi) bool {
        return self.writes == 0 and self.status == 0;
    }

    /// Latch `mask` bits enabled in `NMIER` into `NMISR`. Returns true when at
    /// least one enabled NMI source fired.
    pub fn raise(self: *Nmi, mask: u32) bool {
        const fired = mask & self.enabled;
        if (fired == 0) return false;
        self.status |= fired;
        return true;
    }

    pub fn read(self: *const Nmi, address: u32, width: u3) u32 {
        if (width == 0 or address < base or address - base >= off.span) return 0;
        const offset = address - base;
        const word: u32 = switch (offset & ~@as(u32, 0x3)) {
            off.nmier => self.enabled,
            off.nmisr => self.status,
            off.wupen0 => self.wake[0],
            off.wupen1 => self.wake[1],
            else => 0,
        };
        return lanes.part(word, offset & 0x3, width);
    }

    pub fn write(self: *Nmi, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < base or address - base >= off.span) return;
        const offset = address - base;
        self.writes +|= 1;
        const bits = lanes.merge(0, offset & 0x3, width, value);
        switch (offset & ~@as(u32, 0x3)) {
            off.nmier => self.enabled |= bits,
            off.nmiclr => self.status &= ~bits,
            off.wupen0 => self.wake[0] = lanes.merge(self.wake[0], offset & 0x3, width, value),
            off.wupen1 => self.wake[1] = lanes.merge(self.wake[1], offset & 0x3, width, value),
            else => {},
        }
    }

    pub fn block(self: *Nmi) periph.Block {
        return .{
            .name = "ICU NMI and wake-up",
            .base = base,
            .size = off.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

/// Assert SCB.ICSR.NMIPENDSET on `core`.
pub fn pendNmi(core: anytype) !void {
    const cur = try core.readWord(memmap.scb.icsr);
    try core.writeWord(memmap.scb.icsr, cur | icsr_nmipendset);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Nmi = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Nmi = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const nmi = @This();

fn reg(offset: u32) u32 {
    return nmi.base + offset;
}

test "the block sits where ra8_icu_init writes" {
    try std.testing.expectEqual(@as(u32, 0x4000_C100), reg(nmi.off.nmier));
    try std.testing.expectEqual(@as(u32, 0x4000_C110), reg(nmi.off.nmiclr));
    try std.testing.expectEqual(@as(u32, 0x4000_C1A0), reg(nmi.off.wupen0));
    try std.testing.expectEqual(@as(u32, 0x4000_C1A4), reg(nmi.off.wupen1));
}

test "NMIER bits can be set but a zero store does not clear them" {
    var unit: nmi.Nmi = .{};
    unit.write(reg(nmi.off.nmier), 4, 0x3);
    unit.write(reg(nmi.off.nmier), 4, 0);
    try std.testing.expectEqual(@as(u32, 0x3), unit.read(reg(nmi.off.nmier), 4));
    try std.testing.expect(!unit.quiet());
}

test "NMICLR clears the status bits it is given and reads 0" {
    var unit: nmi.Nmi = .{ .status = 0x6 };
    unit.write(reg(nmi.off.nmiclr), 4, 0x2);
    try std.testing.expectEqual(@as(u32, 0x4), unit.read(reg(nmi.off.nmisr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(nmi.off.nmiclr), 4));
}

test "NMISR ignores stores" {
    var unit: nmi.Nmi = .{};
    unit.write(reg(nmi.off.nmisr), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(nmi.off.nmisr), 4));
}

test "raise latches NMISR only for bits enabled in NMIER" {
    var unit: nmi.Nmi = .{};
    try std.testing.expect(!unit.raise(nmi.bit.iwdt));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(nmi.off.nmisr), 4));
    unit.write(reg(nmi.off.nmier), 4, nmi.bit.iwdt | nmi.bit.pvd1);
    try std.testing.expect(unit.raise(nmi.bit.iwdt | nmi.bit.pvd2));
    try std.testing.expectEqual(nmi.bit.iwdt, unit.read(reg(nmi.off.nmisr), 4));
}

test "WUPEN0 and WUPEN1 hold what was written" {
    var unit: nmi.Nmi = .{};
    unit.write(reg(nmi.off.wupen0), 4, 0x8000_0001);
    unit.write(reg(nmi.off.wupen1), 4, 0x10);
    try std.testing.expectEqual(@as(u32, 0x8000_0001), unit.read(reg(nmi.off.wupen0), 4));
    try std.testing.expectEqual(@as(u32, 0x10), unit.read(reg(nmi.off.wupen1), 4));
}

test "the board ICU puts the block on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: nmi.Nmi = .{};
    try bus.add(unit.block());
    bus.write(0x4000_C1A4, 4, 0x5);
    try std.testing.expectEqual(@as(u32, 0x5), unit.wake[1]);
}

test "icu nmi guards width zero and out-of-window addresses without latching NMIER or clearing NMISR" {
    var unit: nmi.Nmi = .{ .status = 0x0F };
    unit.write(reg(nmi.off.nmier), 0, 0xFFFF_FFFF);
    unit.write(reg(nmi.off.nmiclr), 0, 0xFFFF_FFFF);
    unit.write(reg(nmi.off.wupen0), 0, 0xFFFF_FFFF);
    unit.write(nmi.base - 4, 4, 0xFFFF_FFFF);
    unit.write(nmi.base + nmi.off.span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.writes);
    try std.testing.expectEqual(@as(u32, 0), unit.enabled);
    try std.testing.expectEqual(@as(u32, 0x0F), unit.status);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(nmi.off.nmisr), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmi.base - 4, 4));
}

test "icu nmi supports narrow byte lanes on NMIER, NMICLR, and WUPEN and exposes peekFn" {
    var unit: nmi.Nmi = .{ .status = 0x00FF_00FF };
    const blk = unit.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    blk.writeFn(blk.context, reg(nmi.off.nmier) + 1, 1, 0x05);
    blk.writeFn(blk.context, reg(nmi.off.nmiclr) + 2, 1, 0x0F);
    blk.writeFn(blk.context, reg(nmi.off.wupen0) + 1, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0x0000_0500), peek(blk.context, reg(nmi.off.nmier), 4));
    try std.testing.expectEqual(@as(u32, 0x00F0_00FF), peek(blk.context, reg(nmi.off.nmisr), 4));
    try std.testing.expectEqual(@as(u32, 0x0000_AB00), peek(blk.context, reg(nmi.off.wupen0), 4));
}

test "icu nmi saturates writes counter near maxInt keeping quiet false" {
    var unit: nmi.Nmi = .{ .writes = std.math.maxInt(u32) };
    unit.write(reg(nmi.off.wupen1), 4, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expect(!unit.quiet());
}
