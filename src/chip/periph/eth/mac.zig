//! MRMAC0/MRMAC1: the address the RMAC matches a frame against, and the port
//! mode a store has to land in to reach it.
//!
//! The perfect-match address is two words of the RMAC window: MRMAC0 (+0x84)
//! carries the top two octets in its MAU field and MRMAC1 (+0x88) the bottom
//! four, which is the layout `ra8_rmac_set_mac_address` builds
//! (ra8_hal/rmac.zig:582, citing HUM Ch 33.4 "MRMAC0/MRMAC1 : MAC Reception MAC
//! Address Configuration Registers" p 1707, with the per-register pages at
//! p 1716 and p 1717).
//!
//! THE PAIR IS NOT PLAIN STORAGE. It sits behind the same gate as MPIC: a
//! store only sticks while the ETHA port paired with this RMAC is in CONFIG,
//! and a store made while the port is running is swallowed. `ra8_hal/eth.zig:441`
//! says so from the bench rather than from the manual: "without the DISABLE
//! -> CONFIG -> {MAC write} -> DISABLE -> OPERATION bracket, MRMAC0 / MRMAC1
//! read back as 0 after ra8_eth_open completes, and every wire-side ARP
//! who-has gets dropped at the RMAC perfect-match comparator before the GWCA
//! descriptor ring ever sees it". That is the failure this model could not
//! reproduce: the two words were not claimed by any block, so the bus kept
//! whatever was written to them at any mode, and a driver that programmed its
//! address with the port already operational read the address back here and
//! answered nothing on the wire. The store is refused and counted now, the
//! same cut the gateway's ring-base registers already take against a GWCA in
//! CONFIG.
//!
//! NOT MODELLED, AND NOT GUESSED: the comparator itself. Nothing in this tree
//! receives a frame addressed to the port, so the address is carried and
//! reported, never matched against anything. The bits above MAU are left as
//! written rather than read back as zero: ra8_hal/regs/rmac.zig names the field's
//! extent, not what silicon does with the rest of the word.
const std = @import("std");

const eth_mode = @import("mode.zig");
const lanes = @import("../lanes.zig");

const chip_root = @import("../../root.zig");

/// Where the pair sits inside the RMAC window (ra8_hal/regs/rmac.zig:175).
pub const off = struct {
    pub const mrmac0: u32 = 0x0084;
    pub const mrmac1: u32 = 0x0088;
    /// The two words together, which is the window this block claims.
    pub const span: u32 = 0x0008;
};

pub const field = struct {
    /// MRMAC0.MAU, the top two octets (ra8_rmac_mask_mrmac0_mau).
    const mau: u32 = 0x0000_FFFF;
};

/// An IEEE 802 address is six octets.
const octet_count: usize = 6;

/// Whether a store to the pair reaches the registers at all. CONFIG only:
/// RESET and DISABLE have not brought the port far enough and OPERATION is
/// the case the bench note is about.
pub fn takes(mode: eth_mode.Mode) bool {
    return mode == .config;
}

