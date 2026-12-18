//! SysTick and PendSV with both of their banks (RA8EMU-438).
//!
//! Both are banked between the Security states (DDI0553 B3.4): the Secure
//! copy of ICSR PENDSTSET/PENDSVSET and SHPR3 PRI_15/PRI_14 is in the word at
//! 0xE000_EDxx, the Non-secure copy at 0xE002_EDxx (RA8EMU-365). A core that
//! can reach that copy has `readNonSecure` and `writeNonSecure`; one that
//! cannot offers only the Secure copy.
const std = @import("std");

const Candidate = @import("../candidate.zig").Candidate;
const memmap = @import("../../core/memmap.zig");
const systick_bank = @import("../../core/systick_bank.zig");

/// The pends in both copies, Secure first, assuming two SysTick timers.
pub fn read(core: anytype) !systick_bank.Pends {
    return readFor(core, 2);
}

/// The pends in both copies for a core implementing `systicks` timers (0..2).
pub fn readFor(core: anytype, systicks: u2) !systick_bank.Pends {
    var secure: systick_bank.Words = .{
        .icsr = try core.readWord(memmap.scb.icsr),
        .shpr3 = try core.readWord(memmap.scb.shpr3),
    };
    if (systicks == 0) secure.icsr &= ~icsr_pendstset;
    const non_secure: systick_bank.Words = if (comptime reaches(@TypeOf(core))) .{
        .icsr = try core.readNonSecure(memmap.scb.icsr),
        .shpr3 = try core.readNonSecure(memmap.scb.shpr3),
    } else .{ .icsr = 0, .shpr3 = 0 };
    return systick_bank.pends(secure, non_secure, systicks >= 2);
}

/// Fold a Non-secure PENDSVCLR: it clears itself and PENDSVSET in that copy,
/// as clear.zig does for the shared word.
pub fn fold(core: anytype) !void {
    if (comptime !reaches(@TypeOf(core))) return;
    const icsr = try core.readNonSecure(memmap.scb.icsr);
    if (icsr & icsr_pendsvclr == 0) return;
    try core.writeNonSecure(memmap.scb.icsr, icsr & ~(icsr_pendsvclr | icsr_pendsvset));
}

/// One pend as the NVIC pick weighs it.
pub fn candidate(pend: systick_bank.Pend) Candidate {
    return .{ .number = pend.number, .priority = pend.priority, .non_secure = pend.view == .non_secure };
}

/// Clear SysTick's or PendSV's pend in the Non-secure copy of ICSR.
pub fn clear(core: anytype, number: u16) !void {
    if (comptime !reaches(@TypeOf(core))) return;
    const bit: u32 = if (number == systick_bank.systick) icsr_pendstset else icsr_pendsvset;
    const icsr = try core.readNonSecure(memmap.scb.icsr);
    try core.writeNonSecure(memmap.scb.icsr, icsr & ~bit);
}

const icsr_pendstset: u32 = 1 << 26;
const icsr_pendsvset: u32 = 1 << 28;
const icsr_pendsvclr: u32 = 1 << 27;

/// Whether `Core`, or what it points at, can reach the Non-secure copy.
pub fn reaches(comptime Core: type) bool {
    const T = switch (@typeInfo(Core)) {
        .pointer => |p| p.child,
        else => Core,
    };
    if (@typeInfo(T) != .@"struct") return false;
    return @hasDecl(T, "readNonSecure") and @hasDecl(T, "writeNonSecure");
}

const banked = @This();

const test_icsr: u32 = 0xE000_ED04;

const test_shpr3: u32 = 0xE000_ED20;

const pendsvset: u32 = 1 << 28;

const pendstset: u32 = 1 << 26;

/// A core with both copies, the Non-secure one kept apart.
const Banked = struct {
    secure: [2]u32 = .{ 0, 0 },
    non_secure: [2]u32 = .{ 0, 0 },

    fn slot(address: u32) usize {
        return if (address == test_icsr) 0 else 1;
    }

    pub fn readWord(self: *Banked, address: u32) !u32 {
        return self.secure[slot(address)];
    }

    pub fn readNonSecure(self: *Banked, address: u32) !u32 {
        return self.non_secure[slot(address)];
    }

    pub fn writeNonSecure(self: *Banked, address: u32, value: u32) !void {
        self.non_secure[slot(address)] = value;
    }
};

/// A core with one copy.
const Single = struct {
    words: [2]u32 = .{ 0, 0 },

    pub fn readWord(self: *Single, address: u32) !u32 {
        return self.words[if (address == test_icsr) 0 else 1];
    }
};

test "a Non-secure PendSV is offered with its own priority and tagged" {
    var core: Banked = .{};
    core.non_secure = .{ pendsvset, 0x0060_0000 };
    const pends = try banked.read(&core);
    try std.testing.expectEqual(@as(usize, 1), pends.slice().len);
    const offered = banked.candidate(pends.slice()[0]);
    try std.testing.expectEqual(@as(u16, 14), offered.number);
    try std.testing.expectEqual(@as(u8, 0x60), offered.priority);
    try std.testing.expect(offered.non_secure);
}

test "SysTick is offered from both copies, each with its own priority" {
    var core: Banked = .{};
    core.secure = .{ pendstset, 0x2000_0000 };
    core.non_secure = .{ pendstset | pendsvset, 0x8040_0000 };
    const pends = try banked.read(&core);
    try std.testing.expectEqual(@as(usize, 3), pends.slice().len);
    try std.testing.expectEqual(@as(u16, 15), pends.slice()[0].number);
    try std.testing.expect(!banked.candidate(pends.slice()[0]).non_secure);
    try std.testing.expectEqual(@as(u16, 14), pends.slice()[1].number);
    try std.testing.expect(banked.candidate(pends.slice()[1]).non_secure);
    try std.testing.expectEqual(@as(u16, 15), pends.slice()[2].number);
    try std.testing.expectEqual(@as(u8, 0x80), pends.slice()[2].priority);
    try std.testing.expect(banked.candidate(pends.slice()[2]).non_secure);
}

test "a Non-secure PENDSVCLR clears itself and PENDSVSET in that copy only" {
    var core: Banked = .{};
    core.secure = .{ pendsvset, 0 };
    core.non_secure = .{ pendsvset | (1 << 27), 0 };
    try banked.fold(&core);
    try std.testing.expectEqual(@as(u32, 0), core.non_secure[0]);
    try std.testing.expectEqual(pendsvset, core.secure[0]);
    core.non_secure[0] = pendsvset;
    try banked.fold(&core);
    try std.testing.expectEqual(pendsvset, core.non_secure[0]);
}

test "a core without the Non-secure copy offers only the Secure one" {
    var core: Single = .{ .words = .{ pendsvset | pendstset, 0x4050_0000 } };
    try std.testing.expect(!banked.reaches(*Single));
    const pends = try banked.read(&core);
    try std.testing.expectEqual(@as(usize, 2), pends.slice().len);
    for (pends.slice()) |pend| {
        try std.testing.expect(!banked.candidate(pend).non_secure);
    }
}

test "clear drops one bit from the Non-secure copy only" {
    var core: Banked = .{};
    core.secure = .{ pendsvset, 0 };
    core.non_secure = .{ pendsvset | pendstset, 0 };
    try banked.clear(&core, 14);
    try std.testing.expectEqual(pendstset, core.non_secure[0]);
    try std.testing.expectEqual(pendsvset, core.secure[0]);
    try banked.clear(&core, 15);
    try std.testing.expectEqual(@as(u32, 0), core.non_secure[0]);
}
