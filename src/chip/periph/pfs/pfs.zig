//! The Pin Function Select array, and the write protect standing in front of
//! it.
//!
//! (PFS at 0x4040_0800, R_PMISC at 0x4040_0D00, HUM Ch 20.) Every pin has its
//! own 32-bit PmnPFS holding direction, output level, pull-up, drive strength,
//! IRQ and analog enables, and the peripheral function routed to it. Pins are
//! addressed flat, (port * 16) + pin, four bytes each, fifteen ports of
//! sixteen.
//!
//! WHAT THIS BLOCK IS FOR is not the fields, which nothing here reads yet: it
//! is the gate. A PmnPFS write only lands while PWPRS.PFSWE stands, and
//! skipping the unlock does not fault and does not report. The write silently
//! goes nowhere and the driver carries on believing the pin is routed, which
//! is the single worst way for a pin bring-up bug to present. See
//! `protect.zig` for the two-step sequence and for why the Secure path is
//! the one that gates.
//!
//! Before this block existed the whole window fell to the bus catch-all, which
//! stores whatever it is handed and reads it back, so every pin write landed
//! whether or not the firmware had unlocked.
//!
//! THE ONE ORDERING RULE PmnPFS HAS lives in `route.zig`: a pin is meant
//! to be returned to GPIO mode before a new peripheral function is programmed
//! onto it, and a store that moves a routed pin straight to a different
//! function leaves the pad driving the old one while the new select decodes.
//! That store is taken here exactly as the part takes it, and counted, because
//! the glitch is invisible from the firmware side.
//!
//! THE REST OF PMISC IS A SHADOW and deliberately so. PFENET and PMSAR are in
//! the same window, nothing in the corpus touches either, and PMSAR in
//! particular would change which of the two write-protect paths owns a port.
//! Modelling it on no evidence would be guessing at the thing the gate turns
//! on, so it stores and reads back and nothing more.
const std = @import("std");

