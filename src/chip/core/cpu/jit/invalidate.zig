//! Page- and line-level JIT code invalidation wired to `CodeLines` (RA8EMU-1426).
//!
//! Attaches directly to `Store.fanMut()` via its embedded `CodeLines`. Stores
//! to any tracked code region (including Non-secure aliases) dirty the matching
//! 64-byte lines; `pollDirty` translates those lines to 4 KiB page indices,
//! increments per-page generations, and reports the affected line span so the
//! JIT cache evicts overlapping compiled blocks cleanly.
const std = @import("std");

const code_lines = @import("../code_lines.zig");

const chip_root = @import("../../../root.zig");

pub const page_shift: u5 = 12;
pub const page_size: u32 = 1 << page_shift;
pub const lines_per_page: usize = page_size >> code_lines.line_shift;
pub const max_pages: usize = (code_lines.max_lines + lines_per_page - 1) / lines_per_page;

pub const DirtySpan = struct {
    low_line: usize,
    high_line: usize,
    low_page: usize,
    high_page: usize,
    pages_invalidated: u32,
};

pub const Tracker = struct {
    lines: code_lines.CodeLines = undefined,
    page_code_count: [max_pages]u16 = @splat(0),
    page_gen: [max_pages]u32 = @splat(1),
    epoch: u64 = 1,
    invalidations: u64 = 0,
    page_flushes: u64 = 0,

    pub fn init(self: *Tracker) void {
        self.lines.init();
        @memset(&self.page_code_count, 0);
        @memset(&self.page_gen, 1);
        self.epoch = 1;
        self.invalidations = 0;
        self.page_flushes = 0;
    }

    pub fn clear(self: *Tracker) void {
        self.lines.clear();
        @memset(&self.page_code_count, 0);
        for (&self.page_gen) |*g| {
            g.* +%= 1;
        }
        self.epoch += 1;
        self.invalidations += 1;
    }

    /// Record that a compiled block spans `[start, end)` in guest memory.
    /// Returns true when the entire range is covered by `CodeLines`.
    pub fn trackBlock(self: *Tracker, start: u32, end: u32) bool {
        if (!self.lines.layout.covers(start, end)) return false;
        self.lines.mark(start, end);
        const first_line = self.lines.layout.line(start) orelse return false;
        const last_line = self.lines.layout.line(end - 1) orelse return false;
        const first_page = first_line / lines_per_page;
        const last_page = last_line / lines_per_page;
        var p = first_page;
        while (p <= last_page and p < max_pages) : (p += 1) {
            self.page_code_count[p] +|= 1;
        }
        return true;
    }

    /// Decrement tracked code counts when evicting a single block `[start, end)`.
    pub fn untrackBlock(self: *Tracker, start: u32, end: u32) void {
        if (end <= start) return;
        const first_line = self.lines.layout.line(start) orelse return;
        const last_line = self.lines.layout.line(end - 1) orelse return;
        const first_page = first_line / lines_per_page;
        const last_page = last_line / lines_per_page;
        var p = first_page;
        while (p <= last_page and p < max_pages) : (p += 1) {
            self.page_code_count[p] -|= 1;
        }
    }

    /// Whether any compiled JIT block currently resides on the 4 KiB page of `addr`.
    pub inline fn pageHasCode(self: *const Tracker, addr: u32) bool {
        const l = self.lines.layout.line(addr) orelse return false;
        const p = l / lines_per_page;
        return p < max_pages and self.page_code_count[p] != 0;
    }

    /// Current invalidation generation for the 4 KiB page containing `addr`.
    pub fn pageGeneration(self: *const Tracker, addr: u32) u32 {
        const l = self.lines.layout.line(addr) orelse return 0;
        const p = l / lines_per_page;
        return if (p < max_pages) self.page_gen[p] else 0;
    }

    /// Check whether any block range `[start, end)` overlaps a dirty line span.
    pub fn overlapsSpan(self: *const Tracker, start: u32, end: u32, span: DirtySpan) bool {
        if (end <= start) return false;
        const first_line = self.lines.layout.line(start) orelse return true;
        const last_line = self.lines.layout.line(end - 1) orelse return true;
        return !(last_line < span.low_line or first_line > span.high_line);
    }

    /// Consume dirty `CodeLines` marks set by guest stores, DMA, or alias writes.
    pub fn pollDirty(self: *Tracker) ?DirtySpan {
        if (!self.lines.dirty) return null;
        const low = self.lines.low;
        const high = self.lines.high;
        self.lines.dirty = false;
        self.lines.low = 0;
        self.lines.high = 0;

        const low_page = low / lines_per_page;
        const high_page = @min(high / lines_per_page, max_pages - 1);
        var count: u32 = 0;
        var p = low_page;
        while (p <= high_page) : (p += 1) {
            self.page_gen[p] +%= 1;
            count += 1;
        }
        self.invalidations += 1;
        self.page_flushes += count;
        return .{
            .low_line = low,
            .high_line = high,
            .low_page = low_page,
            .high_page = high_page,
            .pages_invalidated = count,
        };
    }

    /// Explicitly mark a guest address range dirty (e.g. flash write, rewind, breakpoint edit).
    pub fn invalidateRange(self: *Tracker, start: u32, end: u32) ?DirtySpan {
        if (end <= start) return null;
        const first_line = self.lines.layout.line(start) orelse return null;
        const last_line = self.lines.layout.line(end - 1) orelse return null;
        self.lines.low = if (self.lines.dirty) @min(self.lines.low, first_line) else first_line;
        self.lines.high = if (self.lines.dirty) @max(self.lines.high, last_line) else last_line;
        self.lines.dirty = true;
        return self.pollDirty();
    }

    /// Explicitly invalidate one 4 KiB guest page containing `addr`.
    pub fn invalidatePage(self: *Tracker, addr: u32) ?DirtySpan {
        const base = addr & ~(page_size - 1);
        return self.invalidateRange(base, base + page_size);
    }
};

