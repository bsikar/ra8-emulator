//! Security attribution for one address: the SAU's answer combined with the
//! IDAU's, the way the Armv8-M SecurityCheck() pseudocode does it.
//!
//! This is the decision only. Enforcing it on fetches and data accesses, and
//! returning it from TT, needs the core to know which state it is in, and
//! that arrives with the banked state work (RA8EMU-41). Until then this is
//! what the enforcing hooks and the TT instructions will call.
//!
//! The rules, from SecurityCheck():
//!   * the debug and system ranges below are exempt and take the state of
//!     whatever is accessing them;
//!   * with SAU_CTRL.ENABLE clear, everything is Secure unless ALLNS is set;
//!   * with it set, an address in exactly one enabled region is Non-secure,
//!     or Non-secure callable when that region's NSC bit is set; an address
//!     in no region, or in more than one, is Secure;
//!   * the IDAU can only make an answer more secure, so the result is the
//!     more secure of the two.
//!
//! The RA8 IDAU map is not modelled here: its boundaries come from the
//! part's security attribution registers, and their addresses are not yet
//! verified against the manual. Callers pass the IDAU's answer in; with no
//! IDAU it is Non-secure, which leaves the SAU to decide.

const std = @import("std");

const sau = @import("sau.zig");

const chip_root = @import("../../root.zig");

/// Ordered so the more secure answer compares greater.
pub const State = enum(u2) {
    non_secure = 0,
    callable = 1,
    secure = 2,

    fn stricter(a: State, b: State) State {
        return if (@backingInt(a) >= @backingInt(b)) a else b;
    }
};

/// What the IDAU says about an address.
pub const Idau = struct {
    state: State = .non_secure,
    exempt: bool = false,
    region: ?u8 = null,
};

/// The attribution of one address.
pub const Attribution = struct {
    state: State,
    /// Exempt addresses take the accessing state; `state` is then
    /// meaningless and set to Secure so nothing reads it as permission.
    exempt: bool = false,
    /// The SAU region that decided it, when exactly one enabled region
    /// matched with the SAU on. TT reports this as SREGION with SRVALID.
    region: ?u8 = null,
    /// The IDAU region, for TT's IREGION and IRVALID.
    idau_region: ?u8 = null,
};

/// An inclusive span that SecurityCheck() exempts from attribution.
const Span = struct { first: u32, last: u32 };

/// ITM, DWT and FPB; the SCS; its Non-secure alias; TPIU and ETM; the ROM
/// table. Armv8-M ARM, SecurityCheck().
const exempt_spans = [_]Span{
    .{ .first = 0xE000_0000, .last = 0xE000_2FFF },
    .{ .first = 0xE000_E000, .last = 0xE000_EFFF },
    .{ .first = 0xE002_E000, .last = 0xE002_EFFF },
    .{ .first = 0xE004_0000, .last = 0xE004_1FFF },
    .{ .first = 0xE00F_F000, .last = 0xE00F_FFFF },
};

pub fn isExempt(address: u32) bool {
    for (exempt_spans) |span| {
        if (address >= span.first and address <= span.last) return true;
    }
    return false;
}

/// The SAU's answer alone.
fn fromSau(unit: *const sau.Sau, address: u32) Attribution {
    if (!unit.on()) {
        return .{ .state = if (unit.outsideIsNonSecure()) .non_secure else .secure };
    }
    var hit: ?u8 = null;
    const active = @min(unit.region_count, @as(u8, sau.geometry.max_regions));
    for (unit.table[0..active], 0..) |region, index| {
        if (!region.covers(address)) continue;
        if (hit != null) return .{ .state = .secure };
        hit = @intCast(index);
    }
    const found = hit orelse return .{ .state = .secure };
    const callable = unit.table[found].callable;
    return .{ .state = if (callable) .callable else .non_secure, .region = found };
}

/// The full answer for `address`: exemption first, then the stricter of
/// the SAU's and the IDAU's.
pub fn attribute(unit: *const sau.Sau, idau: Idau, address: u32) Attribution {
    if (isExempt(address) or idau.exempt) {
        return .{ .state = .secure, .exempt = true, .idau_region = idau.region };
    }
    var answer = fromSau(unit, address);
    answer.state = State.stricter(answer.state, idau.state);
    answer.idau_region = idau.region;
    return answer;
}

const test_sau = chip_root.periph.sau;

const mod = test_sau.attribution;

const enable: u32 = 1 << 0;

const allns: u32 = 1 << 1;

/// A SAU with region `index` spanning [base, limit] and the given NSC bit.
fn program(unit: *test_sau.Sau, index: usize, base: u32, limit: u32, nsc: bool) void {
    const rlar = (limit & 0xFFFF_FFE0) | (if (nsc) @as(u32, 2) else 0) | 1;
    unit.table[index] = test_sau.Region.fromPair(base, rlar);
}