/// The register pair, and what a run did to it.
pub const Address = struct {
    mrmac0: u32 = 0,
    mrmac1: u32 = 0,
    /// Stores that landed, so the address the port answers to changed.
    stores: u32 = 0,
    /// Stores swallowed because the port was not in CONFIG.
    ignored: u32 = 0,

    /// True when Ethernet frame destination MAC passes broadcast, multicast,
    /// unprogrammed (promiscuous), or exact MRMAC0/MRMAC1 unicast filter.
    pub fn matchesDestination(self: *const Address, frame: []const u8) bool {
        if (frame.len < 6) return false;
        if (self.mrmac0 == 0 and self.mrmac1 == 0) return true;
        if (frame[0] & 0x01 != 0) return true;
        const own = self.octets();
        return std.mem.eql(u8, frame[0..6], &own);
    }

    pub fn quiet(self: *const Address) bool {
        return self.stores == 0 and self.ignored == 0;
    }

    /// Whether anything was ever programmed, so a port that only ever had
    /// the address refused still says so in the report.
    pub fn programmed(self: *const Address) bool {
        return self.mrmac0 & field.mau != 0 or self.mrmac1 != 0;
    }

    pub fn read(self: *const Address, offset: u32, width: u3) u32 {
        if (width == 0) return 0;
        const whole: u32 = switch (lanes.word(offset)) {
            off.mrmac0 => self.mrmac0,
            off.mrmac1 => self.mrmac1,
            else => 0,
        };
        return lanes.part(whole, lanes.lane(offset), width);
    }

    /// A store. Narrow is fine on either word, so a driver that builds the
    /// address in halfwords still gets there; what decides the store is the
    /// port's mode, not its width.
    pub fn write(self: *Address, mode: eth_mode.Mode, offset: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const held = switch (lanes.word(offset)) {
            off.mrmac0 => &self.mrmac0,
            off.mrmac1 => &self.mrmac1,
            else => return,
        };
        if (!takes(mode)) {
            self.ignored +|= 1;
            return;
        }
        held.* = lanes.merge(held.*, lanes.lane(offset), width, value);
        self.stores +|= 1;
    }

    /// The six octets in wire order, MAU's high byte first (ra8_hal/rmac.zig:594).
    pub fn octets(self: *const Address) [octet_count]u8 {
        return .{
            @truncate(self.mrmac0 >> 8),
            @truncate(self.mrmac0),
            @truncate(self.mrmac1 >> 24),
            @truncate(self.mrmac1 >> 16),
            @truncate(self.mrmac1 >> 8),
            @truncate(self.mrmac1),
        };
    }
};

const eth_mac = chip_root.periph.eth.mac;

const test_eth_mode = chip_root.periph.eth.mode;

const example = [_]u8{ 0x02, 0x11, 0x22, 0x33, 0x44, 0x55 };

fn mrmac0Of(mac: [6]u8) u32 {
    return (@as(u32, mac[0]) << 8) | @as(u32, mac[1]);
}

fn mrmac1Of(mac: [6]u8) u32 {
    return (@as(u32, mac[2]) << 24) | (@as(u32, mac[3]) << 16) |
        (@as(u32, mac[4]) << 8) | @as(u32, mac[5]);
}

test "CONFIG is the only mode a store lands in" {
    try std.testing.expect(eth_mac.takes(.config));
    for ([_]test_eth_mode.Mode{ .reset, .disable, .operation }) |mode| {
        try std.testing.expect(!eth_mac.takes(mode));
    }
}

test "a store in CONFIG programs the address" {
    var mac = eth_mac.Address{};
    mac.write(.config, eth_mac.off.mrmac0, 4, mrmac0Of(example));
    mac.write(.config, eth_mac.off.mrmac1, 4, mrmac1Of(example));
    try std.testing.expectEqualSlices(u8, &example, &mac.octets());
    try std.testing.expectEqual(@as(u32, 2), mac.stores);
    try std.testing.expectEqual(@as(u32, 0), mac.ignored);
    try std.testing.expect(mac.programmed());
}

test "a store off a running port is swallowed and counted" {
    var mac = eth_mac.Address{};
    mac.write(.operation, eth_mac.off.mrmac0, 4, mrmac0Of(example));
    mac.write(.operation, eth_mac.off.mrmac1, 4, mrmac1Of(example));
    try std.testing.expectEqual(@as(u32, 0), mac.read(eth_mac.off.mrmac0, 4));
    try std.testing.expectEqual(@as(u32, 0), mac.read(eth_mac.off.mrmac1, 4));
    try std.testing.expectEqual(@as(u32, 0), mac.stores);
    try std.testing.expectEqual(@as(u32, 2), mac.ignored);
    try std.testing.expect(!mac.programmed());
}

test "a store before the port reaches CONFIG is swallowed too" {
    var mac = eth_mac.Address{};
    for ([_]test_eth_mode.Mode{ .reset, .disable }) |mode| {
        mac.write(mode, eth_mac.off.mrmac1, 4, 0xAABBCCDD);
    }
    try std.testing.expectEqual(@as(u32, 0), mac.mrmac1);
    try std.testing.expectEqual(@as(u32, 2), mac.ignored);
}

test "a refused store leaves an address already programmed standing" {
    var mac = eth_mac.Address{};
    mac.write(.config, eth_mac.off.mrmac1, 4, mrmac1Of(example));
    mac.write(.operation, eth_mac.off.mrmac1, 4, 0);
    try std.testing.expectEqual(mrmac1Of(example), mac.mrmac1);
    try std.testing.expectEqual(@as(u32, 1), mac.stores);
    try std.testing.expectEqual(@as(u32, 1), mac.ignored);
}