// --- tests ---

const test_memmap = chip_root.core.memmap;

test "tracker marks pages and detects self-modifying writes via CodeLines" {
    var t: Tracker = undefined;
    t.init();

    const sram = test_memmap.sram_base + 0x1000;
    try std.testing.expect(t.trackBlock(sram, sram + 16));
    try std.testing.expect(t.pageHasCode(sram));
    try std.testing.expect(!t.pageHasCode(sram + 0x2000));

    const gen_before = t.pageGeneration(sram);
    // Simulate a Non-secure alias write hitting the same tracked SRAM line.
    t.lines.stored(test_memmap.ns_sram_base + 0x1004, 4);
    const span = t.pollDirty() orelse return error.ExpectedDirty;
    try std.testing.expectEqual(@as(u32, 1), span.pages_invalidated);
    try std.testing.expect(t.overlapsSpan(sram, sram + 16, span));
    try std.testing.expect(!t.overlapsSpan(sram + 0x2000, sram + 0x2010, span));
    try std.testing.expectEqual(gen_before +% 1, t.pageGeneration(sram));
    try std.testing.expect(t.pollDirty() == null);
}

test "explicit page invalidation bumps generation and reports span" {
    var t: Tracker = undefined;
    t.init();
    const addr = test_memmap.dtcm_base + 0x200;
    try std.testing.expect(t.trackBlock(addr, addr + 32));
    const gen_before = t.pageGeneration(addr);
    const span = t.invalidatePage(addr) orelse return error.ExpectedSpan;
    try std.testing.expectEqual(@as(u32, 1), span.pages_invalidated);
    try std.testing.expectEqual(gen_before +% 1, t.pageGeneration(addr));
    t.untrackBlock(addr, addr + 32);
    try std.testing.expect(!t.pageHasCode(addr));
}