test "a disabled SAU makes everything Secure" {
    const unit = test_sau.Sau{};
    const got = mod.fromSau(&unit, 0x2200_0000);
    try std.testing.expectEqual(mod.State.secure, got.state);
    try std.testing.expectEqual(@as(?u8, null), got.region);
}

test "a disabled SAU with ALLNS makes everything Non-secure" {
    const unit = test_sau.Sau{ .ctrl = allns };
    try std.testing.expectEqual(mod.State.non_secure, mod.fromSau(&unit, 0x2200_0000).state);
}

test "an address in one enabled region is Non-secure and names it" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 3, 0x2208_0000, 0x220F_FFFF, false);
    const got = mod.fromSau(&unit, 0x2208_1000);
    try std.testing.expectEqual(mod.State.non_secure, got.state);
    try std.testing.expectEqual(@as(?u8, 3), got.region);
}

test "a region with NSC set is Non-secure callable" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x0200_F000, 0x0200_FFFF, true);
    try std.testing.expectEqual(mod.State.callable, mod.fromSau(&unit, 0x0200_F020).state);
}

test "the region limit is inclusive to the last byte of its granule" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x2208_0000, 0x220F_FFE0, false);
    try std.testing.expectEqual(mod.State.non_secure, mod.fromSau(&unit, 0x220F_FFFF).state);
    try std.testing.expectEqual(mod.State.secure, mod.fromSau(&unit, 0x2210_0000).state);
}

test "an address in no region is Secure even with ALLNS" {
    var unit = test_sau.Sau{ .ctrl = enable | allns };
    program(&unit, 0, 0x2208_0000, 0x220F_FFFF, false);
    try std.testing.expectEqual(mod.State.secure, mod.fromSau(&unit, 0x2200_0000).state);
}

test "an address in two regions is Secure with no region named" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x2208_0000, 0x220F_FFFF, false);
    program(&unit, 1, 0x220C_0000, 0x2213_FFFF, true);
    const got = mod.fromSau(&unit, 0x220C_0000);
    try std.testing.expectEqual(mod.State.secure, got.state);
    try std.testing.expectEqual(@as(?u8, null), got.region);
}

test "a disabled region covers nothing" {
    var unit = test_sau.Sau{ .ctrl = enable };
    unit.table[0] = test_sau.Region.fromPair(0x2208_0000, 0x220F_FFE0);
    try std.testing.expectEqual(mod.State.secure, mod.fromSau(&unit, 0x2208_0000).state);
}

test "the IDAU can only make the answer stricter" {
    var unit = test_sau.Sau{ .ctrl = enable };
    program(&unit, 0, 0x2208_0000, 0x220F_FFFF, false);
    program(&unit, 1, 0x0200_F000, 0x0200_FFFF, true);
    const at_ns: u32 = 0x2208_0000;
    const at_nsc: u32 = 0x0200_F000;
    try std.testing.expectEqual(mod.State.non_secure, mod.attribute(&unit, .{}, at_ns).state);
    try std.testing.expectEqual(mod.State.callable, mod.attribute(&unit, .{ .state = .callable }, at_ns).state);
    try std.testing.expectEqual(mod.State.secure, mod.attribute(&unit, .{ .state = .secure }, at_ns).state);
    try std.testing.expectEqual(mod.State.callable, mod.attribute(&unit, .{}, at_nsc).state);
    try std.testing.expectEqual(mod.State.secure, mod.attribute(&unit, .{ .state = .secure }, at_nsc).state);
}

test "the system and debug ranges are exempt whatever the SAU says" {
    const unit = test_sau.Sau{};
    for ([_]u32{ 0xE000_0000, 0xE000_2FFF, 0xE000_ED00, 0xE002_ED08, 0xE004_0000, 0xE00F_FFFC }) |at| {
        try std.testing.expect(mod.attribute(&unit, .{}, at).exempt);
    }
    for ([_]u32{ 0xE000_3000, 0xE000_DFFF, 0xE002_0000, 0xE00F_EFFF, 0x4000_0000 }) |at| {
        try std.testing.expect(!mod.attribute(&unit, .{}, at).exempt);
    }
}

test "an IDAU exemption is honoured and its region carried" {
    const unit = test_sau.Sau{ .ctrl = enable };
    const got = mod.attribute(&unit, .{ .exempt = true, .region = 7 }, 0x4000_0000);
    try std.testing.expect(got.exempt);
    try std.testing.expectEqual(@as(?u8, 7), got.idau_region);
}
