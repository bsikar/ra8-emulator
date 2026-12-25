//! Best-effort ELF load sweep for architecturally UNPREDICTABLE Thumb encodings.
//!
//! Flags sites for objdump inspection without altering execution. Because linear
//! sweeps can match literal pools or data, each site counts runtime arrivals so
//! reports distinguish reached undefined instructions from inert data.
const std = @import("std");

const loaded_image = @import("loaded_image.zig");
const long_shift = @import("long_shift.zig");

pub const limits = struct {
    /// How many sites the report names before it stops listing them. The
    /// count is always exact; the list is for pointing objdump somewhere.
    pub const listed: usize = 6;

    /// How many sites are kept, and therefore watched for arrivals. Higher
    /// than `listed` on purpose: the list is what a reader wants to see,
    /// while every site kept here gets a hook and can prove whether it
    /// runs. Beyond this the count stays exact and the tail goes unwatched,
    /// which the report says rather than implying a silent zero.
    pub const watched: usize = 32;

    /// The low halfword of the first 32-bit Thumb encoding. Below this a
    /// halfword is a 16-bit instruction all by itself.
    const wide_floor: u16 = 0xE800;
};

/// One place in the image that carries an instruction the architecture
/// leaves undefined, with the encoding as it sits in the bytes.
pub const Site = struct {
    address: u32,
    encoding: u32,
    /// How many times the run reached this site. Zero means the sweep
    /// found the bytes and nothing executed them.
    runs: u32 = 0,
    /// Whether reaching this site should end the run. Off by default: the
    /// report's job is to say the run cannot be trusted, not to decide
    /// that for the reader. Turned on for every kept site by
    /// `Found.stopOnRun`, which is what `--stop-on-undefined` asks for.
    stop: bool = false,
};

/// What a sweep of one image found.
pub const Found = struct {
    count: usize = 0,
    sites: [limits.watched]Site = undefined,

    fn add(self: *Found, site: Site) void {
        if (self.count < limits.watched) self.sites[self.count] = site;
        self.count += 1;
    }

    /// Every site kept, which is what gets watched for arrivals.
    pub fn kept(self: *Found) []Site {
        return self.sites[0..@min(self.count, limits.watched)];
    }

    /// The sites actually listed in the report, which is every one of them
    /// until the list fills. `count` stays exact either way.
    pub fn listed(self: *const Found) []const Site {
        return self.sites[0..@min(self.count, limits.listed)];
    }

    /// How many of the kept sites the run actually reached.
    pub fn sitesRun(self: *const Found) usize {
        var total: usize = 0;
        for (self.sites[0..@min(self.count, limits.watched)]) |site| {
            if (site.runs > 0) total += 1;
        }
        return total;
    }

    /// Every arrival at every kept site, added up.
    pub fn arrivals(self: *const Found) u64 {
        var total: u64 = 0;
        for (self.sites[0..@min(self.count, limits.watched)]) |site| {
            total += site.runs;
        }
        return total;
    }

    /// Ask the run to end the first time it reaches any kept site.
    ///
    /// Only the kept sites can do this, because only they are watched. A
    /// site past the watch limit goes on being uncounted and cannot stop
    /// anything, which the report already says rather than implying a
    /// silent zero.
    pub fn stopOnRun(self: *Found) void {
        for (self.kept()) |*site| {
            site.stop = true;
        }
    }

    /// The site that ended the run, if one did.
    ///
    /// A run can reach several sites before the stop takes effect, since a
    /// core finishes the translated block it is in, so this names the
    /// first kept site that both asked to stop and was reached. Null means
    /// nothing stopped the run, whether because the flag was off or
    /// because no site was ever executed.
    pub fn stoppedAt(self: *const Found) ?Site {
        for (self.sites[0..@min(self.count, limits.watched)]) |site| {
            if (site.stop and site.runs > 0) return site;
        }
        return null;
    }
};

/// Is this halfword the first of a 32-bit Thumb instruction?
pub fn isWide(halfword: u16) bool {
    return halfword >= limits.wide_floor;
}