pub const capabilities = @import("capabilities.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
pub const protect = @import("protect.zig");
pub const route = @import("route.zig");

pub const win_base: u32 = 0x4040_0800;
pub const win_span: u32 = 0x580;

pub const limits = struct {
    pub const port_count: u32 = 15;
    const pin_count: u32 = 16;
    const entry_count: u32 = port_count * pin_count;
};

pub const region = struct {
    /// The PmnPFS array runs from the base to here.
    const pfs_end: u32 = limits.entry_count * 4;
    /// R_PMISC, offset inside this window.
    const pmisc: u32 = 0x4040_0D00 - win_base;
    const pmisc_words: u32 = 32;
};

/// The pin array, the gate, and what the run should say about both.
pub const Pfs = struct {
    entries: [limits.entry_count]u32 = @splat(0),
    misc: [region.pmisc_words]u32 = @splat(0),
    guard: protect.Protect = .{},
    ordering: route.Route = .{},
    /// Pin writes that landed, so a refusal count has something to sit beside.
    programmed: u32 = 0,
    /// Stores whose written PDR bit the physical pad cannot support.
    direction_refused: u32 = 0,

    pub fn init() Pfs {
        return .{};
    }

    /// Non-zero `PmnPFS` reset values on RA8E1 (`R01UH1129EJ0110` section 19.2.5 Note 1 p. 509).
    pub fn resetRa8e1(self: *Pfs) void {
        const resets = [_]struct { port: u32, pin: u32, value: u32 }{
            .{ .port = 2, .pin = 1, .value = 0x0000_0010 },
            .{ .port = 2, .pin = 8, .value = 0x0001_0010 },
            .{ .port = 2, .pin = 9, .value = 0x0001_0400 },
            .{ .port = 2, .pin = 10, .value = 0x0001_0410 },
            .{ .port = 2, .pin = 11, .value = 0x0001_0010 },
            .{ .port = 8, .pin = 14, .value = 0x1301_0000 },
            .{ .port = 8, .pin = 15, .value = 0x1301_0000 },
        };
        for (resets) |entry| {
            self.entries[indexOf(entry.port, entry.pin)] = entry.value;
        }
    }

    pub fn quiet(self: *const Pfs) bool {
        return self.programmed == 0 and self.direction_refused == 0 and self.guard.quiet() and self.ordering.quiet();
    }

    /// The flat index a pin sits at, the firmware's own (port * 16) + pin.
    pub fn indexOf(port: u32, at: u32) u32 {
        return port * limits.pin_count + at;
    }

    /// The address of one PmnPFS, for tests and for anything that would
    /// otherwise do the arithmetic itself.
    pub fn pinAddress(port: u32, at: u32) u32 {
        return win_base + indexOf(port, at) * 4;
    }

    pub fn pin(self: *const Pfs, port: u32, at: u32) u32 {
        if (port >= limits.port_count or at >= limits.pin_count) return 0;
        return self.entries[indexOf(port, at)];
    }

    pub fn read(self: *Pfs, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset < region.pfs_end) {
            return lanes.part(self.entries[offset / 4], lanes.lane(offset), width);
        }
        if (offset >= region.pmisc) {
            const inside = offset - region.pmisc;
            if (inside == protect.off.pwpr or inside == protect.off.pwprs) {
                return self.guard.read(inside);
            }
            const index = inside / 4;
            if (index < region.pmisc_words) {
                return lanes.part(self.misc[index], lanes.lane(offset), width);
            }
        }
        return 0;
    }

    pub fn write(self: *Pfs, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset < region.pfs_end) {
            if (!self.guard.allows()) {
                self.guard.refuse();
                return;
            }
            const index = offset / 4;
            const standing = self.entries[index];
            const requested = lanes.merge(standing, lanes.lane(offset), width, value);
            const pad = capabilities.get(index / limits.pin_count, index % limits.pin_count);
            const written = lanes.merge(0, lanes.lane(offset), width, 0xFFFF_FFFF);
            const output = requested & capabilities.field.pdr != 0;
            if (written & capabilities.field.pdr != 0 and pad.direction(output) != output) self.direction_refused +%= 1;
            const merged = pad.sanitize(requested);
            self.ordering.observe(standing, merged);
            self.entries[index] = merged;
            self.programmed +%= 1;
            return;
        }
        if (offset >= region.pmisc) {
            const inside = offset - region.pmisc;
            if (inside == protect.off.pwpr or inside == protect.off.pwprs) {
                self.guard.write(inside, @truncate(value));
                return;
            }
            const index = inside / 4;
            if (index < region.pmisc_words) {
                self.misc[index] = lanes.merge(self.misc[index], lanes.lane(offset), width, value);
            }
        }
    }

    pub fn block(self: *Pfs) periph.Block {
        return .{
            .name = "PFS/PMISC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// RA8E1 `PORT0..9` pin function registers plus `PMISC` (`0x4040_0D00..0x4040_0D7F`),
    /// leaving unimplemented `PORT10..14` unmapped.
    pub fn blocksRa8e1(self: *Pfs) [2]periph.Block {
        return .{
            .{
                .name = "PFS0..9",
                .base = win_base,
                .size = 10 * limits.pin_count * 4,
                .context = self,
                .readFn = readThunk,
                .writeFn = writeThunk,
            },
            .{
                .name = "PMISC",
                .base = win_base + region.pmisc,
                .size = region.pmisc_words * 4,
                .context = self,
                .readFn = readThunk,
                .writeFn = writeThunk,
            },
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Pfs = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Pfs = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const pfs = @This();

const test_pwpr = pfs.win_base + pfs.region.pmisc + protect.off.pwpr;

const test_pwprs = pfs.win_base + pfs.region.pmisc + protect.off.pwprs;

fn unlock(unit: *pfs.Pfs) void {
    unit.write(test_pwpr, 1, 0);
    unit.write(test_pwpr, 1, protect.field.pfswe);
    unit.write(test_pwprs, 1, 0);
    unit.write(test_pwprs, 1, protect.field.pfswe);
}

fn lock(unit: *pfs.Pfs) void {
    unit.write(test_pwpr, 1, 0);
    unit.write(test_pwpr, 1, protect.field.b0wi);
    unit.write(test_pwprs, 1, 0);
    unit.write(test_pwprs, 1, protect.field.b0wi);
}

test "a pin write without the unlock goes nowhere and is counted" {
    var unit = pfs.Pfs.init();
    unit.write(pfs.Pfs.pinAddress(6, 0), 4, 0x0001_0004);
    try std.testing.expectEqual(@as(u32, 0), unit.pin(6, 0));
    try std.testing.expectEqual(@as(u32, 1), unit.guard.refused);
    try std.testing.expectEqual(@as(u32, 0), unit.programmed);
}

test "the driver's own sequence lets a pin write land" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    unit.write(pfs.Pfs.pinAddress(6, 0), 4, 0x0001_0004);
    try std.testing.expectEqual(@as(u32, 0x0001_0004), unit.pin(6, 0));
    try std.testing.expectEqual(@as(u32, 1), unit.programmed);
    try std.testing.expectEqual(@as(u32, 0), unit.guard.refused);
}

test "re-locking closes the window behind the burst" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    unit.write(pfs.Pfs.pinAddress(3, 3), 4, 0x0000_0004);
    lock(&unit);
    unit.write(pfs.Pfs.pinAddress(3, 3), 4, 0x0000_0010);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), unit.pin(3, 3));
    try std.testing.expectEqual(@as(u32, 1), unit.guard.refused);
}

