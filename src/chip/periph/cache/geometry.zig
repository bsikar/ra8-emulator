//! The cache geometry registers: what CTR, CCSIDR, CSSELR, and MEMSYSCTL.MSCR
//! say the Cortex-M85 L1 caches are.
//!
//! These are Armv8.1-M architectural and Cortex-M85 implementation-defined
//! registers in the PPB (`0xE000_ED7C..0xE000_ED84`, `0xE001_E000`), not RA8
//! peripheral bus blocks. The PPB is plain RAM in this tree, so without priming
//! every register reads as zero:
//!
//!   CTR.DminLine[19:16] is log2 of the smallest D-cache line in words, and
//!   `ra8_hal` computes `4 << DminLine`. A zero field answers four bytes
//!   instead of 32 bytes.
//!
//!   CCSIDR holds the set/way geometry of whichever cache CSSELR selects:
//!   - L1 D-cache (CSSELR = 0): 16 KiB, 4-way, 128 sets, 32-byte lines.
//!   - L1 I-cache (CSSELR = 1): 16 KiB, 2-way, 256 sets, 32-byte lines.
//!   - Higher cache levels (CSSELR.Level > 0): absent (0 / unavailable).
//!   This matches `src/chip/core/part/map.zig` and `src/chip/core/timing/cache_model.zig`
//!   so `ra8_hal`'s `setwayAll()` walks the real 512 set/way lines.
//!
//!   MEMSYSCTL.MSCR (0xE001_E000) resets with ICACTIVE (bit 13) and DCACTIVE
//!   (bit 12) set (`0x3000`) on Cortex-M85 cores. Per Renesas TN-RA*-A0151B/E,
//!   both CCR.{IC,DC} and MSCR.{ICACTIVE,DCACTIVE} must be clear across a
//!   SYSC.VSCR voltage-scaling transition.

const std = @import("std");

/// Bytes in the 32-bit word CTR counts a line in.
pub const word_bytes: u32 = 4;

/// CTR: the cache line sizes, as log2 word counts.
pub const ctr = struct {
    /// DminLine[19:16]: smallest D-cache line, log2 words.
    const dmin_shift: u5 = 16;
    const dmin_mask: u32 = 0xF;
    /// IminLine[3:0]: smallest I-cache line, log2 words.
    const imin_shift: u5 = 0;
    const imin_mask: u32 = 0xF;
};

/// CSSELR: Cache Size Selection Register (`0xE000_ED84`).
pub const csselr = struct {
    /// InD[0]: 0 selects data/unified cache, 1 selects instruction cache.
    pub const ind: u32 = 1 << 0;
    /// Level[3:1]: cache level minus one (0 = L1).
    pub const level_shift: u5 = 1;
    pub const level_mask: u32 = 0x7;
    /// L1 D-cache selector (Level 0, Data).
    pub const dcache_l1: u32 = 0;
    /// L1 I-cache selector (Level 0, Instruction).
    pub const icache_l1: u32 = ind;
};

/// CCSIDR: the set/way geometry of whichever cache CSSELR selected.
pub const ccsidr = struct {
    /// NumSets[27:13], held as sets minus one.
    pub const sets_shift: u5 = 13;
    pub const sets_mask: u32 = 0x7FFF;
    /// Associativity[12:3], held as ways minus one.
    pub const assoc_shift: u5 = 3;
    pub const assoc_mask: u32 = 0x3FF;
    /// LineSize[2:0], log2 of the line in words, minus two.
    pub const line_shift: u5 = 0;
    pub const line_mask: u32 = 0x7;
    /// What the driver treats as no geometry at all, both spellings of it.
    pub const unavailable: u32 = 0;
    const unavailable_ones: u32 = 0xFFFF_FFFF;

    /// Cortex-M85 L1 D-cache: 16 KiB = 128 sets * 4 ways * 32-byte lines.
    pub const dcache_sets: u32 = 128;
    pub const dcache_ways: u32 = 4;
    pub const dcache: u32 = encodeCcsidr(dcache_sets, dcache_ways, dcache_line_bytes);

    /// Cortex-M85 L1 I-cache: 16 KiB = 256 sets * 2 ways * 32-byte lines.
    pub const icache_sets: u32 = 256;
    pub const icache_ways: u32 = 2;
    pub const icache: u32 = encodeCcsidr(icache_sets, icache_ways, dcache_line_bytes);
};

