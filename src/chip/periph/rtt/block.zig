//! The SEGGER RTT control block, as a debug probe reads it out of target RAM.
//!
//! RTT is not a peripheral: it is a ring buffer the firmware puts in RAM and a
//! J-Link drains over SWD. The probe finds it by scanning target RAM for the
//! ten-byte ID the block begins with, then reads the up-buffer descriptors
//! that follow. This file is that vocabulary, and the sanity checks that
//! decide whether a candidate is a live block or ten bytes that happened to
//! spell the ID; the scanning and draining live in rtt.zig.
//!
//! Enforces that the RTT ring lies strictly in RAM; see `check`.
const std = @import("std");

const memmap = @import("../../core/memmap.zig");

const chip_root = @import("../../root.zig");

/// The ID a block begins with. Spelled as bytes rather than a string literal
/// for the reason the firmware writes it a byte at a time: this tool's own
/// constant pool must never be mistaken for a control block.
pub const id = [_]u8{ 'S', 'E', 'G', 'G', 'E', 'R', ' ', 'R', 'T', 'T' };

/// Field offsets in the 32-bit target layout (SEGGER_RTT.h): `char id[16]`,
/// `u32 max_up`, `u32 max_down`, then `max_up` up-buffer descriptors of
/// `{ const char *name; u8 *buf; u32 size; u32 write; u32 read; u32 flags }`.
pub const layout = struct {
    pub const max_up: u32 = 16;
    pub const max_down: u32 = 20;
    pub const up0: u32 = 24;
    pub const desc_name: u32 = 0;
    pub const desc_buf: u32 = 4;
    pub const desc_size: u32 = 8;
    pub const desc_write: u32 = 12;
    pub const desc_read: u32 = 16;
    pub const desc_flags: u32 = 20;
    pub const desc_size_bytes: u32 = 24;
};

/// What the model refuses to believe. A block still being built by
/// `SEGGER_RTT_Init` fails one of these and is simply re-tried later.
pub const limits = struct {
    /// More up-buffers than this is garbage, not a channel list.
    pub const max_up: u32 = 16;
    /// A ring bigger than this is a pointer, not a size.
    pub const ring: u32 = 1024 * 1024;
};

/// Up-buffer 0 as it stands this tick.
pub fn down0Offset(max_up_count: u32) u32 {
    return layout.up0 + max_up_count * layout.desc_size_bytes;
}

pub const Down = Up;

pub const Up = struct {
    buf: u32,
    size: u32,
    write: u32,
    read: u32,

    /// Bytes the firmware has written and the probe has not taken yet.
    pub fn pending(self: Up) u32 {
        if (self.size == 0 or self.read >= self.size or self.write >= self.size) return 0;
        if (self.write >= self.read) return self.write - self.read;
        return (self.size - self.read) + self.write;
    }

    /// The run of bytes readable without wrapping, given a drain of `want`.
    pub fn firstRun(self: Up, want: u32) u32 {
        if (self.read >= self.size) return 0;
        const to_end = self.size - self.read;
        return if (to_end < want) to_end else want;
    }

    pub fn freeSpace(self: Up) u32 {
        if (self.size <= 1 or self.read >= self.size or self.write >= self.size) return 0;
        return (self.size - 1) - self.pending();
    }
};

/// Why a candidate is not a block worth draining.
pub const Reject = enum {
    no_up_buffer,
    too_many_up_buffers,
    empty_ring,
    huge_ring,
    offset_past_ring,
    ring_off_ram,
};

/// The checks a probe makes before it trusts a ring, plus the RAM one.
///
/// The RAM one is `memmap.debugHolds`, every region the loader maps as RAM,
/// and not the one window the scan happens to search. A probe follows the
/// storage pointer out of a block it has already found, so where the ring
/// sits is a question about what the debug port can reach, not about where
/// it was worth looking for the block. dev makes no such check at all and
/// follows the pointer into the peripheral window.
pub fn check(max_up_count: u32, up: Up) ?Reject {
    if (max_up_count == 0) return .no_up_buffer;
    if (max_up_count > limits.max_up) return .too_many_up_buffers;
    if (up.buf == 0 or up.size == 0) return .empty_ring;
    if (up.size > limits.ring) return .huge_ring;
    if (up.write >= up.size or up.read >= up.size) return .offset_past_ring;
    if (!memmap.debugHolds(up.buf, up.size)) return .ring_off_ram;
    return null;
}

/// True when the bytes at `at` begin a control block.
pub fn idAt(bytes: []const u8, at: usize) bool {
    if (at > bytes.len or bytes.len - at < id.len) return false;
    return std.mem.eql(u8, bytes[at..][0..id.len], &id);
}

const block = @This();

const test_memmap = chip_root.core.memmap;

