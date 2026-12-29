//! Software Standby (`ICU.WUPEN0/1`) and Deep Software Standby (`DPSIER`/`DPSIFR`)
//! wake-up source tables (HUM Ch 11 Tables 11.4-11.5; `ra8_hal/regs/lpm.zig`).
const std = @import("std");

const nmi = @import("../icu/nmi.zig");

/// One bit in `ICU.WUPEN0` (`reg = 0`) or `ICU.WUPEN1` (`reg = 1`).
pub const WupenSlot = struct {
    reg: u1,
    bit: u5,

    pub fn mask(self: WupenSlot) u32 {
        return @as(u32, 1) << self.bit;
    }
};

/// One bit in `DPSIER0..3` / `DPSIFR0..3`.
pub const DpsSlot = struct {
    index: u2,
    mask: u8,
};

/// Well-known RA8 ICU/ELC event numbers that map to standby wake enables.
pub const event_id = struct {
    pub const irq0: u16 = 0x001;
    pub const irq15: u16 = 0x010;
    pub const pvd1: u16 = 0x038;
    pub const pvd2: u16 = 0x039;
    pub const ulpt0_first: u16 = 0x080;
    pub const ulpt0_last: u16 = 0x082;
    pub const ulpt1_first: u16 = 0x083;
    pub const ulpt1_last: u16 = 0x085;
    pub const acmphs0: u16 = 0x08E;
    pub const usbfs_first: u16 = 0x09A;
    pub const usbfs_last: u16 = 0x09B;
    pub const rtc_alarm: u16 = 0x0BB;
    pub const rtc_periodic: u16 = 0x0BC;
    pub const pdm_first: u16 = 0x0BF;
    pub const pdm_last: u16 = 0x0C1;
    pub const usbhs: u16 = 0x2C3;
};

/// WUPEN0 bit masks (`ra8_hal/regs/lpm.zig`).
pub const wupen0 = struct {
    pub const iwdt: u32 = @as(u32, 1) << 16;
    pub const pvd1: u32 = @as(u32, 1) << 18;
    pub const pvd2: u32 = @as(u32, 1) << 19;
    pub const vbatt: u32 = @as(u32, 1) << 20;
    pub const rtcalm: u32 = @as(u32, 1) << 24;
    pub const rtcprd: u32 = @as(u32, 1) << 25;
    pub const usbhs: u32 = @as(u32, 1) << 26;
    pub const usbfs: u32 = @as(u32, 1) << 27;
};

/// WUPEN1 bit masks (`ra8_hal/regs/lpm.zig`).
pub const wupen1 = struct {
    pub const comphs0: u32 = @as(u32, 1) << 3;
    pub const ulpt0_shift: u5 = 8;
    pub const ulpt1_shift: u5 = 12;
    pub const pdm: u32 = @as(u32, 1) << 15;
};

/// DPSIER2 / DPSIFR2 bit masks (`ra8_hal/regs/lpm.zig`).
pub const dps2 = struct {
    pub const pvd1: u8 = 0x01;
    pub const pvd2: u8 = 0x02;
    pub const rtc_prd: u8 = 0x04;
    pub const rtc_alm: u8 = 0x08;
    pub const nmi_pin: u8 = 0x10;
};

/// DPSIER3 / DPSIFR3 bit masks (`ra8_hal/regs/lpm.zig`).
pub const dps3 = struct {
    pub const usbfs: u8 = 0x01;
    pub const usbhs: u8 = 0x02;
    pub const ulpt0: u8 = 0x04;
    pub const ulpt1: u8 = 0x08;
    pub const iwdt: u8 = 0x20;
};