/// CCR: the two cache enables the driver read-modify-writes.
pub const ccr = struct {
    /// DC[16]: L1 data cache enable.
    pub const dcache: u32 = 1 << 16;
    /// IC[17]: L1 instruction cache enable.
    pub const icache: u32 = 1 << 17;
    pub const both: u32 = dcache | icache;
};

/// Cortex-M85 MEMSYSCTL.MSCR (`0xE001_E000`) cache-active gate bits.
pub const mscr = struct {
    /// DCACTIVE[12]: L1 D-cache lookup/allocation active gate (reset 1).
    pub const dcactive: u32 = 1 << 12;
    /// ICACTIVE[13]: L1 I-cache lookup/allocation active gate (reset 1).
    pub const icactive: u32 = 1 << 13;
    pub const cache_active_mask: u32 = dcactive | icactive;
    /// Architectural reset value on Cortex-M85 cores with L1 I/D caches.
    pub const reset: u32 = cache_active_mask;
};

/// The RA8D2/RA8P1/RA8E1 Cortex-M85 L1 cache line size, in bytes.
pub const dcache_line_bytes: u32 = 32;

/// Line size in bytes from a CTR value, the same arithmetic the driver does.
pub fn lineBytes(value: u32) u32 {
    return word_bytes << @intCast((value >> ctr.dmin_shift) & ctr.dmin_mask);
}

/// The DminLine field that reports a line of `bytes`. The inverse of
/// `lineBytes`, used to build the CTR this part should read as.
fn dminFor(bytes: u32) u32 {
    var words = bytes / word_bytes;
    var field: u32 = 0;
    while (words > 1) : (words >>= 1) {
        field += 1;
    }
    return field & ctr.dmin_mask;
}

/// Encode an Armv8-M CCSIDR word from set count, associativity, and line size.
pub fn encodeCcsidr(num_sets: u32, num_ways: u32, line_bytes: u32) u32 {
    const log2_words = dminFor(line_bytes);
    const line_field: u32 = if (log2_words >= 2) (log2_words - 2) & ccsidr.line_mask else 0;
    return (((num_sets - 1) & ccsidr.sets_mask) << ccsidr.sets_shift) |
        (((num_ways - 1) & ccsidr.assoc_mask) << ccsidr.assoc_shift) |
        (line_field << ccsidr.line_shift);
}

/// Dynamic CCSIDR answer for a CSSELR register value on Cortex-M85.
pub fn ccsidrFor(csselr_val: u32) u32 {
    const level = (csselr_val >> csselr.level_shift) & csselr.level_mask;
    if (level != 0) return ccsidr.unavailable;
    return if ((csselr_val & csselr.ind) != 0) ccsidr.icache else ccsidr.dcache;
}

/// What CTR reads as here: the 32-byte D-cache and I-cache line size.
pub fn reportedCtr() u32 {
    const field = dminFor(dcache_line_bytes);
    return (field << ctr.dmin_shift) | (field << ctr.imin_shift);
}

/// Whether the driver's own guard would call this geometry unavailable.
pub fn unavailable(value: u32) bool {
    return value == ccsidr.unavailable or value == ccsidr.unavailable_ones;
}

/// Sets in the selected cache. CCSIDR holds them minus one.
pub fn sets(value: u32) u32 {
    return ((value >> ccsidr.sets_shift) & ccsidr.sets_mask) + 1;
}