test "unlocking only the non-secure path is not enough" {
    var unit = pfs.Pfs.init();
    unit.write(test_pwpr, 1, 0);
    unit.write(test_pwpr, 1, protect.field.pfswe);
    unit.write(pfs.Pfs.pinAddress(10, 7), 4, 0x1000_0000);
    try std.testing.expectEqual(@as(u32, 0), unit.pin(10, 7));
    try std.testing.expectEqual(@as(u32, 1), unit.guard.refused);
}

test "a pin reads back what was programmed, cut to the access" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    const at = pfs.Pfs.pinAddress(0, 1);
    unit.write(at, 4, 0x0301_0004);
    try std.testing.expectEqual(@as(u32, 0x0301_0004), unit.read(at, 4));
    try std.testing.expectEqual(@as(u32, 0x04), unit.read(at, 1));
    try std.testing.expectEqual(@as(u32, 0x0301), unit.read(at + 2, 2));
}

test "a narrow store leaves the lanes it does not name alone" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    const at = pfs.Pfs.pinAddress(2, 5);
    unit.write(at, 4, 0xAABB_4CDD);
    unit.write(at + 1, 1, 0x11);
    try std.testing.expectEqual(@as(u32, 0xAABB_11DD), unit.pin(2, 5));
}

test "pins are addressed flat, port times sixteen plus pin" {
    try std.testing.expectEqual(@as(u32, 0), pfs.Pfs.indexOf(0, 0));
    try std.testing.expectEqual(@as(u32, 16), pfs.Pfs.indexOf(1, 0));
    try std.testing.expectEqual(@as(u32, 0x4040_0800 + 4), pfs.Pfs.pinAddress(0, 1));
    try std.testing.expectEqual(@as(u32, 0x4040_0800 + 0x100), pfs.Pfs.pinAddress(4, 0));
}

test "the reserved final port stays zero inside the register window" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    const at = pfs.Pfs.pinAddress(14, 15);
    try std.testing.expect(at - pfs.win_base < pfs.region.pfs_end);
    unit.write(at, 4, 0x0000_0002);
    try std.testing.expectEqual(@as(u32, 0), unit.pin(14, 15));
}

test "the rest of PMISC is a shadow that reads back" {
    var unit = pfs.Pfs.init();
    const pmsar = pfs.win_base + pfs.region.pmisc + 0x030;
    unit.write(pmsar, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), unit.read(pmsar, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.guard.refused);
}