/// Map an ICU/ELC event number to its Software Standby `WUPEN0/1` slot.
/// Returns null for events that cannot cancel Software Standby.
pub fn wupenSlot(event: u16) ?WupenSlot {
    if (event >= event_id.irq0 and event <= event_id.irq15) {
        return .{ .reg = 0, .bit = @intCast(event - event_id.irq0) };
    }
    if (event >= event_id.ulpt0_first and event <= event_id.ulpt0_last) {
        return .{ .reg = 1, .bit = wupen1.ulpt0_shift + @as(u5, @intCast(event - event_id.ulpt0_first)) };
    }
    if (event >= event_id.ulpt1_first and event <= event_id.ulpt1_last) {
        return .{ .reg = 1, .bit = wupen1.ulpt1_shift + @as(u5, @intCast(event - event_id.ulpt1_first)) };
    }
    if (event >= event_id.usbfs_first and event <= event_id.usbfs_last) {
        return .{ .reg = 0, .bit = 27 };
    }
    if (event >= event_id.pdm_first and event <= event_id.pdm_last) {
        return .{ .reg = 1, .bit = 15 };
    }
    return switch (event) {
        event_id.pvd1 => .{ .reg = 0, .bit = 18 },
        event_id.pvd2 => .{ .reg = 0, .bit = 19 },
        event_id.rtc_alarm => .{ .reg = 0, .bit = 24 },
        event_id.rtc_periodic => .{ .reg = 0, .bit = 25 },
        event_id.usbhs => .{ .reg = 0, .bit = 26 },
        event_id.acmphs0 => .{ .reg = 1, .bit = 3 },
        else => null,
    };
}

/// Whether `event` is permitted to cancel Software Standby under `WUPEN0/1`.
pub fn wupenAllowed(wake_regs: [2]u32, event: u16) bool {
    const slot = wupenSlot(event) orelse return false;
    return (wake_regs[slot.reg] & slot.mask()) != 0;
}

/// Subset of `nmi_mask` (`icu.nmi.bit.*`) permitted to cancel Software Standby.
pub fn wupenNmiAllowed(wake_regs: [2]u32, nmi_mask: u32) u32 {
    var out: u32 = nmi_mask & nmi.bit.nmi_pin;
    if ((nmi_mask & nmi.bit.iwdt) != 0 and (wake_regs[0] & wupen0.iwdt) != 0) out |= nmi.bit.iwdt;
    if ((nmi_mask & nmi.bit.pvd1) != 0 and (wake_regs[0] & wupen0.pvd1) != 0) out |= nmi.bit.pvd1;
    if ((nmi_mask & nmi.bit.pvd2) != 0 and (wake_regs[0] & wupen0.pvd2) != 0) out |= nmi.bit.pvd2;
    return out;
}

/// Map an ICU/ELC event number to its Deep Software Standby `DPSIER/DPSIFR` slot.
pub fn dpsSlot(event: u16) ?DpsSlot {
    if (event >= event_id.irq0 and event <= event_id.irq0 + 7) {
        return .{ .index = 0, .mask = @as(u8, 1) << @intCast(event - event_id.irq0) };
    }
    if (event >= event_id.irq0 + 8 and event <= event_id.irq15) {
        return .{ .index = 1, .mask = @as(u8, 1) << @intCast(event - (event_id.irq0 + 8)) };
    }
    if (event >= event_id.ulpt0_first and event <= event_id.ulpt0_last) {
        return .{ .index = 3, .mask = dps3.ulpt0 };
    }
    if (event >= event_id.ulpt1_first and event <= event_id.ulpt1_last) {
        return .{ .index = 3, .mask = dps3.ulpt1 };
    }
    if (event >= event_id.usbfs_first and event <= event_id.usbfs_last) {
        return .{ .index = 3, .mask = dps3.usbfs };
    }
    return switch (event) {
        event_id.pvd1 => .{ .index = 2, .mask = dps2.pvd1 },
        event_id.pvd2 => .{ .index = 2, .mask = dps2.pvd2 },
        event_id.rtc_periodic => .{ .index = 2, .mask = dps2.rtc_prd },
        event_id.rtc_alarm => .{ .index = 2, .mask = dps2.rtc_alm },
        event_id.usbhs => .{ .index = 3, .mask = dps3.usbhs },
        else => null,
    };
}