/// Ways in the selected cache. CCSIDR holds them minus one.
pub fn ways(value: u32) u32 {
    return ((value >> ccsidr.assoc_shift) & ccsidr.assoc_mask) + 1;
}

/// Line size in bytes decoded from a CCSIDR word (`1 << ((LineSize & 7) + 4)`).
pub fn ccsidrLineBytes(value: u32) u32 {
    return @as(u32, 1) << @intCast(((value >> ccsidr.line_shift) & ccsidr.line_mask) + 4);
}

/// Maintenance stores a whole-cache set/way walk would make against `value`.
pub fn setWayStores(value: u32) u64 {
    if (unavailable(value)) return 0;
    return @as(u64, sets(value)) * @as(u64, ways(value));
}

/// Maintenance stores a by-address operation makes over `size` bytes from
/// `at`, at the line size `value` reports: the count the driver's own span
/// arithmetic arrives at.
fn rangeStores(value: u32, at: u32, size: u32) u32 {
    if (size == 0) return 0;
    const line: u64 = lineBytes(value);
    const mask: u64 = line - 1;
    const start: u64 = @as(u64, at) & ~mask;
    const last: u64 = (@as(u64, at) + @as(u64, size) - 1) & ~mask;
    return @intCast(((last - start) / line) + 1);
}

const geometry = @This();

test "a zero CTR reports a four-byte line, which is the bug this exists for" {
    try std.testing.expectEqual(@as(u32, 4), geometry.lineBytes(0));
}

test "the primed CTR reports this core's 32-byte line" {
    try std.testing.expectEqual(@as(u32, 32), geometry.lineBytes(geometry.reportedCtr()));
}

test "DminLine is the log2 of the line in words" {
    try std.testing.expectEqual(@as(u32, 3), geometry.dminFor(32));
    try std.testing.expectEqual(@as(u32, 0), geometry.dminFor(4));
    try std.testing.expectEqual(@as(u32, 5), geometry.dminFor(128));
}

test "the reported CTR carries the same line size in both fields" {
    const value = geometry.reportedCtr();
    const dmin = (value >> geometry.ctr.dmin_shift) & geometry.ctr.dmin_mask;
    const imin = (value >> geometry.ctr.imin_shift) & geometry.ctr.imin_mask;
    try std.testing.expectEqual(dmin, imin);
}

test "a DminLine never reaches outside its own four bits" {
    try std.testing.expect(geometry.dminFor(4 << 20) <= geometry.ctr.dmin_mask);
    try std.testing.expect(geometry.dminFor(0x8000_0000) <= geometry.ctr.dmin_mask);
}

test "both spellings of an absent geometry are the driver's own guard" {
    try std.testing.expect(geometry.unavailable(0));
    try std.testing.expect(geometry.unavailable(0xFFFF_FFFF));
    try std.testing.expect(!geometry.unavailable(geometry.ccsidr.dcache));
    try std.testing.expect(!geometry.unavailable(geometry.ccsidr.icache));
}

test "Cortex-M85 L1 D-cache and I-cache CCSIDR match 16 KiB geometry" {
    const dc = geometry.ccsidrFor(geometry.csselr.dcache_l1);
    try std.testing.expectEqual(geometry.ccsidr.dcache, dc);
    try std.testing.expectEqual(@as(u32, 128), geometry.sets(dc));
    try std.testing.expectEqual(@as(u32, 4), geometry.ways(dc));
    try std.testing.expectEqual(@as(u32, 32), geometry.ccsidrLineBytes(dc));
    try std.testing.expectEqual(@as(u64, 512), geometry.setWayStores(dc));
    try std.testing.expectEqual(@as(u32, 16 * 1024), geometry.sets(dc) * geometry.ways(dc) * geometry.ccsidrLineBytes(dc));

    const ic = geometry.ccsidrFor(geometry.csselr.icache_l1);
    try std.testing.expectEqual(geometry.ccsidr.icache, ic);
    try std.testing.expectEqual(@as(u32, 256), geometry.sets(ic));
    try std.testing.expectEqual(@as(u32, 2), geometry.ways(ic));
    try std.testing.expectEqual(@as(u32, 32), geometry.ccsidrLineBytes(ic));
    try std.testing.expectEqual(@as(u64, 512), geometry.setWayStores(ic));
    try std.testing.expectEqual(@as(u32, 16 * 1024), geometry.sets(ic) * geometry.ways(ic) * geometry.ccsidrLineBytes(ic));

    // L2+ is not implemented on Cortex-M85 and reads as unavailable (0).
    try std.testing.expectEqual(geometry.ccsidr.unavailable, geometry.ccsidrFor(1 << geometry.csselr.level_shift));
    try std.testing.expectEqual(geometry.ccsidr.unavailable, geometry.ccsidrFor((1 << geometry.csselr.level_shift) | geometry.csselr.ind));
}

