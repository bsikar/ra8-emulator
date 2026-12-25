//! The lines of memory that hold formed blocks (RA8EMU-407, RA8EMU-1343).
//!
//! BlockCache marks the 64-byte lines a block covers when it forms one. A
//! store through the core's bus that touches a marked line clears those
//! marks and widens a dirty range of lines; BlockCache drops every block
//! overlapping that range before it hands out the next entry. Tracked code
//! ranges and their aliases come from the machine's `MemoryMap`, so an alias
//! write folds onto the same line indices as its canonical region.
const std = @import("std");

const memmap = @import("../memmap.zig");
const memory_map = @import("../machine/memory.zig");

const chip_root = @import("../../root.zig");

pub const line_shift: u5 = 6;
const line_size: u32 = @as(u32, 1) << line_shift;

const dtcm_lines: usize = (memmap.dtcm_end - memmap.dtcm_base) >> line_shift;
const mram_lines: usize = (memmap.mram_end - memmap.mram_base) >> line_shift;
const sram_lines: usize = (memmap.sram_end - memmap.sram_base) >> line_shift;

/// Default RA8 tracked line count.
pub const lines: usize = dtcm_lines + mram_lines + sram_lines;
/// Capacity of `CodeLines.marks` (64K lines = 4 MiB of tracked code space).
pub const max_lines: usize = 65_536;
const max_ranges: usize = 24;

pub const Range = struct { base: u32, end: u64, first: usize };

pub const Layout = struct {
    ranges: [max_ranges]Range = @splat(.{ .base = 0, .end = 0, .first = 0 }),
    count: usize = 0,
    total_lines: usize = 0,

    /// Build tracked 64-byte line ranges from `map`, folding aliases onto
    /// their target region's `first` line index.
    pub fn fromMap(map: *const memory_map.MemoryMap) Layout {
        var out: Layout = .{};
        var region_first: [memory_map.max_regions]?usize = @splat(null);
        for (map.regions, 0..) |entry, idx| {
            if (!entry.track_code or entry.size < line_size) continue;
            const span: usize = entry.size >> line_shift;
            if (out.count >= max_ranges or out.total_lines + span > max_lines) continue;
            const end_u64 = @min(entry.end(), @as(u64, 1) << 32);
            out.ranges[out.count] = .{ .base = entry.base, .end = end_u64, .first = out.total_lines };
            region_first[idx] = out.total_lines;
            out.count += 1;
            out.total_lines += span;
        }
        for (map.aliases) |alias| {
            if (out.count >= max_ranges) break;
            const target_idx = map.indexOf(alias.of) orelse continue;
            const first = region_first[target_idx] orelse continue;
            const end_u64 = @min(alias.end(), @as(u64, 1) << 32);
            out.ranges[out.count] = .{ .base = alias.view, .end = end_u64, .first = first };
            out.count += 1;
        }
        return out;
    }

    pub fn line(self: *const Layout, address: u32) ?usize {
        for (self.ranges[0..self.count]) |range| {
            if (address >= range.base and address < range.end) {
                return range.first + ((address - range.base) >> line_shift);
            }
        }
        return null;
    }

    pub fn covers(self: *const Layout, start: u32, end: u32) bool {
        if (end <= start) return false;
        const first = self.line(start) orelse return false;
        const last = self.line(end - 1) orelse return false;
        return last >= first and last - first == ((end - 1) >> line_shift) - (start >> line_shift);
    }
};

pub const ra8_layout: Layout = Layout.fromMap(&memory_map.ra8);

/// Whether every line of [start, end) is tracked in the default RA8 layout.
pub fn covers(start: u32, end: u32) bool {
    return ra8_layout.covers(start, end);
}

/// The line holding `address` in the default RA8 layout, or null outside it.
pub fn line(address: u32) ?usize {
    return ra8_layout.line(address);
}

