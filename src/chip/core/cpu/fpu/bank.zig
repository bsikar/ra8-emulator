//! The FPv5 extension register file: S0-S31, aliased as D0-D15 with
//! D[n] = S[2n+1]:S[2n] (little-endian pairs), which is all the M-profile
//! single and double precision unit has. The core-register forms of VMOV
//! move raw bits through it: S to or from one core register, two core
//! registers to or from a D register (Rt is the low word) or to or from
//! two consecutive S registers.
const std = @import("std");

pub const Bank = struct {
    s: [32]u32 = @splat(0),

    pub fn readS(self: *const Bank, n: u5) u32 {
        return self.s[n];
    }

    pub fn writeS(self: *Bank, n: u5, value: u32) void {
        self.s[n] = value;
    }

    pub fn readD(self: *const Bank, n: u4) u64 {
        const lo: u5 = @as(u5, n) * 2;
        return @as(u64, self.s[lo + 1]) << 32 | self.s[lo];
    }

    pub fn writeD(self: *Bank, n: u4, value: u64) void {
        const lo: u5 = @as(u5, n) * 2;
        self.s[lo] = @truncate(value);
        self.s[lo + 1] = @truncate(value >> 32);
    }

    /// VMOV Dm, Rt, Rt2: Rt fills the low word.
    pub fn writeCorePair(self: *Bank, n: u4, rt: u32, rt2: u32) void {
        self.writeD(n, @as(u64, rt2) << 32 | rt);
    }

    /// VMOV Rt, Rt2, Dm: the low word, then the high word.
    pub fn readCorePair(self: *const Bank, n: u4) [2]u32 {
        const value = self.readD(n);
        return .{ @truncate(value), @truncate(value >> 32) };
    }

    /// VMOV Sm, Sm1, Rt, Rt2: Sm must not be S31, which has no successor.
    pub fn writeSPair(self: *Bank, m: u5, rt: u32, rt2: u32) void {
        self.s[m] = rt;
        self.s[m + 1] = rt2;
    }
};

test "D[n] is S[2n+1]:S[2n]" {
    var bank: Bank = .{};
    bank.writeD(3, 0x1122_3344_5566_7788);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), bank.readS(6));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), bank.readS(7));
    bank.writeS(7, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u64, 0xAABB_CCDD_5566_7788), bank.readD(3));
}

test "writing one S leaves its neighbours alone" {
    var bank: Bank = .{};
    bank.writeD(15, 0xFFFF_FFFF_FFFF_FFFF);
    bank.writeS(30, 0);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), bank.readS(31));
    try std.testing.expectEqual(@as(u32, 0), bank.readS(29));
}

test "VMOV between two core registers and a D register" {
    var bank: Bank = .{};
    bank.writeCorePair(1, 0xDEAD_BEEF, 0x0123_4567);
    try std.testing.expectEqual(@as(u64, 0x0123_4567_DEAD_BEEF), bank.readD(1));
    const pair = bank.readCorePair(1);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), pair[0]);
    try std.testing.expectEqual(@as(u32, 0x0123_4567), pair[1]);
}

test "VMOV two core registers into consecutive S registers" {
    var bank: Bank = .{};
    bank.writeSPair(5, 1, 2);
    try std.testing.expectEqual(@as(u32, 1), bank.readS(5));
    try std.testing.expectEqual(@as(u32, 2), bank.readS(6));
    try std.testing.expectEqual(@as(u64, 0x0000_0001_0000_0000), bank.readD(2));
}
