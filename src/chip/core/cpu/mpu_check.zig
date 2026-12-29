//! The Zig core's MPU check on an instruction's own data accesses
//! (RA8EMU-369).
//!
//! The core arms the check around one instruction's execution, so the
//! exception entry after it is not checked; the fetch before it is checked
//! on its own through refusesFetch (RA8EMU-368). The board bus asks it about every load and store while it
//! is armed, and a refused access is turned away before it reaches memory:
//! the faulting store never lands.
//!
//! The rules, read from the region table:
//!   - the highest-numbered enabled region covering the address decides,
//!     through Region.refuses (privilege first, then read-only for a store);
//!   - an address no region covers falls to the background
//!     (src/chip/periph/mpu/background.zig: refused to unprivileged code, and
//!     to privileged code unless PRIVDEFENA);
//!   - a disabled MPU refuses nothing.
//! Two more architecture rules are kept here
//! (Armv8-M ARM DDI0553A.k B10.1): the PPB, 0xE000_0000..0xE00F_FFFF, is
//! never checked by the MPU, and while the core runs at a negative priority
//! (HardFault, NMI, or FAULTMASK set) the MPU is off unless CTRL.HFNMIENA.
//!
//! A multi-byte access is checked across every 32-byte granule it spans.

const std = @import("std");

const background = @import("../../periph/mpu/background.zig");
const banked = @import("../banked.zig");
const mpu = @import("../../periph/mpu/mpu.zig");
const mpu_fault = @import("../../periph/mpu/fault.zig");

const chip_root = @import("../../root.zig");

/// The Private Peripheral Bus, which the MPU never checks.
pub const ppb = struct {
    pub const first: u32 = 0xE000_0000;
    pub const last: u32 = 0xE00F_FFFF;
};

pub const Check = struct {
    unit: *const mpu.Mpu,
    /// The Non-secure MPU and the core's Security state (RA8EMU-446): while
    /// the core is Non-secure, its accesses are judged by this unit instead.
    unit_ns: ?*const mpu.Mpu = null,
    state: ?*const banked.State = null,
    /// Optional security-state override for lazy FP preservation (FPCCR.S).
    override_state: ?banked.State = null,
    /// True only while an instruction's own accesses are being made.
    armed: bool = false,
    privileged: bool = true,
    /// The first address refused since the check was armed.
    refused: ?u32 = null,

    /// Arm for one instruction. `boosted` is a negative execution priority.
    pub fn arm(self: *Check, privileged: bool, boosted: bool) void {
        self.privileged = privileged;
        self.refused = null;
        const unit = self.active();
        self.armed = unit.on() and (!boosted or unit.ctrl & mpu.field.ctrl_hfnmiena != 0);
    }

    /// Arm against a specific security state's MPU (used by PreserveFPState).
    pub fn armForState(self: *Check, privileged: bool, boosted: bool, state: banked.State) void {
        self.override_state = state;
        self.arm(privileged, boosted);
    }

    pub fn disarm(self: *Check) void {
        self.armed = false;
    }

    /// Whether one access may go ahead. A refusal is remembered for `take`.
    pub fn allows(self: *Check, address: u32, kind: mpu_fault.Kind) bool {
        if (!self.armed or !refuses(self.active(), address, kind, self.privileged)) return true;
        if (self.refused == null) self.refused = address;
        return false;
    }

    /// Whether a multi-byte access `[address, address + len)` may go ahead,
    /// checking every 32-byte granule boundary spanned plus the final byte.
    pub fn allowsSpan(self: *Check, address: u32, len: usize, kind: mpu_fault.Kind) bool {
        if (!self.armed or len == 0) return true;
        const unit = self.active();
        if (refuses(unit, address, kind, self.privileged)) {
            if (self.refused == null) self.refused = address;
            return false;
        }
        const rem_in_granule: usize = 32 - @as(usize, address & 31);
        if (len <= rem_in_granule) return true;
        const last_off: u32 = @intCast(@min(len - 1, std.math.maxInt(u32)));
        var offset: u32 = if (last_off > 32) 32 else last_off;
        while (true) {
            const at = address +% offset;
            if (refuses(unit, at, kind, self.privileged)) {
                if (self.refused == null) self.refused = at;
                return false;
            }
            if (offset == last_off) return true;
            offset = if (last_off - offset > 32) offset + 32 else last_off;
        }
    }

    /// Whether the MPU refuses fetching the instruction at `address`
    /// (RA8EMU-368). The fetch is checked on its own, outside the armed
    /// window, with the same negative-priority rule.
    pub fn refusesFetch(self: *const Check, address: u32, privileged: bool, boosted: bool) bool {
        const unit = self.active();
        if (boosted and unit.ctrl & mpu.field.ctrl_hfnmiena == 0) return false;
        return refuses(unit, address, .fetch, privileged);
    }

    /// Check the rest of this instruction's accesses as unprivileged, as
    /// LDRT/STRT ask (RA8EMU-370). Returns the privilege to put back.
    pub fn lower(self: *Check) bool {
        defer self.privileged = false;
        return self.privileged;
    }

    /// Whether the MPU of the core's active Security state is enabled.
    pub fn activeOn(self: *const Check) bool {
        return self.active().on();
    }

    /// The MPU bank belonging to `state`, falling back to `unit` when single-bank.
    pub fn unitFor(self: *const Check, state: banked.State) *const mpu.Mpu {
        return if (state == .non_secure) self.unit_ns orelse self.unit else self.unit;
    }

    /// The MPU of the core's current Security state (or `override_state`).
    fn active(self: *const Check) *const mpu.Mpu {
        const current = self.override_state orelse if (self.state) |s| s.* else return self.unit;
        return self.unitFor(current);
    }

    /// The refused address, if any, cleared as it is read.
    pub fn take(self: *Check) ?u32 {
        defer self.refused = null;
        return self.refused;
    }
};