/// The caches one machine's writes reach, so writers that bypass a core's
/// bus drop blocks too (RA8EMU-409).
pub const Fanout = struct {
    layout: Layout = ra8_layout,
    caches: [2]?*CodeLines = .{ null, null },
    count: usize = 0,

    pub fn attach(self: *Fanout, cache: *CodeLines) error{TooManyCaches}!void {
        for (&self.caches) |*slot| if (slot.* == null) {
            if (!std.meta.eql(cache.layout, self.layout)) {
                cache.clear();
                cache.layout = self.layout;
            }
            slot.* = cache;
            self.count += 1;
            return;
        };
        return error.TooManyCaches;
    }

    pub fn detach(self: *Fanout, cache: *CodeLines) void {
        for (&self.caches) |*slot| if (slot.* == cache) {
            slot.* = null;
            self.count -= 1;
            return;
        };
    }

    /// A write of `len` bytes at `address` from anywhere.
    pub inline fn notify(self: *const Fanout, address: u32, len: usize) void {
        if (self.count == 0) return;
        for (self.caches) |slot| if (slot) |cache| cache.stored(address, len);
    }
};

pub const CodeLines = struct {
    layout: Layout = ra8_layout,
    marks: [(max_lines + 63) / 64]u64,
    /// Lines written since the last drop, inclusive; valid while `dirty`.
    dirty: bool,
    low: usize,
    high: usize,

    pub fn init(self: *CodeLines) void {
        self.layout = ra8_layout;
        self.clear();
    }

    pub fn clear(self: *CodeLines) void {
        @memset(&self.marks, 0);
        self.dirty = false;
        self.low = 0;
        self.high = 0;
    }

    /// Mark the lines that [start, end) covers.
    pub fn mark(self: *CodeLines, start: u32, end: u32) void {
        var at: u64 = start & ~(line_size - 1);
        while (at < end) : (at += line_size) {
            const n = self.layout.line(@intCast(at)) orelse continue;
            self.marks[n >> 6] |= bit(n);
        }
    }

    pub fn marked(self: *const CodeLines, address: u32) bool {
        const n = self.layout.line(address) orelse return false;
        return self.marks[n >> 6] & bit(n) != 0;
    }

    /// A store of `len` bytes at `address`: any marked line it touches is
    /// cleared and joins the dirty range.
    pub fn stored(self: *CodeLines, address: u32, len: usize) void {
        if (len == 0) return;
        const start: u64 = address;
        const stop: u64 = @min(start +| len, @as(u64, 1) << 32);
        for (self.layout.ranges[0..self.layout.count]) |range| {
            if (stop <= range.base or start >= range.end) continue;
            const lo = @max(start, @as(u64, range.base));
            const hi = @min(stop, range.end) - 1;
            const first = range.first + @as(usize, @intCast((lo - range.base) >> line_shift));
            const last = range.first + @as(usize, @intCast((hi - range.base) >> line_shift));
            self.clearRange(first, last);
        }
    }

    fn clearRange(self: *CodeLines, first: usize, last: usize) void {
        var hit = false;
        var n = first;
        while (n <= last) : (n += 1) {
            if (self.marks[n >> 6] & bit(n) == 0) continue;
            self.marks[n >> 6] &= ~bit(n);
            hit = true;
        }
        if (!hit) return;
        self.low = if (self.dirty) @min(self.low, first) else first;
        self.high = if (self.dirty) @max(self.high, last) else last;
        self.dirty = true;
    }

    fn bit(n: usize) u64 {
        return @as(u64, 1) << @intCast(n & 63);
    }
};

const test_memmap = chip_root.core.memmap;

const code_lines = @This();

fn fresh() code_lines.CodeLines {
    var t_lines: code_lines.CodeLines = undefined;
    t_lines.init();
    return t_lines;
}

test "a block's lines are marked and a store over one clears it and goes dirty" {
    var t_lines = fresh();
    t_lines.mark(test_memmap.sram_base + 0x30, test_memmap.sram_base + 0x48);
    try std.testing.expect(t_lines.marked(test_memmap.sram_base + 0x00));
    try std.testing.expect(t_lines.marked(test_memmap.sram_base + 0x40));
    try std.testing.expect(!t_lines.marked(test_memmap.sram_base + 0x80));
    t_lines.stored(test_memmap.sram_base + 0x44, 4);
    try std.testing.expect(t_lines.dirty);
    try std.testing.expect(!t_lines.marked(test_memmap.sram_base + 0x40));
    try std.testing.expect(t_lines.marked(test_memmap.sram_base + 0x00));
    try std.testing.expectEqual(code_lines.line(test_memmap.sram_base + 0x40).?, t_lines.low);
    try std.testing.expectEqual(t_lines.low, t_lines.high);
}

