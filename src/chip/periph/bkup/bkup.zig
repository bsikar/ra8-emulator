//! VBATT backup: the reset-retained register file, and the writes PRCR drops.
//!
//! The RA8D2 keeps 128 battery-backed bytes (VBTBKR0..127) in the R_SYSTEM
//! block at 0x4001_ED00, reachable through the VBATT window that starts at
//! VBTBER (0x4001_EC40). On silicon they keep their contents across a reset,
//! which is the contract a survival demo checks. Ported from
//! board_periph_bkup.c on dev.
//!
//!   VBTBER   (+0x000, 8b)  access enable, VBAE at bit 3, reset value 0x08
//!   VBTBKR0  (+0x0C0, 8b)  first of 128 byte-wide backup slots
//!
//! Two silicon preconditions gate a write here and both are modelled:
//!
//!   1. PRCR.PRC1 unlocked. Every register in the VBATT file is named under
//!      PRC1 (HUM Ch 13.1 Table 13.1 p 521). A write with PRC1 locked is
//!      discarded silently. That is the #131 root cause, bench-confirmed by
//!      J-Link: VBTBKR0 written with PRCR locked reads back 0x0000_0000, and
//!      after PRCR = 0xA502 the identical write sticks.
//!   2. VBTBER.VBAE set (HUM Ch 12.2.6 p 504, "You must write 1 to VBAE before
//!      accessing VBTBKR"). VBAE is already 1 out of reset, which is exactly
//!      why modelling only VBAE left the emulator green while the bench was
//!      red.
//!
//! Reads are never gated: PRCR gates writes only (HUM Ch 13.1 p 520), so a
//! dropped write shows up as a read-back of the old value rather than a fault.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const ctrl = @import("ctrl.zig");

/// VBTBPCR1, outside the window: pcr1.zig.
pub const pcr1 = @import("pcr1.zig");
const periph = @import("../registry.zig");
const prcr = @import("../prcr.zig");

/// VBATT window geometry (ra8_bkup_regs.h).
pub const win_base: u32 = 0x4001_EC40;
pub const win_span: u32 = 0x180;

pub const off_vbtber: u32 = ctrl.off.vbtber;
const off_vbtbkr0: u32 = 0x0C0;
const reg_count: u32 = 128;

/// VBTBER fields, owned by the control file next door.
pub const vbtber = ctrl.vbtber;

/// Why a write was dropped, so the report can name the cause instead of
/// leaving it to be inferred from a failing banner.
const Drop = enum { none, locked, disabled };

/// The battery-backed domain: the retained bytes, the access-enable byte and
/// the counters behind the end-of-run line.
pub const Bkup = struct {
    /// The retained bytes. `resetControl` deliberately leaves these alone:
    /// they clear only when the emulator process starts, which models the
    /// first-ever boot with a dead battery.
    data: [reg_count]u8 = @splat(0),
    /// Every BAT*/VBT* register in the window that is not a data byte.
    control: ctrl.Control = ctrl.Control.init(),
    writes: u32 = 0,
    dropped_locked: u32 = 0,
    dropped_disabled: u32 = 0,
    /// Stores to a control register that PRC1 dropped.
    control_locked: u32 = 0,
    /// The protection model this block asks before accepting a store.
    protection: *const prcr.Prcr,

    pub fn init(protection: *const prcr.Prcr) Bkup {
        return .{ .protection = protection };
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Bkup) bool {
        return self.writes == 0 and self.dropped_locked == 0 and self.dropped_disabled == 0;
    }

    /// A peripheral reset clears the control state and keeps the data, which
    /// is what makes the domain survive a reboot into the same process.
    fn resetControl(self: *Bkup) void {
        self.control.reset();
        self.writes = 0;
        self.dropped_locked = 0;
        self.dropped_disabled = 0;
        self.control_locked = 0;
    }

    /// What stopped the last write, for the report.
    pub fn lastDrop(self: *const Bkup) Drop {
        if (self.dropped_locked != 0) return .locked;
        if (self.dropped_disabled != 0) return .disabled;
        return .none;
    }

    pub fn read(self: *Bkup, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        var value: u32 = 0;
        var i: u32 = 0;
        if (offset < off_vbtbkr0) {
            while (i < width) : (i += 1) {
                const byte = self.control.read(offset + i);
                value |= @as(u32, byte) << @intCast(i * 8);
            }
            return value;
        }
        const index = offset - off_vbtbkr0;
        while (i < width and index + i < reg_count) : (i += 1) {
            value |= @as(u32, self.data[index + i]) << @intCast(i * 8);
        }
        return value;
    }

    pub fn write(self: *Bkup, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        if (!self.protection.unlocked(prcr.group.lpm)) {
            if (offset >= off_vbtbkr0) {
                if (offset - off_vbtbkr0 < reg_count) self.dropped_locked +%= 1;
            } else {
                self.control_locked +%= 1;
            }
            return;
        }
        if (offset < off_vbtbkr0) {
            var byte: u32 = 0;
            while (byte < width) : (byte += 1) {
                const taken: u8 = @truncate(value >> @intCast(byte * 8));
                self.control.write(offset + byte, taken);
            }
            return;
        }
        const index = offset - off_vbtbkr0;
        if (index >= reg_count) return;
        if (!self.control.vbaeSet()) {
            self.dropped_disabled +%= 1;
            return;
        }
        var i: u32 = 0;
        while (i < width and index + i < reg_count) : (i += 1) {
            self.data[index + i] = @truncate(value >> @intCast(i * 8));
        }
        self.writes +%= 1;
    }

    pub fn block(self: *Bkup) periph.Block {
        return .{
            .name = "VBATT-BKUP",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Bkup = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Bkup = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one backup slot, so a test or a later slice does not have to
/// do the arithmetic itself.
pub fn slotAddress(index: u32) u32 {
    return win_base + off_vbtbkr0 + index;
}

const bkup = @This();

const test_prcr = chip_root.periph.prcr;

fn test_unlocked() test_prcr.Prcr {
    var protection = test_prcr.Prcr.init();
    protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.lpm));
    return protection;
}

test "a write with PRC1 locked vanishes and reads back as zero" {
    var protection = test_prcr.Prcr.init();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.slotAddress(0), 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(bkup.slotAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), unit.writes);
}

