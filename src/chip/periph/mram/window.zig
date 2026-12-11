//! The extra-MRAM option-setting sub-windows as memory the firmware can read.
//!
//! HUM Ch 59.7.4.5 Table 59.15 pp 3592-3593 defines three sparse Extra-MRAM
//! option-setting sub-windows inside 0x02E0_7600..0x02E1_79FF:
//! - 0x02E0_7600..0x02E0_76FF: FSBLCTRL0..2, SAMR/SACC, General Purpose OTP
//! - 0x02E1_7700..0x02E1_77FF: PBPS_SEC and PBPS (NS alias 0x12E1_7780..0x12E1_77FF)
//! - 0x02E1_7900..0x02E1_79FF: POFSPS, REVOKE, ZHUK, ARCLS/ARCCS, Reserved OTP
//!
//! Intervening gaps (0x02E0_7700..0x02E1_76FF and 0x02E1_7800..0x02E1_78FF)
//! and surrounding padding are unmapped on EK-RA8D2 silicon and fault on CPU
//! access. Only the three Table 59.15 sub-windows are mapped and filled with
//! the erased value (0xFF).
//!
//! Images link option-setting segments into these sub-windows (0x02E0_7600 and
//! 0x02E1_7700..0x02E1_7924 in the firmware corpus), so attachment and loading
//! cooperate in either order: a sub-window already mapped is preserved, and the
//! loader claims option-window pages without mapping unmapped gaps.
const std = @import("std");

const cells = @import("otp.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig");

pub const page: u32 = 0x1000;

pub const Subwindow = struct {
    base: u32,
    size: u32,

    pub fn end(self: Subwindow) u32 {
        return self.base + self.size;
    }

    pub fn contains(self: Subwindow, address: u32) bool {
        return address >= self.base and address < self.end();
    }

    pub fn overlaps(self: Subwindow, base: u32, size: u32) bool {
        if (size == 0) return false;
        return base < self.end() and self.base < @as(u64, base) + size;
    }
};

/// Mapped Extra-MRAM sub-windows per HUM Ch 59 Table 59.15.
pub const subwindows = [_]Subwindow{
    .{ .base = 0x02E0_7600, .size = 0x100 },
    .{ .base = 0x02E1_7700, .size = 0x100 },
    .{ .base = 0x02E1_7900, .size = 0x100 },
};

const max_subwindow_size: usize = 0x100;

/// The page-aligned outer span covering every Extra-MRAM sub-window and the
/// unmapped gaps between them.
pub const span = struct {
    pub const base: u32 = cells.window.lo & ~(page - 1);
    pub const end: u32 = (cells.window.hi + page) & ~(page - 1);
    pub const size: u32 = end - base;
};

/// Whether `address` (after folding the Non-Secure PBPS alias) falls inside
/// one of the mapped Extra-MRAM sub-windows.
pub fn isMapped(address: u32) bool {
    const target = cells.window.canonical(address);
    for (subwindows) |sub| {
        if (sub.contains(target)) return true;
    }
    return false;
}

/// Whether `[base, base + size)` overlaps any mapped Extra-MRAM sub-window.
pub fn overlapsMapped(base: u32, size: u32) bool {
    for (subwindows) |sub| {
        if (sub.overlaps(base, size)) return true;
    }
    return false;
}

/// Whether `[base, base + size)` overlaps the outer Extra-MRAM page span.
pub fn overlapsSpan(base: u32, size: usize) bool {
    if (size == 0) return false;
    return base < span.end and span.base < @as(u64, base) + size;
}

/// Whether a range lies wholly inside the outer Extra-MRAM page span.
pub fn covers(base: u32, size: u32) bool {
    if (base < span.base) return false;
    return @as(u64, base) + size <= span.end;
}

/// The image loader's half: a range inside the outer Extra-MRAM span is
/// claimed here so unmapped gap pages are never mapped as RAM. Overlapping
/// Table 59.15 sub-windows are mapped and filled with the erased value if
/// attach has not mapped them yet. Returns false outside the Extra-MRAM span.
pub fn claim(machine: Guest.Guest, base: u32, size: u32) bool {
    if (!covers(base, size)) return false;
    for (subwindows) |sub| {
        if (!sub.overlaps(base, size)) continue;
        _ = mapSubwindow(machine, sub) catch false;
    }
    return true;
}

/// Program an ELF load segment overlapping the Extra-MRAM span. Bytes inside
/// mapped sub-windows are written via `Guest.program`; zero-filled linker
/// padding across unmapped inter-subwindow gaps is skipped. Rejects segments
/// that touch no mapped sub-window or carry non-zero bytes in an unmapped gap.
pub fn programSegment(machine: Guest.Guest, paddr: u32, bytes: []const u8) Guest.Error!void {
    if (bytes.len == 0) return;
    const seg_start: u64 = paddr;
    const seg_end: u64 = seg_start + bytes.len;
    var cursor: u64 = seg_start;
    var mapped_any = false;

    for (subwindows) |sub| {
        const sub_start: u64 = sub.base;
        const sub_end: u64 = sub.end();
        if (sub_end <= cursor) continue;
        if (sub_start >= seg_end) break;

        if (cursor < sub_start) {
            const gap_lo: usize = @intCast(cursor - seg_start);
            const gap_hi: usize = @intCast(sub_start - seg_start);
            if (!std.mem.allEqual(u8, bytes[gap_lo..gap_hi], 0)) return Guest.Error.Unmapped;
            cursor = sub_start;
        }

        const chunk_end: u64 = @min(seg_end, sub_end);
        const lo: usize = @intCast(cursor - seg_start);
        const hi: usize = @intCast(chunk_end - seg_start);
        try machine.program(@intCast(cursor), bytes[lo..hi]);
        mapped_any = true;
        cursor = chunk_end;
    }

    if (cursor < seg_end) {
        const tail_lo: usize = @intCast(cursor - seg_start);
        if (!std.mem.allEqual(u8, bytes[tail_lo..], 0)) return Guest.Error.Unmapped;
    }
    if (!mapped_any) return Guest.Error.Unmapped;
}

/// Map each Table 59.15 sub-window that is not mapped yet and fill it with the
/// erased value. A sub-window something already mapped keeps its bytes.
/// Returns how many sub-windows were newly mapped.
pub fn map(machine: Guest.Guest) Guest.Error!u32 {
    var mapped: u32 = 0;
    for (subwindows) |sub| {
        if (try mapSubwindow(machine, sub)) mapped += 1;
    }
    return mapped;
}

fn mapSubwindow(machine: Guest.Guest, sub: Subwindow) Guest.Error!bool {
    const erased = @as([max_subwindow_size]u8, @splat(cells.window.erased));
    machine.map(sub.base, sub.size) catch return false;
    try machine.write(sub.base, erased[0..sub.size]);
    return true;
}