/// Whether the MPU in `unit` refuses one access. The PPB is never refused.
pub fn refuses(unit: *const mpu.Mpu, address: u32, kind: mpu_fault.Kind, privileged: bool) bool {
    if (address >= ppb.first and address <= ppb.last) return false;
    if (!unit.on()) return false;
    if (unit.regionFor(address)) |region| return region.refuses(kind, privileged) != .allowed;
    return background.refuses(unit, privileged);
}

const test_mpu = chip_root.periph.mpu;

const mpu_check = @This();

const ram_rw: [2]u32 = .{ 0x2000_0000, 0x2000_03FF };

const ram_ro: [2]u32 = .{ 0x2000_0200, 0x2000_023F };

/// Region 0 read-write for everyone over 1 KiB of RAM, region 1 a
/// read-only, privileged-only window inside it.
fn unitOf(ctrl: u32) test_mpu.Mpu {
    var unit = test_mpu.Mpu{};
    unit.table[0] = test_mpu.Region.fromPair(
        ram_rw[0] | test_mpu.field.rbar_ap_unprivileged,
        (ram_rw[1] & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.table[1] = test_mpu.Region.fromPair(
        ram_ro[0] | test_mpu.field.rbar_ap_ro,
        (ram_ro[1] & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.ctrl = ctrl;
    return unit;
}

const test_on = test_mpu.field.ctrl_enable;

const privdef = test_mpu.field.ctrl_enable | test_mpu.field.ctrl_privdefena;

test "a disabled MPU refuses nothing" {
    const unit = unitOf(0);
    try std.testing.expect(!mpu_check.refuses(&unit, ram_ro[0], .store, false));
    try std.testing.expect(!mpu_check.refuses(&unit, 0x6000_0000, .load, false));
}

test "the highest-numbered region decides: a store to the read-only window is refused" {
    const unit = unitOf(test_on);
    try std.testing.expect(mpu_check.refuses(&unit, ram_ro[0], .store, true));
    try std.testing.expect(!mpu_check.refuses(&unit, ram_ro[0], .load, true));
    try std.testing.expect(!mpu_check.refuses(&unit, ram_ro[0] - 4, .store, true));
}

test "unprivileged code is refused a privileged-only region even to read" {
    const unit = unitOf(test_on);
    try std.testing.expect(mpu_check.refuses(&unit, ram_ro[0], .load, false));
    try std.testing.expect(!mpu_check.refuses(&unit, ram_rw[0], .store, false));
}

test "the background refuses unprivileged code, and privileged code unless PRIVDEFENA" {
    const plain = unitOf(test_on);
    try std.testing.expect(mpu_check.refuses(&plain, 0x6000_0000, .load, true));
    try std.testing.expect(mpu_check.refuses(&plain, 0x6000_0000, .load, false));
    const default = unitOf(privdef);
    try std.testing.expect(!mpu_check.refuses(&default, 0x6000_0000, .load, true));
    try std.testing.expect(mpu_check.refuses(&default, 0x6000_0000, .load, false));
}

test "the PPB is never checked" {
    const unit = unitOf(test_on);
    try std.testing.expect(!mpu_check.refuses(&unit, mpu_check.ppb.first, .store, false));
    try std.testing.expect(!mpu_check.refuses(&unit, 0xE000_ED28, .load, false));
    try std.testing.expect(!mpu_check.refuses(&unit, mpu_check.ppb.last, .load, false));
    try std.testing.expect(mpu_check.refuses(&unit, mpu_check.ppb.last + 1, .load, false));
}

test "an unarmed check allows everything" {
    const unit = unitOf(test_on);
    var check: mpu_check.Check = .{ .unit = &unit };
    try std.testing.expect(check.allows(ram_ro[0], .store));
    try std.testing.expectEqual(@as(?u32, null), check.take());
}

test "an armed check remembers the first refused address and clears it on take" {
    const unit = unitOf(test_on);
    var check: mpu_check.Check = .{ .unit = &unit };
    check.arm(true, false);
    try std.testing.expect(!check.allows(ram_ro[0] + 8, .store));
    try std.testing.expect(!check.allows(ram_ro[0], .store));
    try std.testing.expectEqual(@as(?u32, ram_ro[0] + 8), check.take());
    try std.testing.expectEqual(@as(?u32, null), check.take());
    check.disarm();
    try std.testing.expect(check.allows(ram_ro[0], .store));
}

test "at a negative priority the MPU is off unless HFNMIENA" {
    const plain = unitOf(test_on);
    var check: mpu_check.Check = .{ .unit = &plain };
    check.arm(true, true);
    try std.testing.expect(check.allows(ram_ro[0], .store));
    const hfnmi = unitOf(test_on | test_mpu.field.ctrl_hfnmiena);
    var kept: mpu_check.Check = .{ .unit = &hfnmi };
    kept.arm(true, true);
    try std.testing.expect(!kept.allows(ram_ro[0], .store));
}

test "arming takes the privilege it is given" {
    const unit = unitOf(test_on);
    var check: mpu_check.Check = .{ .unit = &unit };
    check.arm(false, false);
    try std.testing.expect(!check.allows(ram_ro[0], .load));
    check.arm(true, false);
    try std.testing.expect(check.allows(ram_ro[0], .load));
}

test "a fetch is refused by execute-never, privilege, and the background" {
    var unit = unitOf(test_on);
    unit.table[1] = test_mpu.Region.fromPair(
        ram_ro[0] | test_mpu.field.rbar_xn | test_mpu.field.rbar_ap_unprivileged,
        (ram_ro[1] & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    const check: mpu_check.Check = .{ .unit = &unit };
    try std.testing.expect(check.refusesFetch(ram_ro[0], true, false));
    try std.testing.expect(!check.refusesFetch(ram_rw[0], false, false));
    try std.testing.expect(check.refusesFetch(0x6000_0000, true, false));
}

test "a fetch at negative priority is not checked unless HFNMIENA" {
    var unit = unitOf(test_on);
    unit.table[1] = test_mpu.Region.fromPair(
        ram_ro[0] | test_mpu.field.rbar_xn,
        (ram_ro[1] & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    const check: mpu_check.Check = .{ .unit = &unit };
    try std.testing.expect(!check.refusesFetch(ram_ro[0], true, true));
    unit.ctrl |= test_mpu.field.ctrl_hfnmiena;
    try std.testing.expect(check.refusesFetch(ram_ro[0], true, true));
}

test "lower checks the rest of the instruction as unprivileged and hands back the old privilege" {
    const unit = unitOf(test_on);
    var check: mpu_check.Check = .{ .unit = &unit };
    check.arm(true, false);
    try std.testing.expect(check.allows(ram_ro[0], .load));
    try std.testing.expect(check.lower());
    try std.testing.expect(!check.allows(ram_ro[0], .load));
    check.privileged = true;
    try std.testing.expect(check.allows(ram_ro[0], .load));
}

test "the Non-secure MPU judges accesses made in Non-secure state" {
    const secure_unit = unitOf(test_on);
    var ns_unit = test_mpu.Mpu{};
    ns_unit.ctrl = test_on;
    var state: chip_root.core.banked.State = .secure;
    var check: mpu_check.Check = .{ .unit = &secure_unit, .unit_ns = &ns_unit, .state = &state };
    check.arm(true, false);
    try std.testing.expect(!check.allows(ram_ro[0], .store));
    try std.testing.expect(check.allows(ram_rw[0], .store));
    state = .non_secure;
    check.arm(true, false);
    try std.testing.expect(!check.allows(0x2000_0000, .load));
    try std.testing.expect(check.refusesFetch(0x2000_0000, false, false));
    state = .secure;
    try std.testing.expect(!check.refusesFetch(0x2000_0000, false, false));
}

test "with no Non-secure MPU wired, Non-secure state keeps the one unit" {
    const unit = unitOf(test_on);
    const state: chip_root.core.banked.State = .non_secure;
    var check: mpu_check.Check = .{ .unit = &unit, .state = &state };
    check.arm(true, false);
    try std.testing.expect(!check.allows(ram_ro[0], .store));
    try std.testing.expect(check.allows(ram_rw[0], .store));
}

test "a disabled Non-secure MPU leaves Non-secure accesses unchecked" {
    const secure_unit = unitOf(test_on);
    const ns_unit = test_mpu.Mpu{};
    const state: chip_root.core.banked.State = .non_secure;
    var check: mpu_check.Check = .{ .unit = &secure_unit, .unit_ns = &ns_unit, .state = &state };
    check.arm(false, false);
    try std.testing.expect(!check.armed);
    try std.testing.expect(check.allows(ram_ro[0], .store));
}

test "allowsSpan refuses multi-byte accesses crossing into a read-only or background region" {
    const unit = unitOf(test_on);
    var check: mpu_check.Check = .{ .unit = &unit };
    check.arm(true, false);
    // 4-byte store starting 2 bytes before ram_ro crosses into the read-only window.
    try std.testing.expect(!check.allowsSpan(ram_ro[0] - 2, 4, .store));
    try std.testing.expectEqual(@as(?u32, ram_ro[0] + 1), check.take());
    // 4-byte load straddling past the end of ram_rw hits the background region.
    try std.testing.expect(!check.allowsSpan(ram_rw[1] - 1, 4, .load));
    try std.testing.expectEqual(@as(?u32, ram_rw[1] + 2), check.take());
    // Contained 4-byte store inside ram_rw stays allowed.
    try std.testing.expect(check.allowsSpan(ram_ro[0] - 4, 4, .store));
    // Single-granule refused store records the start address.
    try std.testing.expect(!check.allowsSpan(ram_ro[0], 4, .store));
    try std.testing.expectEqual(@as(?u32, ram_ro[0]), check.take());
}

test "refusesFetch honors Armv8.1-M RLAR.PXN for privileged code only" {
    var unit = unitOf(test_on);
    unit.table[1] = test_mpu.Region.fromPair(
        ram_ro[0] | test_mpu.field.rbar_ap_unprivileged,
        (ram_ro[1] & test_mpu.field.address) | test_mpu.field.rlar_pxn | test_mpu.field.rlar_enable,
    );
    const check: mpu_check.Check = .{ .unit = &unit };
    try std.testing.expect(check.refusesFetch(ram_ro[0], true, false));
    try std.testing.expect(!check.refusesFetch(ram_ro[0], false, false));
}