test "a store to an unmarked line or an untracked address leaves nothing dirty" {
    var t_lines = fresh();
    t_lines.mark(test_memmap.mram_base, test_memmap.mram_base + 8);
    t_lines.stored(test_memmap.mram_base + 0x100, 4);
    t_lines.stored(0x4000_0000, 4);
    try std.testing.expect(!t_lines.dirty);
    try std.testing.expect(code_lines.line(0x4000_0000) == null);
}

test "the Non-secure SRAM alias lands on the same line" {
    try std.testing.expectEqual(
        code_lines.line(test_memmap.sram_base + 0x1234).?,
        code_lines.line(test_memmap.ns_sram_base + 0x1234).?,
    );
    var t_lines = fresh();
    t_lines.mark(test_memmap.sram_base + 0x200, test_memmap.sram_base + 0x210);
    t_lines.stored(test_memmap.ns_sram_base + 0x208, 2);
    try std.testing.expect(t_lines.dirty);
}

test "a store spanning two marked lines dirties both" {
    var t_lines = fresh();
    t_lines.mark(test_memmap.dtcm_base + 0x38, test_memmap.dtcm_base + 0x48);
    t_lines.stored(test_memmap.dtcm_base + 0x3E, 4);
    try std.testing.expectEqual(code_lines.line(test_memmap.dtcm_base).?, t_lines.low);
    try std.testing.expectEqual(code_lines.line(test_memmap.dtcm_base + 0x40).?, t_lines.high);
}

test "the Non-secure MRAM alias lands on the same line (RA8EMU-412)" {
    try std.testing.expectEqual(
        code_lines.line(test_memmap.mram_base + 0x8_0040).?,
        code_lines.line(test_memmap.ns_mram_base + 0x8_0040).?,
    );
    var t_lines = fresh();
    t_lines.mark(test_memmap.mram_base + 0x8_0000, test_memmap.mram_base + 0x8_0010);
    t_lines.stored(test_memmap.ns_mram_base + 0x8_0004, 4);
    try std.testing.expect(t_lines.dirty);
}

test "covers holds only when every line of the range is tracked" {
    try std.testing.expect(code_lines.covers(test_memmap.sram_base + 0x10, test_memmap.sram_base + 0x90));
    try std.testing.expect(code_lines.covers(test_memmap.ns_mram_base, test_memmap.ns_mram_base + 4));
    try std.testing.expect(!code_lines.covers(0, 8));
    try std.testing.expect(!code_lines.covers(test_memmap.sram_end - 4, test_memmap.sram_end + 4));
    try std.testing.expect(!code_lines.covers(test_memmap.sram_base, test_memmap.sram_base));
}

test "the Non-secure MRAM alias lands on the same line" {
    try std.testing.expectEqual(
        code_lines.line(test_memmap.mram_base + 0x400).?,
        code_lines.line(test_memmap.ns_mram_base + 0x400).?,
    );
}

test "stored ignores zero length, handles partial region overlap and huge len without wrap" {
    var t = fresh();
    const sram_start = test_memmap.sram_base;
    const sram_tail = test_memmap.sram_end - 128;
    t.mark(sram_start, sram_start + 128);
    t.mark(sram_tail, test_memmap.sram_end);

    t.stored(sram_start, 0);
    try std.testing.expect(t.marked(sram_start));
    try std.testing.expect(!t.dirty);

    // Store starting before SRAM and extending into the first two lines.
    t.stored(sram_start - 16, 16 + 80);
    try std.testing.expect(!t.marked(sram_start));
    try std.testing.expect(!t.marked(sram_start + 64));
    try std.testing.expect(t.dirty);

    // Store starting inside SRAM tail and running past the region end.
    t.stored(sram_tail, 256);
    try std.testing.expect(!t.marked(sram_tail));
    try std.testing.expect(!t.marked(sram_tail + 64));

    // Huge length near top of address space does not panic or wrap.
    t.stored(0xFFFF_FFFC, std.math.maxInt(usize));
}

test {
    _ = memory_map;
}
