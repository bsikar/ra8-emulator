//! Himax HX6538 (WE2) fixed bit-28 IDAU map (`trustzone_cfg.c`).
//!
//! Opposite to RA8: below `0x6000_0000`, bit 28 set selects Secure aliases
//! (`0x1...` Code/ITCM/BootROM, `0x3...` DTCM/SRAM/QSPI, `0x5...` Secure
//! peripherals), while bit 28 clear selects Non-secure/SAU-controllable
//! windows (`0x0...`, `0x2...`, `0x4...`). Regions `1` and `3` permit SAU
//! Non-secure callable veneers (`SG`), region `5` stays strictly Secure, and
//! `0xE000_0000..0xFFFF_FFFF` is exempt for system and debug space.
const std = @import("std");

const sau_attr = @import("../../../periph/sau/attribution.zig");

const chip_root = @import("../../../root.zig");

pub const alias_bit: u32 = 1 << 28;
pub const ext_base: u32 = 0x6000_0000;
pub const exempt_base: u32 = 0xE000_0000;

pub fn answer(address: u32) sau_attr.Idau {
    if (address >= exempt_base) return .{ .state = .non_secure, .exempt = true, .region = 7 };
    if (address >= ext_base) return .{ .state = .non_secure, .region = 6 };
    const region: u8 = @intCast(address >> 28);
    const state: sau_attr.State = switch (region) {
        1, 3 => .callable,
        5 => .secure,
        else => .non_secure,
    };
    return .{ .state = state, .region = region };
}

pub fn callbackFn(_: ?*const anyopaque, address: u32) sau_attr.Idau {
    return answer(address);
}

const hx_idau = @This();

const memmap = chip_root.core.memmap;

const sau = chip_root.periph.sau;

const test_sau_attr = chip_root.periph.sau.attribution;

test "HX6538 IDAU polarity treats bit-28 set as Secure/Callable and bit-28 clear as Non-secure" {
    try std.testing.expectEqual(test_sau_attr.State.non_secure, hx_idau.answer(0x0000_0000).state);
    try std.testing.expectEqual(test_sau_attr.State.callable, hx_idau.answer(0x1000_0000).state);
    try std.testing.expectEqual(test_sau_attr.State.non_secure, hx_idau.answer(0x2400_0000).state);
    try std.testing.expectEqual(test_sau_attr.State.callable, hx_idau.answer(0x3400_0000).state);
    try std.testing.expectEqual(test_sau_attr.State.non_secure, hx_idau.answer(0x4400_A000).state);
    try std.testing.expectEqual(test_sau_attr.State.secure, hx_idau.answer(0x5400_A000).state);
    try std.testing.expectEqual(test_sau_attr.State.non_secure, hx_idau.answer(0x6000_0000).state);
    const ppb = hx_idau.answer(0xE000_ED00);
    try std.testing.expect(ppb.exempt);
}

test "SAU combines with HX6538 IDAU to permit NSC in 0x1... and keep 0x5... strictly Secure" {
    var unit = sau.Sau.init();
    unit.setRegions(8);
    _ = unit.observe(memmap.sau.ctrl, sau.field.ctrl_enable);
    // Region 0: 0x0000_0000..0x0FFF_FFFF Non-secure
    _ = unit.observe(memmap.sau.rnr, 0);
    _ = unit.observe(memmap.sau.rbar, 0x0000_0000);
    _ = unit.observe(memmap.sau.rlar, 0x0FFF_FFE1);
    // Region 1: 0x1000_1000..0x1000_1FFF Secure, NSC
    _ = unit.observe(memmap.sau.rnr, 1);
    _ = unit.observe(memmap.sau.rbar, 0x1000_1000);
    _ = unit.observe(memmap.sau.rlar, 0x1000_1FE3);
    // Region 2: attempt to mark Secure MMIO 0x5400_0000..0x5400_FFFF NS in SAU (IDAU must keep Secure)
    _ = unit.observe(memmap.sau.rnr, 2);
    _ = unit.observe(memmap.sau.rbar, 0x5400_0000);
    _ = unit.observe(memmap.sau.rlar, 0x5400_FFE1);

    const ns_itcm = test_sau_attr.attribute(&unit, hx_idau.answer(0x0000_0100), 0x0000_0100);
    const nsc_itcm = test_sau_attr.attribute(&unit, hx_idau.answer(0x1000_1000), 0x1000_1000);
    const sec_itcm = test_sau_attr.attribute(&unit, hx_idau.answer(0x1000_2000), 0x1000_2000);
    const sec_mmio = test_sau_attr.attribute(&unit, hx_idau.answer(0x5400_A000), 0x5400_A000);
    try std.testing.expectEqual(test_sau_attr.State.non_secure, ns_itcm.state);
    try std.testing.expectEqual(test_sau_attr.State.callable, nsc_itcm.state);
    try std.testing.expectEqual(test_sau_attr.State.secure, sec_itcm.state);
    try std.testing.expectEqual(test_sau_attr.State.secure, sec_mmio.state);
}