/// Map a single `icu.nmi.bit.*` flag to its Deep Software Standby `DPSIER/DPSIFR` slot.
pub fn dpsNmiSlot(nmi_bit: u32) ?DpsSlot {
    return switch (nmi_bit) {
        nmi.bit.pvd1 => .{ .index = 2, .mask = dps2.pvd1 },
        nmi.bit.pvd2 => .{ .index = 2, .mask = dps2.pvd2 },
        nmi.bit.nmi_pin => .{ .index = 2, .mask = dps2.nmi_pin },
        nmi.bit.iwdt => .{ .index = 3, .mask = dps3.iwdt },
        else => null,
    };
}

const wake = @This();

test "wupenSlot maps IRQ0..15, PVD1/2, RTC, ULPT, ACMPHS0, and USB events" {
    try std.testing.expect(wake.wupenAllowed(.{ 1 << 0, 0 }, wake.event_id.irq0));
    try std.testing.expect(!wake.wupenAllowed(.{ 1 << 0, 0 }, wake.event_id.irq0 + 1));
    try std.testing.expect(wake.wupenAllowed(.{ wake.wupen0.pvd1, 0 }, wake.event_id.pvd1));
    try std.testing.expect(wake.wupenAllowed(.{ wake.wupen0.rtcalm, 0 }, wake.event_id.rtc_alarm));
    try std.testing.expect(wake.wupenAllowed(.{ 0, wake.wupen1.comphs0 }, wake.event_id.acmphs0));
    try std.testing.expect(wake.wupenAllowed(.{ 0, @as(u32, 1) << 8 }, wake.event_id.ulpt0_first));
    try std.testing.expect(!wake.wupenAllowed(.{ 0xFFFF_FFFF, 0xFFFF_FFFF }, 0x050));
}

test "wupenNmiAllowed gates IWDT and PVD1/2 on WUPEN0 while passing NMI pin" {
    try std.testing.expectEqual(@as(u32, 0), wake.wupenNmiAllowed(.{ 0, 0 }, nmi.bit.iwdt | nmi.bit.pvd1));
    try std.testing.expectEqual(nmi.bit.nmi_pin, wake.wupenNmiAllowed(.{ 0, 0 }, nmi.bit.nmi_pin));
    try std.testing.expectEqual(
        nmi.bit.iwdt | nmi.bit.pvd2,
        wake.wupenNmiAllowed(.{ wake.wupen0.iwdt | wake.wupen0.pvd2, 0 }, nmi.bit.iwdt | nmi.bit.pvd1 | nmi.bit.pvd2),
    );
}

test "dpsSlot and dpsNmiSlot map Deep Standby cancel sources to DPSIER0..3" {
    try std.testing.expectEqual(wake.DpsSlot{ .index = 0, .mask = 1 << 3 }, wake.dpsSlot(wake.event_id.irq0 + 3).?);
    try std.testing.expectEqual(wake.DpsSlot{ .index = 1, .mask = 1 << 7 }, wake.dpsSlot(wake.event_id.irq15).?);
    try std.testing.expectEqual(wake.DpsSlot{ .index = 2, .mask = wake.dps2.rtc_alm }, wake.dpsSlot(wake.event_id.rtc_alarm).?);
    try std.testing.expectEqual(wake.DpsSlot{ .index = 3, .mask = wake.dps3.ulpt0 }, wake.dpsSlot(wake.event_id.ulpt0_first).?);
    try std.testing.expectEqual(wake.DpsSlot{ .index = 3, .mask = wake.dps3.iwdt }, wake.dpsNmiSlot(nmi.bit.iwdt).?);
    try std.testing.expectEqual(wake.DpsSlot{ .index = 2, .mask = wake.dps2.pvd1 }, wake.dpsNmiSlot(nmi.bit.pvd1).?);
    try std.testing.expectEqual(@as(?wake.DpsSlot, null), wake.dpsSlot(wake.event_id.acmphs0));
}
