//! Windows outside src/chip/core/memmap.zig that a peripheral maps at attach
//! (RA8EMU-487): the MRAM option window (mram/window.zig) and the TSN
//! calibration page (adc/tsn_cal.zig). The engine maps them on demand; the
//! store keeps them here so both backends answer the same addresses.
//!
//! A RANGE IS MAPPED ONCE. Mapping a range that touches one already held
//! fails with Mapped, the way the engine refuses a page it already holds,
//! so a caller that fills a fresh window leaves an earlier one's bytes.
const std = @import("std");

pub const Error = error{ Mapped, Full, OutOfMemory };

/// Room for every page the board maps. The MRAM option window maps one
/// window per page (17 of them, mram/window.zig), the TSN page is one more,
/// and an image's segments outside memmap take the rest. At 8 the option
/// window alone filled it, so an image page there failed to map (RA8EMU-580).
pub const capacity = 32;

const Located = struct { base: u32, offset: usize, bytes: []const u8 };
const LocatedMut = struct { base: u32, offset: usize, bytes: []u8 };

const Window = struct {
    base: u32,
    bytes: []u8,
    enabled: bool = true,

    fn end(self: Window) u64 {
        return @as(u64, self.base) + self.bytes.len;
    }
};

pub const Extra = struct {
    windows: [capacity]?Window = @splat(null),

    /// Back `size` zeroed bytes at `base`.
    pub fn map(self: *Extra, base: u32, size: u32) Error!void {
        var free: ?usize = null;
        for (self.windows, 0..) |held, index| {
            const window = held orelse {
                if (free == null) free = index;
                continue;
            };
            if (base < window.end() and window.base < @as(u64, base) + size) return Error.Mapped;
        }
        const slot = free orelse return Error.Full;
        const bytes = std.heap.page_allocator.alloc(u8, size) catch return Error.OutOfMemory;
        @memset(bytes, 0);
        self.windows[slot] = .{ .base = base, .bytes = bytes };
    }

    /// Where a read lands: the window's base, the offset inside it and the
    /// read-only host bytes (RA8EMU-D1). Disabled windows are hidden from guest access.
    pub fn locate(self: *const Extra, address: u32, len: usize) ?Located {
        return self.locateFiltered(address, len, false);
    }

    /// Locate a mapped window regardless of its enabled state (for snapshots and allocation checks).
    pub fn locateRaw(self: *const Extra, address: u32, len: usize) ?Located {
        return self.locateFiltered(address, len, true);
    }

    fn locateFiltered(self: *const Extra, address: u32, len: usize, include_disabled: bool) ?Located {
        for (self.windows) |held| {
            const window = held orelse continue;
            if (!include_disabled and !window.enabled) continue;
            if (address < window.base or address >= window.end()) continue;
            const offset = address - window.base;
            if (len > window.bytes.len - offset) return null;
            return .{ .base = window.base, .offset = offset, .bytes = window.bytes[offset..][0..len] };
        }
        return null;
    }

    /// Mutable backing bytes inside an enabled mapped window, reserved for hooked
    /// writers (RA8EMU-D1).
    pub fn locateMut(self: *Extra, address: u32, len: usize) ?LocatedMut {
        return self.locateMutFiltered(address, len, false);
    }

    /// Mutable backing bytes regardless of enabled state, reserved for snapshot restore.
    pub fn locateRawMut(self: *Extra, address: u32, len: usize) ?LocatedMut {
        return self.locateMutFiltered(address, len, true);
    }

    fn locateMutFiltered(self: *Extra, address: u32, len: usize, include_disabled: bool) ?LocatedMut {
        for (self.windows) |held| {
            const window = held orelse continue;
            if (!include_disabled and !window.enabled) continue;
            if (address < window.base or address >= window.end()) continue;
            const offset = address - window.base;
            if (len > window.bytes.len - offset) return null;
            return .{ .base = window.base, .offset = offset, .bytes = window.bytes[offset..][0..len] };
        }
        return null;
    }

    /// Toggle guest visibility of the window mapped at `base` without discarding its backing bytes.
    /// Returns true when the window exists and its enabled state changed.
    pub fn setEnabled(self: *Extra, base: u32, enabled: bool) bool {
        for (&self.windows) |*held| {
            if (held.*) |*window| {
                if (window.base != base) continue;
                if (window.enabled == enabled) return false;
                window.enabled = enabled;
                return true;
            }
        }
        return false;
    }

    /// Host bytes for `len` bytes at `address`, or null when they are not
    /// all inside one window.
    pub fn span(self: *const Extra, address: u32, len: usize) ?[]const u8 {
        const hit = self.locate(address, len) orelse return null;
        return hit.bytes;
    }

    pub fn deinit(self: *Extra) void {
        for (&self.windows) |*held| {
            if (held.*) |window| std.heap.page_allocator.free(window.bytes);
            held.* = null;
        }
    }
};

const extra = @This();

test "a mapped window reads zero and answers inside its range only" {
    var windows: extra.Extra = .{};
    defer windows.deinit();
    try windows.map(0x02E0_7000, 0x2000);
    const bytes = windows.span(0x02E0_7FFC, 4).?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, bytes);
    try std.testing.expect(windows.span(0x02E0_8FFE, 4) == null);
    try std.testing.expect(windows.span(0x02E0_6FFF, 1) == null);
}

test "a range touching a held window is refused with Mapped" {
    var windows: extra.Extra = .{};
    defer windows.deinit();
    try windows.map(0x02C1_E000, 0x1000);
    try std.testing.expectError(extra.Error.Mapped, windows.map(0x02C1_E000, 0x1000));
    try std.testing.expectError(extra.Error.Mapped, windows.map(0x02C1_D000, 0x2000));
    try windows.map(0x02C1_F000, 0x1000);
}

test "a full table refuses one more window" {
    var windows: extra.Extra = .{};
    defer windows.deinit();
    for (0..extra.capacity) |index| {
        try windows.map(0x0300_0000 + @as(u32, @intCast(index)) * 0x1000, 0x1000);
    }
    try std.testing.expectError(extra.Error.Full, windows.map(0x0400_0000, 0x1000));
}

test "disabling a window hides guest access while preserving backing bytes and overlap checks" {
    var windows: extra.Extra = .{};
    defer windows.deinit();
    try windows.map(0x0000_0000, 0x1000);
    windows.locateMut(0x0000_0004, 4).?.bytes[0] = 0x5A;

    try std.testing.expect(windows.setEnabled(0x0000_0000, false));
    try std.testing.expect(!windows.setEnabled(0x0000_0000, false));
    try std.testing.expect(windows.locate(0x0000_0004, 4) == null);
    try std.testing.expect(windows.locateMut(0x0000_0004, 4) == null);
    try std.testing.expectEqual(@as(u8, 0x5A), windows.locateRaw(0x0000_0004, 4).?.bytes[0]);
    try std.testing.expectError(extra.Error.Mapped, windows.map(0x0000_0000, 0x1000));

    try std.testing.expect(windows.setEnabled(0x0000_0000, true));
    try std.testing.expectEqual(@as(u8, 0x5A), windows.locate(0x0000_0004, 4).?.bytes[0]);
}