test "the same write sticks once PRCR unlocks PRC1" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.slotAddress(0), 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), unit.read(bkup.slotAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.writes);
    try std.testing.expectEqual(@as(u32, 0), unit.dropped_locked);
}

test "VBAE is already armed out of reset" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    try std.testing.expectEqual(@as(u32, bkup.vbtber.reset), unit.read(bkup.win_base, 1));
    try std.testing.expect(unit.read(bkup.win_base, 1) & bkup.vbtber.vbae != 0);
}

test "clearing VBAE drops the next backup write" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.win_base, 1, 0);
    unit.write(bkup.slotAddress(4), 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0), unit.read(bkup.slotAddress(4), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_disabled);
    try std.testing.expectEqual(bkup.Drop.disabled, unit.lastDrop());
}

test "VBTBER itself is PRC1-gated, so a locked clear of VBAE changes nothing" {
    var protection = test_prcr.Prcr.init();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.win_base, 1, 0);
    try std.testing.expectEqual(@as(u32, bkup.vbtber.reset), unit.read(bkup.win_base, 1));
    // A dropped VBTBER write is not a dropped backup write: it is not counted.
    try std.testing.expectEqual(@as(u32, 0), unit.dropped_locked);
}

test "a reset keeps the data and clears the control state" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.slotAddress(8), 4, 0xA5A5_5A5A);
    unit.write(bkup.win_base, 1, 0);
    unit.resetControl();
    try std.testing.expectEqual(@as(u32, 0xA5A5_5A5A), unit.read(bkup.slotAddress(8), 4));
    try std.testing.expectEqual(@as(u32, bkup.vbtber.reset), unit.read(bkup.win_base, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.writes);
}

test "narrow and wide accesses reach the same bytes" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.slotAddress(12), 4, 0x1122_3344);
    try std.testing.expectEqual(@as(u32, 0x44), unit.read(bkup.slotAddress(12), 1));
    try std.testing.expectEqual(@as(u32, 0x2233), unit.read(bkup.slotAddress(13), 2));
    unit.write(bkup.slotAddress(13), 1, 0xEE);
    try std.testing.expectEqual(@as(u32, 0x1122_EE44), unit.read(bkup.slotAddress(12), 4));
}

test "a write runs off the end of the file instead of past it" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.slotAddress(bkup.reg_count - 2), 4, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u32, 0xCCDD), unit.read(bkup.slotAddress(bkup.reg_count - 2), 2));
    try std.testing.expectEqual(@as(u32, 1), unit.writes);
}

test "an untouched unit stays out of the report" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    try std.testing.expect(unit.quiet());
    unit.write(bkup.slotAddress(0), 1, 1);
    try std.testing.expect(!unit.quiet());
}

test "the #131 sequence end to end through the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var protection = test_prcr.Prcr.init();
    var unit = bkup.Bkup.init(&protection);
    try bus.add(protection.block());
    try bus.add(unit.block());

    // Locked: the write vanishes, exactly as on the bench.
    bus.write(bkup.slotAddress(0), 4, 0x5AA5_1234);
    try std.testing.expectEqual(@as(u32, 0), bus.read(bkup.slotAddress(0), 4));

    // PRCR = 0xA502, then the identical write sticks.
    bus.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.lpm));
    bus.write(bkup.slotAddress(0), 4, 0x5AA5_1234);
    try std.testing.expectEqual(@as(u32, 0x5AA5_1234), bus.read(bkup.slotAddress(0), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 1), unit.writes);
}

test "writes outside the backup register array or window do not inflate counters" {
    var protection = test_unlocked();
    var unit = bkup.Bkup.init(&protection);
    unit.write(bkup.slotAddress(bkup.reg_count), 1, 0xAB);
    unit.write(bkup.win_base + bkup.win_span, 4, 0xDEAD_BEEF);
    unit.write(bkup.win_base - 1, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), unit.writes);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(bkup.win_base + bkup.win_span, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(bkup.win_base - 1, 1));
}

test {
    _ = ctrl;
    _ = pcr1;
}
