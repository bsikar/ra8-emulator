//! A decoded block (RA8EMU-403): the straight run of instructions from one
//! address up to the first that can change control flow.
//!
//! Formation only. RA8EMU-405 runs blocks from Cpu.run behind a switch,
//! RA8EMU-404 invalidates them on writes and turns them on, and RA8EMU-1418
//! adds cached line bounds and epoch-guarded block chaining metadata.
const std = @import("std");

const block_end = @import("end.zig");
const bus = @import("../bus.zig");
const decode = @import("../decode/decode.zig");
const divide = @import("../ops/divide.zig");
const Instr = @import("../instr.zig").Instr;

pub const flow = @import("flow.zig");

const chip_root = @import("../../../root.zig");

/// The most instructions one block holds.
pub const cap: usize = 32;

/// Direct block-to-block transition hint guarded by the cache epoch so writes
/// or invalidations never dispatch into a stale block (RA8EMU-1418).
pub const ChainHint = struct {
    epoch: u32 = 0,
    set: u16 = 0,
    way: u8 = 0,
    valid: bool = false,
};

pub const Entry = struct {
    instr: Instr,
    hit: decode.Hit,
    /// Pre-classified divide check so `Cpu.execute` skips `divide.group.decode`
    /// on non-divide instructions.
    is_divide: bool = false,
};

pub const Block = struct {
    start: u32 = 0,
    len: usize = 0,
    /// Cached address immediately after the last instruction in this block.
    end_addr: u32 = 0,
    /// Every line it covers is tracked, so writes over it drop it and its
    /// entries are handed out without a re-check (RA8EMU-409).
    tracked: bool = false,
    /// Whether `first_line..=last_line` hold valid `CodeLines` indices.
    has_lines: bool = false,
    /// Cached `CodeLines` inclusive line range for O(1) store-drop checks.
    first_line: u32 = 0,
    last_line: u32 = 0,
    /// Arrivals at this block's head the fixed-trip watch still passes by,
    /// after a trip watched from it ended with no skip (fixed_trip.zig).
    /// A block formed afresh starts at none.
    miss_wait: u16 = 0,
    /// Direct chaining hints for fallthrough (`pc == end_addr`) and branch exits.
    next_fallthrough: ChainHint = .{},
    next_branch: ChainHint = .{},
    entries: [cap]Entry = undefined,

    /// Fetch and decode forward from `start` through `cache`. The block ends
    /// after an instruction `end.zig` marks, at `cap`, or before an
    /// encoding that fails to fetch or decode, which the caller then steps
    /// one at a time and faults on as it does today. It can be empty.
    pub fn form(from: bus.Bus, cache: *decode.cache.DecodeCache, core: decode.profile.Profile, start: u32) Block {
        var block: Block = .{ .start = start, .end_addr = start };
        var at = start;
        while (block.len < cap) {
            const instr = Instr.fetch(from, at) catch break;
            const hit = cache.findFor(core, instr) orelse break;
            const is_div = instr.size == 4 and divide.group.decode(instr) != null;
            block.entries[block.len] = .{ .instr = instr, .hit = hit, .is_divide = is_div };
            block.len += 1;
            at +%= instr.size;
            if (block_end.endsBlock(instr)) break;
        }
        block.end_addr = at;
        return block;
    }

    pub fn items(self: *const Block) []const Entry {
        return self.entries[0..self.len];
    }

    /// The address after the last instruction in the block.
    pub fn end(self: *const Block) u32 {
        if (self.len == 0) return self.start;
        const last = self.entries[self.len - 1].instr;
        return last.address +% last.size;
    }
};

/// The block-end test, for callers and tests.
pub const ends = block_end.endsBlock;

// --- tests ---

const test_bus = chip_root.core.cpu.bus;

const test_decode = chip_root.core.cpu.decode;

const test_block = test_decode.block;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_DecodeCache = test_decode.cache.DecodeCache;

const Rom = struct {
    bytes: []const u8,

    fn view(self: *Rom) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Rom = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        _ = .{ ctx, address, from };
        return test_bus.Error.Unmapped;
    }
};

fn formFrom(halves: []const u16) test_block.Block {
    var bytes: [256]u8 = undefined;
    for (halves, 0..) |h, i| {
        std.mem.writeInt(u16, bytes[i * 2 ..][0..2], h, .little);
    }
    var rom: Rom = .{ .bytes = bytes[0 .. halves.len * 2] };
    var cache: test_DecodeCache = .{};
    return test_block.Block.form(rom.view(), &cache, test_decode.profile.Profile.m85, 0);
}

test "a straight run ends after its branch" {
    // movs r0,#1; movs r1,#2; b .; movs r2,#3
    const b = formFrom(&.{ 0x2001, 0x2102, 0xE7FE, 0x2203 });
    try std.testing.expectEqual(@as(usize, 3), b.len);
    try std.testing.expectEqual(@as(u16, 0xE7FE), b.items()[2].instr.hw1);
    try std.testing.expectEqual(@as(u32, 6), b.end());
}

test "an IT ends the block it is in" {
    // movs r0,#1; it eq; moveq r1,r0
    const b = formFrom(&.{ 0x2001, 0xBF08, 0x4601 });
    try std.testing.expectEqual(@as(usize, 2), b.len);
}

test "a long run stops at the cap" {
    var nops: [test_block.cap + 8]u16 = undefined;
    @memset(&nops, 0xBF00);
    const b = formFrom(&nops);
    try std.testing.expectEqual(test_block.cap, b.len);
    try std.testing.expectEqual(@as(u32, test_block.cap * 2), b.end());
}

test "a pop into the pc ends the block" {
    // movs r0,#1; pop {r4, pc}; movs r1,#2
    const b = formFrom(&.{ 0x2001, 0xBD10, 0x2102 });
    try std.testing.expectEqual(@as(usize, 2), b.len);
}

test "wide instructions are held whole" {
    // push.w {r4, lr}; nop.w; bl (ends)
    const b = formFrom(&.{ 0xE92D, 0x4010, 0xF3AF, 0x8000, 0x2001 });
    try std.testing.expectEqual(@as(usize, 2), b.len);
    try std.testing.expectEqual(@as(u8, 4), b.items()[0].instr.size);
}

fn unknownWide() ?u16 {
    var hw1: u32 = 0xE800;
    while (hw1 <= 0xFFFF) : (hw1 += 1) {
        const probe: test_Instr = .{ .address = 2, .hw1 = @intCast(hw1), .hw2 = 0xFFFF, .size = 4 };
        if (test_decode.decodeFor(test_decode.profile.Profile.m85, probe) == null) return @intCast(hw1);
    }
    return null;
}

test "an encoding nothing decodes ends the block before it" {
    const hw1 = unknownWide() orelse return error.NoUnknownEncoding;
    const b = formFrom(&.{ 0x2001, hw1, 0xFFFF, 0x2102 });
    try std.testing.expectEqual(@as(usize, 1), b.len);
    try std.testing.expectEqual(@as(u32, 2), b.end());
}

test "running off mapped memory ends the block" {
    const b = formFrom(&.{ 0x2001, 0x2102 });
    try std.testing.expectEqual(@as(usize, 2), b.len);
}

test {
    _ = block_end;
    _ = flow;
}
