//! The decoded-instruction cache (RA8EMU-317, RA8EMU-1418).
//!
//! `decode` walks the groups in order on every instruction, which is a few
//! dozen comparisons each step. A program executes the same addresses over
//! and over, so keeping the last decode of each slot turns almost every step
//! into an index and a packed halfword check.
//!
//! Matching the packed halfwords as well as the address handles code copied
//! into RAM over earlier code without needing an invalidation hook.
const std = @import("std");

const decode = @import("decode.zig");
const Instr = @import("../instr.zig").Instr;

const chip_root = @import("../../../root.zig");

/// Slots in the table: a power of two, indexed by halfword address.
pub const slots: usize = 4096;

const Slot = struct {
    address: u32 = 0,
    raw: u32 = 0,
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
    pub inline fn findFor(self: *DecodeCache, core: decode.profile.Profile, instr: Instr) ?decode.Hit {
        const packed_hw = packHalfwords(instr);
        const slot = &self.table[(instr.address >> 1) & (slots - 1)];
        if (slot.hit) |hit| {
            if (slot.address == instr.address and slot.raw == packed_hw) {
                self.hits += 1;
                return hit;
            }
        }
        return self.miss(core, slot, instr, packed_hw);
    }

    fn miss(self: *DecodeCache, core: decode.profile.Profile, slot: *Slot, instr: Instr, packed_hw: u32) ?decode.Hit {
        self.misses += 1;
        const hit = decode.decodeFor(core, instr) orelse return null;
        slot.* = .{ .address = instr.address, .raw = packed_hw, .hit = hit };
        return hit;
    }

    inline fn packHalfwords(instr: Instr) u32 {
        return @as(u32, instr.hw1) | (@as(u32, instr.hw2) << 16);
    }
};

// --- tests ---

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