/// Does this 32-bit Thumb encoding name the program counter as the shifted
/// register operand of a data-processing instruction?
///
/// The class is `1110 101x xxxx xxxx  0xxx xxxx xxxx mmmm` (ARMv7-M A5.3.11,
/// data processing, shifted register). Rm is the low nibble of the second
/// halfword, and Rm = 15 is UNPREDICTABLE across the whole class: ORR, AND,
/// EOR, ADD, SUB, the lot. Bit 15 of the second halfword is zero on every
/// member, which is what keeps a coprocessor or branch encoding out.
///
/// Armv8.1-M long shifts (LSLL, LSRL, ASRL, and saturating forms) reuse part
/// of this space and are excluded (`src/chip/core/cpu/ops/long_shift*.zig`).
pub fn shiftedPc(first: u16, second: u16) bool {
    if (long_shift.decode(first, second) != null) return false;
    if (first >> 9 != 0b1110101) return false;
    if (second & 0x8000 != 0) return false;
    return (second & 0xF) == 0xF;
}

/// Sweep every executable segment of an image for undefined encodings.
pub fn sweep(image: loaded_image.Image) Found {
    var found = Found{};
    for (image.segments) |segment| {
        if (!segment.executable()) continue;
        sweepSegment(segment, &found);
    }
    return found;
}

/// One segment, stepped the way the core steps it: a wide encoding takes
/// four bytes and everything else takes two.
fn sweepSegment(segment: loaded_image.Segment, found: *Found) void {
    var at: usize = 0;
    while (at + 2 <= segment.bytes.len) {
        const first = std.mem.readInt(u16, segment.bytes[at..][0..2], .little);
        if (!isWide(first) or at + 4 > segment.bytes.len) {
            at += 2;
            continue;
        }
        const second = std.mem.readInt(u16, segment.bytes[at + 2 ..][0..2], .little);
        if (shiftedPc(first, second)) found.add(.{
            .address = segment.vaddr +% @as(u32, @intCast(at)),
            .encoding = @as(u32, first) << 16 | second,
        });
        at += 4;
    }
}

test "core undefined_ops isWide and shiftedPc classify 32-bit shifted-PC encodings" {
    try std.testing.expect(!isWide(0xBF00)); // 16-bit NOP
    try std.testing.expect(isWide(0xE800));
    try std.testing.expect(isWide(0xEA40));
    // ORR.W r0, r0, pc: hw1=0xEA40, hw2=0x000F -> shiftedPc = true
    try std.testing.expect(shiftedPc(0xEA40, 0x000F));
    // Rm != 15 -> false
    try std.testing.expect(!shiftedPc(0xEA40, 0x0001));
    // Bit 15 of second halfword set -> false
    try std.testing.expect(!shiftedPc(0xEA40, 0x800F));
    // Non-matching prefix -> false
    try std.testing.expect(!shiftedPc(0xF000, 0x000F));
}

test "core undefined_ops sweep caps kept/listed sites and tracks arrivals and stopOnRun" {
    // 35 consecutive shifted-PC encodings (4 bytes each) exceed watched (32) and listed (6).
    var code: [35 * 4]u8 = undefined;
    for (0..35) |i| {
        std.mem.writeInt(u16, code[i * 4 ..][0..2], 0xEA40, .little);
        std.mem.writeInt(u16, code[i * 4 + 2 ..][0..2], 0x000F, .little);
    }
    var ro_data = [_]u8{ 0x40, 0xEA, 0x0F, 0x00 };
    const segs = [_]loaded_image.Segment{
        .{ .vaddr = 0x2000_0000, .paddr = 0x2000_0000, .bytes = &ro_data, .memsz = ro_data.len, .flags = 4 },
        .{ .vaddr = 0x0200_0000, .paddr = 0x0200_0000, .bytes = &code, .memsz = code.len, .flags = 5 },
    };
    var found = sweep(.{ .segments = &segs, .maps = &.{}, .vector_base = 0x0200_0000 });
    try std.testing.expectEqual(@as(usize, 35), found.count);
    try std.testing.expectEqual(limits.watched, found.kept().len);
    try std.testing.expectEqual(limits.listed, found.listed().len);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), found.kept()[0].address);
    try std.testing.expectEqual(@as(u32, 0xEA40_000F), found.kept()[0].encoding);
    try std.testing.expectEqual(@as(usize, 0), found.sitesRun());
    try std.testing.expectEqual(@as(u64, 0), found.arrivals());
    try std.testing.expectEqual(@as(?Site, null), found.stoppedAt());

    found.kept()[1].runs = 3;
    found.kept()[2].runs = 2;
    try std.testing.expectEqual(@as(usize, 2), found.sitesRun());
    try std.testing.expectEqual(@as(u64, 5), found.arrivals());
    try std.testing.expectEqual(@as(?Site, null), found.stoppedAt());

    found.stopOnRun();
    const stopped = found.stoppedAt().?;
    try std.testing.expectEqual(@as(u32, 0x0200_0004), stopped.address);
}
