//! VREG internal voltage regulator registers in SYSC (ra8_hal/src/vreg.zig,
//! HUM Ch 20.2.10 & Ch 68):
//!
//!   DCDCCTL (0x4001_E440, 8b)  DCDCON(b0), OCPEN(b1), STOPZA(b4), LCBOOST(b5), FST(b6), PD(b7)
//!   VCCSEL  (0x4001_E441, 8b)  VCC range selector [1:0] (0: 2.4-2.7V, 1: 2.7-3.0V, 2: 3.0-3.6V)
//!   LVOCR   (0x4001_EAB0, 8b)  LVO0E(b0), LVO1E(b1), resets to 0x03
//!
//! All three registers sit behind PRCR.PRC1 (`prcr.group.lpm`): writes with
//! PRC1 locked are silently dropped and counted.
const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// PRCR protection group guarding VREG (group 1, LPM/power).
pub const guard: u16 = prcr.group.lpm;

pub const Slot = struct {
    address: u32,
    size: u32,
    name: []const u8,
};

pub const slots = [_]Slot{
    .{ .address = 0x4001_E440, .size = 2, .name = "VREG-DCDC" },
    .{ .address = 0x4001_EAB0, .size = 1, .name = "VREG-LVOCR" },
};

pub const addr = struct {
    pub const dcdcctl: u32 = 0x4001_E440;
    pub const vccsel: u32 = 0x4001_E441;
    pub const lvocr: u32 = 0x4001_EAB0;
};

pub const dcdc = struct {
    pub const dcdcon: u8 = 0x01;
    pub const ocpen: u8 = 0x02;
    pub const stopza: u8 = 0x10;
    pub const lcboost: u8 = 0x20;
    pub const fst: u8 = 0x40;
    pub const pd: u8 = 0x80;
    pub const writable: u8 = 0xF3;
};

pub const vccsel_mask: u8 = 0x03;
pub const lvocr_mask: u8 = 0x03;
/// HUM Ch 20.2.10 reset value for LVOCR (LVO1E=1, LVO0E=1).
pub const lvocr_reset: u8 = 0x03;

pub const Mode = enum { ldo, dcdc };

pub const Unit = struct {
    protection: ?*const prcr.Prcr = null,
    dcdcctl: u8 = 0,
    vccsel: u8 = 0,
    lvocr: u8 = lvocr_reset,
    stores: u32 = 0,
    dropped_locked: u32 = 0,
    mode_switches: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.dropped_locked == 0;
    }

    pub fn mode(self: *const Unit) Mode {
        return if (self.dcdcctl & dcdc.dcdcon != 0) .dcdc else .ldo;
    }

    pub fn dcdcReady(self: *const Unit) bool {
        return (self.dcdcctl & dcdc.dcdcon != 0) and (self.dcdcctl & dcdc.pd == 0);
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        if (address == addr.dcdcctl) {
            if (width >= 2) return @as(u32, self.dcdcctl) | (@as(u32, self.vccsel) << 8);
            return self.dcdcctl;
        }
        if (address == addr.vccsel) return self.vccsel;
        if (address == addr.lvocr) return self.lvocr;
        return 0;
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        if (!self.covers(address)) return;
        const prot = self.protection orelse {
            self.dropped_locked +%= 1;
            return;
        };
        if (!prot.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        if (address == addr.dcdcctl) {
            self.writeDcdc(@truncate(value));
            if (width >= 2) self.vccsel = @as(u8, @truncate(value >> 8)) & vccsel_mask;
            self.stores +%= 1;
            return;
        }
        if (address == addr.vccsel) {
            self.vccsel = @as(u8, @truncate(value)) & vccsel_mask;
            self.stores +%= 1;
            return;
        }
        if (address == addr.lvocr) {
            self.lvocr = @as(u8, @truncate(value)) & lvocr_mask;
            self.stores +%= 1;
        }
    }

    pub fn block(self: *Unit, slot_index: usize) periph.Block {
        const slot = slots[slot_index];
        return .{
            .name = slot.name,
            .base = slot.address,
            .size = slot.size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn covers(self: *const Unit, address: u32) bool {
        _ = self;
        return address == addr.dcdcctl or address == addr.vccsel or address == addr.lvocr;
    }

    fn writeDcdc(self: *Unit, byte: u8) void {
        const was_dcdc = self.mode() == .dcdc;
        self.dcdcctl = byte & dcdc.writable;
        const now_dcdc = self.mode() == .dcdc;
        if (was_dcdc != now_dcdc) self.mode_switches +%= 1;
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const vreg = @This();
const TestBus = chip_root.periph.registry.Bus;

test "VREG drops writes while PRC1 is locked and applies ra8_hal DCDC sequence when unlocked" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var protection = prcr.Prcr.init();
    var unit = vreg.Unit.init(&protection);
    try bus.add(protection.block());
    for (0..slots.len) |i| {
        try bus.add(unit.block(i));
    }

    try std.testing.expectEqual(@as(u32, 0), bus.read(addr.dcdcctl, 1));
    try std.testing.expectEqual(@as(u32, 0), bus.read(addr.vccsel, 1));
    try std.testing.expectEqual(@as(u32, lvocr_reset), bus.read(addr.lvocr, 1));

    bus.write(addr.dcdcctl, 1, 0x53);
    bus.write(addr.vccsel, 1, 0x02);
    bus.write(addr.lvocr, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 3), unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), bus.read(addr.dcdcctl, 1));
    try std.testing.expectEqual(@as(u32, lvocr_reset), bus.read(addr.lvocr, 1));

    bus.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.lpm));
    bus.write(addr.lvocr, 1, 0x00);
    bus.write(addr.vccsel, 1, 0x02);
    bus.write(addr.dcdcctl, 1, 0x10);
    bus.write(addr.dcdcctl, 1, 0x11);
    bus.write(addr.dcdcctl, 1, 0x13);
    bus.write(addr.lvocr, 1, 0x01);

    try std.testing.expectEqual(@as(u32, 0x13), bus.read(addr.dcdcctl, 1));
    try std.testing.expectEqual(@as(u32, 0x02), bus.read(addr.vccsel, 1));
    try std.testing.expectEqual(@as(u32, 0x01), bus.read(addr.lvocr, 1));
    try std.testing.expectEqual(@as(u32, 0x0213), bus.read(addr.dcdcctl, 2));
    try std.testing.expectEqual(Mode.dcdc, unit.mode());
    try std.testing.expect(unit.dcdcReady());
    try std.testing.expectEqual(@as(u32, 1), unit.mode_switches);

    bus.write(addr.dcdcctl, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, dcdc.writable), bus.read(addr.dcdcctl, 1));
    try std.testing.expect(!unit.dcdcReady());
}
