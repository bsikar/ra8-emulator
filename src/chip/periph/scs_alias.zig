//! The Non-secure alias of the System Control Space, and which bank of the
//! SCS registers an access lands on.
//!
//! A part with the Security Extension shows the SCS twice. The normal window
//! answers in the state of whoever is asking: Secure code sees the Secure
//! bank, Non-secure code the Non-secure one. The alias window, 0x0002_0000
//! higher, is how Secure code reaches the Non-secure bank of the same
//! register (the TrustZone set-up code programs VTOR_NS through it, for
//! example).
//!
//!   Armv8-M ARM DDI0553A.k
//!     B6.2 RBDNB   SCS 0xE000_E000..0xE000_EFFF, NS alias 0xE002_E000..EFFF,
//!                  SCB 0xE000_ED00..ED8F and its alias 0xE002_ED00..ED8F
//!     B6.3 RCFPK   the Secure view of the NS alias is the Non-secure view
//!                  of the normal address, unless a register says otherwise
//!     D1.2         every aliased register's Attributes line: "The location
//!                  0xE002_Exxx is RES0 to software executing in Non-secure
//!                  state and the debugger" (read on VTOR p1195, CPUID p890,
//!                  HFSR p1021, SHCSR p1138, CPACR p885, ICSR p1025, AIRCR
//!                  p862)
//!
//! So Non-secure code on the alias window reads zero and its writes go
//! nowhere: the answer is `res0`, not a register.
const std = @import("std");

const chip_root = @import("../root.zig");

/// Which bank of a banked SCS register an access reads or writes.
pub const View = enum { secure, non_secure };

/// A closed address range.
pub const Span = struct {
    first: u32,
    last: u32,

    pub fn covers(self: Span, address: u32) bool {
        return address >= self.first and address <= self.last;
    }
};

/// The normal SCS window and the System Control Block inside it.
pub const scs = Span{ .first = 0xE000_E000, .last = 0xE000_EFFF };
pub const scb = Span{ .first = 0xE000_ED00, .last = 0xE000_ED8F };

/// NVIC_ITNS0..15, RAZ/WI to Non-secure state (DDI0553A.k D1.2 NVIC_ITNSn
/// Attributes, RA8EMU-144). The Non-secure view of it, whichever window
/// reaches that view, is RES0 rather than a register.
pub const itns = Span{ .first = 0xE000_E380, .last = 0xE000_E3BF };

/// How far the alias sits above the normal window.
pub const offset: u32 = 0x0002_0000;

/// The alias windows, derived so they can never drift from the normal ones.
pub const scs_ns = Span{ .first = scs.first + offset, .last = scs.last + offset };
pub const scb_ns = Span{ .first = scb.first + offset, .last = scb.last + offset };

/// Where an access goes: the register's address in the normal window, and
/// the bank it uses.
pub const Target = struct {
    address: u32,
    view: View,
};

pub const Route = union(enum) {
    /// Not an SCS address at all.
    outside,
    /// An SCS register, in the bank given.
    register: Target,
    /// Non-secure code on the alias window: reads as zero, writes ignored.
    /// Carries the normal-window address the alias would have named.
    res0: u32,
};

/// Route one access from code running in the state `secure` says.
pub fn route(address: u32, secure: bool) Route {
    if (scs.covers(address)) {
        return viewed(.{
            .address = address,
            .view = if (secure) .secure else .non_secure,
        });
    }
    if (scs_ns.covers(address)) {
        if (!secure) return .{ .res0 = address - offset };
        return viewed(.{ .address = address - offset, .view = .non_secure });
    }
    return .outside;
}

/// A register access, unless its view has no register behind it.
fn viewed(target: Target) Route {
    if (target.view == .non_secure and itns.covers(target.address)) return .{ .res0 = target.address };
    return .{ .register = target };
}

/// True when `address` is an SCB register through either window.
fn isScb(address: u32) bool {
    return scb.covers(address) or scb_ns.covers(address);
}