test "halfword stores build the address between them" {
    var mac = eth_mac.Address{};
    mac.write(.config, eth_mac.off.mrmac1, 2, mrmac1Of(example) & 0xFFFF);
    mac.write(.config, eth_mac.off.mrmac1 + 2, 2, mrmac1Of(example) >> 16);
    try std.testing.expectEqual(mrmac1Of(example), mac.mrmac1);
    try std.testing.expectEqual(@as(u32, 2), mac.stores);
}

test "a narrow read is cut to the lanes it names" {
    var mac = eth_mac.Address{};
    mac.write(.config, eth_mac.off.mrmac1, 4, 0xAABBCCDD);
    try std.testing.expectEqual(@as(u32, 0xDD), mac.read(eth_mac.off.mrmac1, 1));
    try std.testing.expectEqual(@as(u32, 0xAA), mac.read(eth_mac.off.mrmac1 + 3, 1));
    try std.testing.expectEqual(@as(u32, 0xAABB), mac.read(eth_mac.off.mrmac1 + 2, 2));
}

test "a port that never touched the pair stays out of the report" {
    const mac = eth_mac.Address{};
    try std.testing.expect(mac.quiet());
}

test "eth mac guards width zero in both config and non-config modes without flipping quiet" {
    var mac: eth_mac.Address = .{};
    mac.write(.config, eth_mac.off.mrmac0, 0, 0xFFFF_FFFF);
    mac.write(.operation, eth_mac.off.mrmac1, 0, 0xFFFF_FFFF);
    try std.testing.expect(mac.quiet());
    try std.testing.expect(!mac.programmed());

    mac.write(.config, eth_mac.off.mrmac0, 4, mrmac0Of(example));
    try std.testing.expectEqual(@as(u32, 0), mac.read(eth_mac.off.mrmac0, 0));
    mac.write(.config, eth_mac.off.mrmac0, 0, 0);
    try std.testing.expectEqual(mrmac0Of(example), mac.read(eth_mac.off.mrmac0, 4));
}

test "eth mac ignores unmapped offsets and preserves other lanes on narrow reads and writes" {
    var mac: eth_mac.Address = .{};
    mac.write(.config, 0x0000, 4, 0xDEAD_BEEF);
    try std.testing.expect(mac.quiet());
    try std.testing.expectEqual(@as(u32, 0), mac.read(0x0000, 4));

    mac.write(.config, eth_mac.off.mrmac1, 2, 0x4455);
    mac.write(.config, eth_mac.off.mrmac1 + 2, 2, 0x2233);
    try std.testing.expectEqual(@as(u32, 0x2233_4455), mac.read(eth_mac.off.mrmac1, 4));
    try std.testing.expectEqual(@as(u32, 0x33), mac.read(eth_mac.off.mrmac1 + 2, 1));
}

test "eth mac saturates stores and ignored counters near maxInt keeping quiet false" {
    var mac: eth_mac.Address = .{
        .stores = std.math.maxInt(u32),
        .ignored = std.math.maxInt(u32),
    };
    mac.write(.config, eth_mac.off.mrmac0, 4, 0x0211);
    mac.write(.operation, eth_mac.off.mrmac0, 4, 0x0000);
    try std.testing.expectEqual(std.math.maxInt(u32), mac.stores);
    try std.testing.expectEqual(std.math.maxInt(u32), mac.ignored);
    try std.testing.expect(!mac.quiet());
}

test "MAC filter matches programmed unicast, broadcast, and rejects foreign unicast" {
    var m: Address = .{};
    m.write(.config, off.mrmac0, 4, 0x0000_0211);
    m.write(.config, off.mrmac1, 4, 0x2233_4455);
    const own = [_]u8{ 0x02, 0x11, 0x22, 0x33, 0x44, 0x55 };
    const bcast = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const other = [_]u8{ 0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE };
    try std.testing.expect(m.matchesDestination(&own));
    try std.testing.expect(m.matchesDestination(&bcast));
    try std.testing.expect(!m.matchesDestination(&other));
}
