//! The decoded-instruction cache (RA8EMU-317).
//!
//! The decoder asks every group in ops/table.zig in turn, which is most of
//! what a step costs once the interrupt poll is quiet. Firmware spends its
//! time in loops, so the same addresses come round again and again: keep the
//! last decode for each address in a direct-mapped table and reuse it while
//! the fetched halfwords still match. The halfwords are fetched every step
//! anyway, so code rewritten under the cache can never run a stale decode.
const std = @import("std");

const decode = @import("decode.zig");
const Instr = @import("../instr.zig").Instr;

const chip_root = @import("../../../root.zig");

/// Slots in the table: a power of two, indexed by halfword address.
pub const slots: usize = 4096;

const Slot = struct {
    address: u32 = 0,
    hw1: u16 = 0,
    hw2: u16 = 0,
    /// Null for a slot nothing has been decoded into.
    hit: ?decode.Hit = null,
};

pub const DecodeCache = struct {
    table: [slots]Slot = @splat(.{}),
    /// Lookups the table answered, and lookups that had to walk the groups.
    hits: u64 = 0,
    misses: u64 = 0,

    /// The decode of `instr`: from the table when the same halfwords were
    /// decoded at the same address last time, else from the decoder. An
    /// encoding no group knows is not cached.
    pub fn find(self: *DecodeCache, instr: Instr) ?decode.Hit {
        return self.findFor(decode.profile.Profile.m85, instr);
    }

    /// `find` for a core with profile `core`. One cache serves one core, so
    /// the slots need not remember the profile they were filled under.
    pub fn findFor(self: *DecodeCache, core: decode.profile.Profile, instr: Instr) ?decode.Hit {
        const slot = &self.table[(instr.address >> 1) & (slots - 1)];
        if (slot.hit) |hit| {
            if (slot.address == instr.address and slot.hw1 == instr.hw1 and slot.hw2 == instr.hw2) {
                self.hits += 1;
                return hit;
            }
        }
        self.misses += 1;
        const hit = decode.decodeFor(core, instr) orelse return null;
        slot.* = .{ .address = instr.address, .hw1 = instr.hw1, .hw2 = instr.hw2, .hit = hit };
        return hit;
    }
};

const test_decode = chip_root.core.cpu.decode;

const test_DecodeCache = test_decode.cache.DecodeCache;

const test_Instr = chip_root.core.cpu.instr.Instr;

const nop: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xBF00, .size = 2 };

const movs: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0x2001, .size = 2 };

test "the second decode of an address comes from the table" {
    var cache: test_DecodeCache = .{};
    const first = cache.find(nop).?;
    const again = cache.find(nop).?;
    try std.testing.expectEqual(first.exec, again.exec);
    try std.testing.expectEqualStrings(test_decode.decode(nop).?.group, again.group);
    try std.testing.expectEqual(@as(u64, 1), cache.hits);
    try std.testing.expectEqual(@as(u64, 1), cache.misses);
}

test "code rewritten at a cached address decodes afresh" {
    var cache: test_DecodeCache = .{};
    _ = cache.find(nop);
    const rewritten = cache.find(movs).?;
    try std.testing.expectEqualStrings(test_decode.decode(movs).?.group, rewritten.group);
    try std.testing.expectEqual(test_decode.decode(movs).?.exec, rewritten.exec);
    try std.testing.expectEqual(@as(u64, 0), cache.hits);
}

test "a wide encoding is matched on both halfwords" {
    var cache: test_DecodeCache = .{};
    const bl: test_Instr = .{ .address = 0x0200_0200, .hw1 = 0xF000, .hw2 = 0xF800, .size = 4 };
    var other = bl;
    other.hw2 = 0xF801;
    _ = cache.find(bl);
    _ = cache.find(other);
    try std.testing.expectEqual(@as(u64, 0), cache.hits);
    _ = cache.find(other);
    try std.testing.expectEqual(@as(u64, 1), cache.hits);
}

test "two addresses sharing a slot each decode correctly" {
    var cache: test_DecodeCache = .{};
    var far = movs;
    far.address = nop.address + 2 * test_decode.cache.slots;
    try std.testing.expectEqual(test_decode.decode(nop).?.exec, cache.find(nop).?.exec);
    try std.testing.expectEqual(test_decode.decode(far).?.exec, cache.find(far).?.exec);
    try std.testing.expectEqual(test_decode.decode(nop).?.exec, cache.find(nop).?.exec);
    try std.testing.expectEqual(@as(u64, 0), cache.hits);
}

test "an encoding no group knows is not cached" {
    var cache: test_DecodeCache = .{};
    const unknown: test_Instr = .{ .address = 0x0200_0300, .hw1 = 0xFFFF, .hw2 = 0xFFFF, .size = 4 };
    try std.testing.expect(test_decode.decode(unknown) == null);
    try std.testing.expect(cache.find(unknown) == null);
    try std.testing.expect(cache.find(unknown) == null);
    try std.testing.expectEqual(@as(u64, 2), cache.misses);
}