const alias = @This();

const vtor: u32 = 0xE000_ED08;

const vtor_ns: u32 = 0xE002_ED08;

fn test_target(address: u32, secure: bool) alias.Target {
    return switch (alias.route(address, secure)) {
        .register => |t| t,
        else => unreachable,
    };
}

test "the alias windows sit 0x20000 above the normal ones" {
    try std.testing.expectEqual(@as(u32, 0xE002_E000), alias.scs_ns.first);
    try std.testing.expectEqual(@as(u32, 0xE002_EFFF), alias.scs_ns.last);
    try std.testing.expectEqual(@as(u32, 0xE002_ED00), alias.scb_ns.first);
    try std.testing.expectEqual(@as(u32, 0xE002_ED8F), alias.scb_ns.last);
}

test "the normal window answers in the state of the caller" {
    try std.testing.expectEqual(alias.View.secure, test_target(vtor, true).view);
    try std.testing.expectEqual(alias.View.non_secure, test_target(vtor, false).view);
    try std.testing.expectEqual(vtor, test_target(vtor, false).address);
}

test "Secure code reaches the Non-secure bank through the alias" {
    const t = test_target(vtor_ns, true);
    try std.testing.expectEqual(vtor, t.address);
    try std.testing.expectEqual(alias.View.non_secure, t.view);
}

test "Non-secure code on the alias window gets RES0" {
    const r = alias.route(vtor_ns, false);
    try std.testing.expectEqual(vtor, r.res0);
    try std.testing.expect(alias.route(0xE002_E000, false) == .res0);
}

test "the window edges are inclusive and nothing past them routes" {
    try std.testing.expectEqual(@as(u32, 0xE000_E000), test_target(0xE002_E000, true).address);
    try std.testing.expectEqual(@as(u32, 0xE000_EFFF), test_target(0xE002_EFFF, true).address);
    try std.testing.expect(alias.route(0xE002_DFFF, true) == .outside);
    try std.testing.expect(alias.route(0xE002_F000, true) == .outside);
    try std.testing.expect(alias.route(0xE000_DFFF, false) == .outside);
}

test "isScb takes either window and nothing beside them" {
    try std.testing.expect(alias.isScb(vtor));
    try std.testing.expect(alias.isScb(vtor_ns));
    try std.testing.expect(!alias.isScb(0xE000_ED90));
    try std.testing.expect(!alias.isScb(0xE002_ECFF));
}

const itns0: u32 = 0xE000_E380;

const itns15: u32 = 0xE000_E3BC;

test "Non-secure code reads NVIC_ITNS as RES0 on the normal window" {
    try std.testing.expectEqual(itns0, alias.route(itns0, false).res0);
    try std.testing.expectEqual(itns15, alias.route(itns15, false).res0);
    try std.testing.expectEqual(itns15 + 3, alias.route(itns15 + 3, false).res0);
}

test "Secure code reaches NVIC_ITNS itself on the normal window" {
    const t = test_target(itns0, true);
    try std.testing.expectEqual(itns0, t.address);
    try std.testing.expectEqual(alias.View.secure, t.view);
}

test "the Non-secure view of NVIC_ITNS through the alias is RES0 for Secure code too" {
    try std.testing.expectEqual(itns0, alias.route(itns0 + alias.offset, true).res0);
    try std.testing.expectEqual(itns0, alias.route(itns0 + alias.offset, false).res0);
}

test "the words either side of NVIC_ITNS stay registers for Non-secure code" {
    try std.testing.expectEqual(alias.View.non_secure, test_target(itns0 - 4, false).view);
    try std.testing.expectEqual(alias.View.non_secure, test_target(itns15 + 4, false).view);
}

test "the ITNS span is the one src/chip/periph/itns.zig names" {
    try std.testing.expectEqual(chip_root.periph.nvic.itns.base, alias.itns.first);
    try std.testing.expectEqual(chip_root.periph.nvic.itns.last + 3, alias.itns.last);
}