test "the write protect registers read back their own state" {
    var unit = pfs.Pfs.init();
    try std.testing.expectEqual(@as(u32, protect.field.b0wi), unit.read(test_pwprs, 1));
    unlock(&unit);
    try std.testing.expectEqual(@as(u32, protect.field.pfswe), unit.read(test_pwprs, 1));
}

test "a run that never touched a pin says nothing" {
    var unit = pfs.Pfs.init();
    try std.testing.expect(unit.quiet());
    unlock(&unit);
    try std.testing.expect(unit.quiet());
}

test "PFS clears reserved IRQ and analog enables without refusing the store" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    const enables = pfs.capabilities.field.isel | pfs.capabilities.field.asel;
    unit.write(pfs.Pfs.pinAddress(2, 0), 4, enables | 0x10);
    try std.testing.expectEqual(@as(u32, 0x10), unit.pin(2, 0));
    unit.write(pfs.Pfs.pinAddress(1, 12), 4, enables | 4);
    try std.testing.expectEqual(pfs.capabilities.field.isel | 4, unit.pin(1, 12));
    unit.write(pfs.Pfs.pinAddress(0, 9), 4, enables);
    try std.testing.expectEqual(enables, unit.pin(0, 9));
    try std.testing.expectEqual(@as(u32, 3), unit.programmed);
    try std.testing.expectEqual(@as(u32, 0), unit.guard.refused);
}

test "byte and halfword PFS writes also mask reserved enables" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    const at = pfs.Pfs.pinAddress(2, 0);
    unit.write(at, 1, 0x10);
    unit.write(at + 1, 1, 0xC0);
    try std.testing.expectEqual(@as(u32, 0x10), unit.read(at, 4));
    unit.write(at, 2, 0xC010);
    try std.testing.expectEqual(@as(u32, 0x10), unit.read(at, 2));
    unit.write(pfs.Pfs.pinAddress(11, 8), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.pin(11, 8));
}

test "input-only pads refuse output direction through PFS" {
    var unit = pfs.Pfs.init();
    unlock(&unit);
    for ([_]u32{ 0, 14, 15 }) |pin| {
        unit.write(pfs.Pfs.pinAddress(2, pin), 4, 0x14);
        try std.testing.expectEqual(@as(u32, 0x10), unit.pin(2, pin));
    }
}

test "PFS direction refusals count written bits separately from protection" {
    var unit = pfs.Pfs.init();
    const at = pfs.Pfs.pinAddress(2, 0);
    unit.write(at, 1, 4);
    try std.testing.expectEqual(@as(u32, 1), unit.guard.refused);
    try std.testing.expectEqual(@as(u32, 0), unit.direction_refused);
    unlock(&unit);
    unit.write(at, 1, 0x14);
    unit.write(at, 2, 0x14);
    try std.testing.expectEqual(@as(u32, 2), unit.direction_refused);
    try std.testing.expectEqual(@as(u32, 0x10), unit.read(at, 2));
    unit.write(at + 2, 2, 0x0100);
    unit.write(at, 1, 0x10);
    try std.testing.expectEqual(@as(u32, 2), unit.direction_refused);
    // Normal input/output pads still accept both directions.
    unit.write(pfs.Pfs.pinAddress(2, 1), 1, 4);
    try std.testing.expectEqual(@as(u32, 4), unit.pin(2, 1));
    unit.write(pfs.Pfs.pinAddress(2, 1), 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.pin(2, 1));
    try std.testing.expectEqual(@as(u32, 2), unit.direction_refused);
}

test "pin lookup returns zero for out-of-range port or pin coordinates" {
    const unit = pfs.Pfs.init();
    try std.testing.expectEqual(@as(u32, 0), unit.pin(pfs.limits.port_count, 0));
    try std.testing.expectEqual(@as(u32, 0), unit.pin(0, 16));
}

test {
    _ = protect;
    _ = route;
}
