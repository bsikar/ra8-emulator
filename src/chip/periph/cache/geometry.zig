//! The cache geometry registers: what CTR and CCSIDR say the L1 caches are.
//!
//! These are Arm v8-M architectural registers in the PPB, not RA8D2
//! peripherals, so the references here are the Arm v8-M ARM rather than the
//! Hardware User's Manual. The PPB is plain RAM in this tree, and RAM starts
//! at zero, so both of these read as zero until something primes them. Zero
//! is not a harmless default for either:
//!
//!   CTR.DminLine[19:16] is the log2 of the smallest D-cache line in WORDS,
//!   and `ra8_cache_dcache_line_bytes` returns `4 << DminLine`. A zero field
//!   answers four bytes. Every by-address maintenance call then walks the
//!   range in four-byte steps: `ra8_cache_dcache_clean_by_addr` over a 4 KiB
//!   buffer writes DCCMVAC 1024 times instead of 128. The same number is what
//!   `ra8_hal/spi_b_dma.zig` rounds its DMA buffers up to, so a wrong line size
//!   also mis-sizes the cache-aligned staging it computes.
//!
//!   CCSIDR is the set/way geometry the whole-cache walk reads. The driver
//!   guards it: `internal_ra8_cache_setway_all` returns without writing
//!   anything when CCSIDR is all-zero or all-ones, calling that geometry
//!   unavailable.
//!
//! The line size is grounded: `ra8_hal/cache.zig` says outright that on the RA8D2's
//! Cortex-M85 CTR.DminLine reports 32 bytes. The set/way geometry is NOT: the
//! number of sets and ways of this part's L1 D-cache is in neither tree, and
//! inventing one would make the walk write a made-up number of maintenance
//! stores. So CCSIDR keeps the value the driver already reads as unavailable,
//! and the walk keeps declining, on purpose and in the open.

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

/// CCSIDR: the set/way geometry of whichever cache CSSELR selected.
pub const ccsidr = struct {
    /// NumSets[27:13], held as sets minus one.
    const sets_shift: u5 = 13;
    const sets_mask: u32 = 0x7FFF;
    /// Associativity[12:3], held as ways minus one.
    const assoc_shift: u5 = 3;
    const assoc_mask: u32 = 0x3FF;
    /// LineSize[2:0], log2 of the line in words, minus two.
    pub const line_shift: u5 = 0;
    pub const line_mask: u32 = 0x7;
    /// What the driver treats as no geometry at all, both spellings of it.
    pub const unavailable: u32 = 0;
    const unavailable_ones: u32 = 0xFFFF_FFFF;
};

/// CCR: the two cache enables the driver read-modify-writes.
pub const ccr = struct {
    /// DC[16]: L1 data cache enable.
    pub const dcache: u32 = 1 << 16;
    /// IC[17]: L1 instruction cache enable.
    pub const icache: u32 = 1 << 17;
    pub const both: u32 = dcache | icache;
};

/// The RA8D2's Cortex-M85 D-cache line, in bytes. `ra8_hal/cache.zig`:
/// "On the RA8D2's Cortex-M85 this is 32 bytes."
const dcache_line_bytes: u32 = 32;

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

/// What CTR reads as here: the grounded D-cache line, and the same value for
/// the I-cache line because the two are one line size on this core. Every
/// other CTR field reads zero, because nothing in either tree names them and
/// nothing in the driver reads them.
pub fn reportedCtr() u32 {
    const field = dminFor(dcache_line_bytes);
    return (field << ctr.dmin_shift) | (field << ctr.imin_shift);
}

/// Whether the driver's own guard would call this geometry unavailable and
/// walk nothing.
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

/// How many set/way stores a whole-cache walk of this geometry would make.
/// Zero when the guard declines it.
fn setWayStores(value: u32) u64 {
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
    try std.testing.expect(!geometry.unavailable(0x0001_0032));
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

test "the two CCR enables are distinct bits" {
    try std.testing.expectEqual(@as(u32, 1 << 16), geometry.ccr.dcache);
    try std.testing.expectEqual(@as(u32, 1 << 17), geometry.ccr.icache);
    try std.testing.expectEqual(geometry.ccr.dcache | geometry.ccr.icache, geometry.ccr.both);
}

test "rangeStores handles top-of-4GiB boundary and wraparound without underflow" {
    const t_ctr = geometry.reportedCtr();
    try std.testing.expectEqual(@as(u32, 1), geometry.rangeStores(t_ctr, 0xFFFF_FFE0, 32));
    try std.testing.expectEqual(@as(u32, 2), geometry.rangeStores(t_ctr, 0xFFFF_FFF0, 48));
}