test "sets and ways are held minus one" {
    const value = (@as(u32, 255) << geometry.ccsidr.sets_shift) |
        (@as(u32, 3) << geometry.ccsidr.assoc_shift);
    try std.testing.expectEqual(@as(u32, 256), geometry.sets(value));
    try std.testing.expectEqual(@as(u32, 4), geometry.ways(value));
}

test "a walk over an absent geometry writes nothing" {
    try std.testing.expectEqual(@as(u64, 0), geometry.setWayStores(0));
    try std.testing.expectEqual(@as(u64, 0), geometry.setWayStores(0xFFFF_FFFF));
}

test "a walk over a real geometry writes one store per set per way" {
    const value = (@as(u32, 127) << geometry.ccsidr.sets_shift) |
        (@as(u32, 3) << geometry.ccsidr.assoc_shift);
    try std.testing.expectEqual(@as(u64, 512), geometry.setWayStores(value));
}

test "a range clean does eight times the stores at a four-byte line" {
    const wrong = geometry.rangeStores(0, 0x2200_0000, 4096);
    const right = geometry.rangeStores(geometry.reportedCtr(), 0x2200_0000, 4096);
    try std.testing.expectEqual(@as(u32, 1024), wrong);
    try std.testing.expectEqual(@as(u32, 128), right);
}

test "a range is rounded out to the lines that hold its ends" {
    const t_ctr = geometry.reportedCtr();
    try std.testing.expectEqual(@as(u32, 2), geometry.rangeStores(t_ctr, 0x2200_0010, 32));
    try std.testing.expectEqual(@as(u32, 1), geometry.rangeStores(t_ctr, 0x2200_0000, 32));
    try std.testing.expectEqual(@as(u32, 1), geometry.rangeStores(t_ctr, 0x2200_0000, 1));
}

test "an empty range is maintained with no stores at all" {
    try std.testing.expectEqual(@as(u32, 0), geometry.rangeStores(geometry.reportedCtr(), 0x2200_0000, 0));
}

test "the two CCR enables and MSCR cache-active bits are distinct" {
    try std.testing.expectEqual(@as(u32, 1 << 16), geometry.ccr.dcache);
    try std.testing.expectEqual(@as(u32, 1 << 17), geometry.ccr.icache);
    try std.testing.expectEqual(geometry.ccr.dcache | geometry.ccr.icache, geometry.ccr.both);
    try std.testing.expectEqual(@as(u32, 1 << 12), geometry.mscr.dcactive);
    try std.testing.expectEqual(@as(u32, 1 << 13), geometry.mscr.icactive);
    try std.testing.expectEqual(@as(u32, 0x3000), geometry.mscr.reset);
}

test "rangeStores handles top-of-4GiB boundary and wraparound without underflow" {
    const t_ctr = geometry.reportedCtr();
    try std.testing.expectEqual(@as(u32, 1), geometry.rangeStores(t_ctr, 0xFFFF_FFE0, 32));
    try std.testing.expectEqual(@as(u32, 2), geometry.rangeStores(t_ctr, 0xFFFF_FFF0, 48));
}