fn test_up(buf: u32, size: u32, write: u32, read: u32) block.Up {
    return .{ .buf = buf, .size = size, .write = write, .read = read };
}

test "pending counts forward without a wrap" {
    try std.testing.expectEqual(@as(u32, 20), test_up(0x2200_0000, 64, 30, 10).pending());
}

test "pending counts around the wrap" {
    try std.testing.expectEqual(@as(u32, 14), test_up(0x2200_0000, 64, 4, 54).pending());
}

test "pending is zero when the offsets meet" {
    try std.testing.expectEqual(@as(u32, 0), test_up(0x2200_0000, 64, 7, 7).pending());
}

test "the first run stops at the end of the ring" {
    try std.testing.expectEqual(@as(u32, 10), test_up(0x2200_0000, 64, 4, 54).firstRun(14));
}

test "the first run is the whole ask when it fits" {
    try std.testing.expectEqual(@as(u32, 20), test_up(0x2200_0000, 64, 30, 10).firstRun(20));
}

test "a live descriptor passes" {
    try std.testing.expectEqual(@as(?block.Reject, null), block.check(1, test_up(0x2200_1000, 64, 30, 10)));
}

test "no up-buffer is refused" {
    try std.testing.expectEqual(block.Reject.no_up_buffer, block.check(0, test_up(0x2200_1000, 64, 0, 0)).?);
}

test "an absurd up-buffer count is refused" {
    try std.testing.expectEqual(block.Reject.too_many_up_buffers, block.check(4096, test_up(0x2200_1000, 64, 0, 0)).?);
}

test "a null ring pointer is refused" {
    try std.testing.expectEqual(block.Reject.empty_ring, block.check(1, test_up(0, 64, 0, 0)).?);
}

test "a zero-length ring is refused" {
    try std.testing.expectEqual(block.Reject.empty_ring, block.check(1, test_up(0x2200_1000, 0, 0, 0)).?);
}

test "a ring bigger than the cap is refused" {
    try std.testing.expectEqual(block.Reject.huge_ring, block.check(1, test_up(0x2200_1000, 1 << 21, 0, 0)).?);
}

test "an offset past the ring is refused" {
    try std.testing.expectEqual(block.Reject.offset_past_ring, block.check(1, test_up(0x2200_1000, 64, 64, 0)).?);
}

test "a ring outside RAM is refused, which dev does not check" {
    try std.testing.expectEqual(block.Reject.ring_off_ram, block.check(1, test_up(0x4000_0000, 64, 0, 0)).?);
}

test "a ring running off the end of RAM is refused" {
    const straddling = test_memmap.sram_end - 0x20;
    try std.testing.expectEqual(block.Reject.ring_off_ram, block.check(1, test_up(straddling, 4096, 0, 0)).?);
}

test "RAM holds a span that ends exactly at the end of a window" {
    try std.testing.expect(test_memmap.debugHolds(test_memmap.sram_end - 0x100, 0x100));
}

test "RAM holds nothing of zero length" {
    try std.testing.expect(!test_memmap.debugHolds(0x2200_0000, 0));
}

test "a ring in the DTCM is taken, the scan window is not the ring rule" {
    try std.testing.expectEqual(@as(?block.Reject, null), block.check(1, test_up(0x2000_0100, 128, 0, 0)));
}

test "a ring in the external SDRAM is taken" {
    try std.testing.expectEqual(@as(?block.Reject, null), block.check(1, test_up(0x6800_0000, 1024, 0, 0)));
}

test "a ring in the Non-secure SDRAM alias is taken" {
    try std.testing.expectEqual(@as(?block.Reject, null), block.check(1, test_up(0x7800_0000, 1024, 0, 0)));
}

test "a ring straddling the end of the DTCM is still refused" {
    try std.testing.expectEqual(block.Reject.ring_off_ram, block.check(1, test_up(0x2000_FFE0, 4096, 0, 0)).?);
}

test "the id matches only where it is spelled" {
    const bytes = "..SEGGER RTT..";
    try std.testing.expect(block.idAt(bytes, 2));
    try std.testing.expect(!block.idAt(bytes, 1));
    try std.testing.expect(!block.idAt(bytes, 13));
}

test "pending, firstRun, and idAt guard out-of-range offsets without overflow" {
    try std.testing.expectEqual(@as(u32, 0), test_up(0x2200_0000, 0, 0, 0).pending());
    try std.testing.expectEqual(@as(u32, 0), test_up(0x2200_0000, 64, 4, 80).pending());
    try std.testing.expectEqual(@as(u32, 0), test_up(0x2200_0000, 64, 80, 4).pending());
    try std.testing.expectEqual(@as(u32, 0), test_up(0x2200_0000, 64, 4, 80).firstRun(16));
    try std.testing.expect(!block.idAt("SEGGER RTT", std.math.maxInt(usize)));
}
