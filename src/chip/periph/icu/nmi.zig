//! The ICU's NMI and wake-up words (RA8EMU-305): NMIER, NMICLR, NMISR and
//! WUPEN0/WUPEN1.
//!
//! Offsets are ra8_hal/regs/icu.zig's, from the ICU base 0x4000_6000:
//!   NMIER  +0x6100 (32b)  which NMI sources are enabled
//!   NMICLR +0x6110 (32b)  write 1 to clear the matching NMISR bit
//!   NMISR  +0x6120 (32b)  latched NMI status, read only
//!   WUPEN0 +0x61A0 (32b)  wake-up enables, held as written
//!   WUPEN1 +0x61A4 (32b)
//! ra8_icu_init clears all of them, so every image that brings the ICU up
//! (icu_extint_demo, kint_demo) wrote four registers nothing modelled.
//!
//! NMIER is set-only: HUM Ch 14.2.14 makes each enable writable once, to 1,
//! so a zero store keeps what is already set. NMISR stays 0 because no NMI
//! source is modelled; NMICLR clears it anyway, so the sequence is honest
//! the day one is. Nothing here wakes a core: WUPEN is held for the
//! low-power model to read later.
const std = @import("std");

const lanes = @import("../lanes.zig");
const memmap = @import("../../core/memmap.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const base: u32 = 0x4000_6000 + 0x6100;

pub const off = struct {
    pub const nmier: u32 = 0x00;
    pub const nmiclr: u32 = 0x10;
    pub const nmisr: u32 = 0x20;
    pub const wupen0: u32 = 0xA0;
    pub const wupen1: u32 = 0xA4;
    pub const span: u32 = 0xA8;
};

/// NMISR / NMIER / NMICLR bit positions (HUM Ch 14.2.13-15 pp 536-546).
pub const bit = struct {
    pub const iwdt: u32 = 1 << 0;
    pub const wdt: u32 = 1 << 1;
    pub const pvd1: u32 = 1 << 2;
    pub const pvd2: u32 = 1 << 3;
    pub const sost: u32 = 1 << 5;
    pub const ost: u32 = 1 << 6;
    pub const nmi_pin: u32 = 1 << 7;
    pub const bus: u32 = 1 << 12;
    pub const sram_ecc: u32 = 1 << 13;
    pub const local_mem: u32 = 1 << 14;
    pub const lockup: u32 = 1 << 15;
    pub const fpu: u32 = 1 << 16;
    pub const mram_mrc: u32 = 1 << 17;
    pub const mram_mre: u32 = 1 << 18;
    pub const ipc: u32 = 1 << 20;
};

/// Armv8-M SCB.ICSR.NMIPENDSET bit (bit 31).
pub const icsr_nmipendset: u32 = 1 << 31;

/// Assert SCB.ICSR.NMIPENDSET on `core` so the core enters exception 2 (NMI).
pub fn pendNmi(core: anytype) !void {
    const icsr = try core.readWord(memmap.scb.icsr);
    if (icsr & icsr_nmipendset == 0) try core.writeWord(memmap.scb.icsr, icsr | icsr_nmipendset);
}

pub const Nmi = struct {
    enabled: u32 = 0,
    status: u32 = 0,
    wake: [2]u32 = .{ 0, 0 },
    writes: u32 = 0,
    cpu1_enabled: u32 = 0,
    cpu1_status: u32 = 0,

    pub fn quiet(self: *const Nmi) bool {
        return self.writes == 0 and self.status == 0 and self.cpu1_status == 0;
    }

    /// Latch enabled NMI source bits on CPU0; returns true when at least one enabled bit fired.
    pub fn raise(self: *Nmi, mask: u32) bool {
        return self.raiseFor(.cpu0, mask);
    }

    /// Latch enabled NMI source bits on `issuer`'s NMI bank.
    pub fn raiseFor(self: *Nmi, issuer: periph.Issuer, mask: u32) bool {
        const en = if (issuer == .cpu1) self.cpu1_enabled else self.enabled;
        const active = mask & en;
        if (active == 0) return false;
        if (issuer == .cpu1) {
            self.cpu1_status |= active;
        } else {
            self.status |= active;
        }
        return true;
    }

    pub fn read(self: *const Nmi, address: u32, width: u3) u32 {
        return self.readOn(.cpu0, address, width);
    }

    pub fn readOn(self: *const Nmi, issuer: periph.Issuer, address: u32, width: u3) u32 {
        if (width == 0 or address < base or address - base >= off.span) return 0;
        const offset = address - base;
        const en = if (issuer == .cpu1) self.cpu1_enabled else self.enabled;
        const st = if (issuer == .cpu1) self.cpu1_status else self.status;
        const word: u32 = switch (offset & ~@as(u32, 0x3)) {
            off.nmier => en,
            off.nmisr => st,
            off.wupen0 => self.wake[0],
            off.wupen1 => self.wake[1],
            else => 0,
        };
        return lanes.part(word, offset & 0x3, width);
    }

    pub fn write(self: *Nmi, address: u32, width: u3, value: u32) void {
        self.writeOn(.cpu0, address, width, value);
    }

    pub fn writeOn(self: *Nmi, issuer: periph.Issuer, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < base or address - base >= off.span) return;
        const offset = address - base;
        self.writes +|= 1;
        const bits = lanes.merge(0, offset & 0x3, width, value);
        const en = if (issuer == .cpu1) &self.cpu1_enabled else &self.enabled;
        const st = if (issuer == .cpu1) &self.cpu1_status else &self.status;
        switch (offset & ~@as(u32, 0x3)) {
            off.nmier => en.* |= bits,
            off.nmiclr => st.* &= ~bits,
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
    try std.testing.expect(unit.quiet());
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
