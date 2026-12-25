//! Formatting a blank card: solve the volume geometry for the card's own
//! size, then lay the metadata region out on it.
//!
//! dev builds a FAT volume in a fresh sparse host file behind `--sd-new`
//! (board_periph_sd_format.c). The card in this tree is the RAM-backed image
//! next door, so the same work lands in blocks instead of a file descriptor,
//! and the geometry solvers keep dev's shape. Five things that model does not
//! do:
//!
//! THE CLUSTER COUNT DECIDES THE TYPE. dev formats whatever it is asked for.
//! Its FAT16 solver doubles the cluster size until the count fits, and when
//! it runs out of cluster sizes it gives up and writes the BPB anyway, so a
//! large card comes back stamped "FAT16   " over more clusters than a 16-bit
//! FAT can address; the same routine writes "FAT32   " over a volume with far
//! too few. Either one is a card whose own cluster count contradicts the type
//! it declares, which is how a driver picks the wrong FAT width and walks off
//! the end of the table. Here the counts the specification fixes are checked
//! and a volume outside them is refused.
//!
//! A CARD TOO SMALL IS NOT FORMATTED. dev subtracts the reserved and root
//! regions from the sector count in unsigned arithmetic with no floor under
//! it, so a card smaller than its own metadata wraps and produces a BPB for a
//! volume that does not exist. Refused here.
//!
//! A FORMAT CLEARS WHAT WAS THERE. dev writes the boot sector and the head of
//! each FAT copy and nothing else. On a fresh sparse file that is enough; on
//! a card that already holds something it is not, and the rest of the FAT,
//! the root directory and the reserved region all survive the format, so the
//! volume mounts showing entries from the card before it. Here the whole
//! metadata region is given back first.
//!
//! A LABEL THAT DOES NOT FIT IS NOT A LABEL. dev pads at eleven bytes and
//! truncates anything longer in silence, and copies any byte at all into the
//! field, control characters included. Refused here; see sd_fat.zig.
//!
//! THE BACKUP IS A WHOLE BACKUP. dev copies the boot sector to the backup at
//! sector 6 and leaves the FSInfo that belongs with it unwritten, so a repair
//! falling back to the backup finds half a pair. Both are written here.
const std = @import("std");

const fat = @import("../fat.zig");
const image = @import("../image.zig");

/// The FAT widths this model formats. FAT12 is not one of them: nothing in
/// this tree reads a card small enough to need it.
pub const Kind = enum {
    fat16,
    fat32,

    /// The name as it arrives on the command line, or null. An unknown name
    /// is the caller's to refuse; nothing here picks a default.
    pub fn parse(name: []const u8) ?Kind {
        if (std.ascii.eqlIgnoreCase(name, "fat16")) return .fat16;
        if (std.ascii.eqlIgnoreCase(name, "fat32")) return .fat32;
        return null;
    }

    pub fn text(self: Kind) []const u8 {
        return switch (self) {
            .fat16 => "FAT16",
            .fat32 => "FAT32",
        };
    }
};

/// The numbers the format itself fixes, plus the two this model chooses.
pub const rule = struct {
    /// Two FAT copies, the count every consumer card ships with.
    pub const fats: u32 = 2;
    pub const root_entries: u32 = 512;
    pub const dir_entry_bytes: u32 = 32;
    pub const reserved_fat16: u32 = 1;
    pub const reserved_fat32: u32 = 32;
    pub const max_sectors_per_cluster: u32 = 64;
    /// The cluster counts that make a volume one width rather than another.
    pub const fat16_min_clusters: u32 = 4085;
    pub const fat16_max_clusters: u32 = 65524;
    pub const fat32_min_clusters: u32 = 65525;
    pub const fat32_max_clusters: u32 = 0x0FFF_FFF5;
    /// Above this the cluster size is doubled so the table stays bounded:
    /// 512K clusters is 2 MiB of FAT per copy. This model's own choice.
    pub const fat32_preferred_clusters: u32 = 512 * 1024;
};

/// The window the remedy search walks when a format is refused.
pub const search = struct {
    /// Card sizes arrive from the command line in whole megabytes, and a
    /// megabyte is a whole number of the 512 KiB units a CSD counts in, so
    /// every size named here is one the card can actually be resized to.
    pub const sectors_per_mib: u32 = 1024 * 1024 / 512;
    /// As far up as the search looks. Two terabytes is past anything this
    /// model will be handed and keeps the walk finite.
    pub const max_mib: u32 = 2 * 1024 * 1024;
};

pub const Error = error{
    CardTooSmall,
    TooFewClusters,
    TooManyClusters,
    BadLabel,
    WriteRefused,
};

/// What a format produced, for the end-of-run report.
pub const Volume = struct {
    kind: Kind,
    layout: fat.Layout,
    /// Blocks the card was holding in the metadata region, given back.
    cleared: u32,
};

/// Solve the geometry for a card of `total_sectors`, or say why this width
/// cannot describe it.
pub fn solve(kind: Kind, total_sectors: u32) Error!fat.Layout {
    return switch (kind) {
        .fat16 => solveFat16(total_sectors),
        .fat32 => solveFat32(total_sectors),
    };
}

/// Format the card the image holds and return what landed on it.
pub fn apply(img: *image.Image, kind: Kind, label: []const u8) Error!Volume {
    const layout = try solve(kind, img.capacity_blocks);
    const metadata = layout.reserved_sectors + rule.fats * layout.fat_sectors + layout.root_sectors;
    const cleared = img.zero(0, metadata - 1);
    switch (kind) {
        .fat16 => try writeFat16(img, layout, label),
        .fat32 => try writeFat32(img, layout, label),
    }
    return .{ .kind = kind, .layout = layout, .cleared = cleared };
}

/// A FAT16 volume: the boot sector, then the head of each FAT copy.
fn writeFat16(img: *image.Image, layout: fat.Layout, label: []const u8) Error!void {
    const boot = try fat.bootSector16(layout, rule.fats, label);
    try put(img, 0, &boot);
    try fatHeads(img, layout, fat.fatHead16());
}

/// A FAT32 volume: the boot sector, the FSInfo beside it, both again in the
/// backup pair, then the head of each FAT copy.
fn writeFat32(img: *image.Image, layout: fat.Layout, label: []const u8) Error!void {
    const boot = try fat.bootSector32(layout, rule.fats, label);
    const info = fat.fsInfoSector(layout.clusters);
    try put(img, 0, &boot);
    try put(img, fat.fsinfo_sector, &info);
    try put(img, fat.backup_sector, &boot);
    try put(img, fat.backup_sector + fat.fsinfo_sector, &info);
    try fatHeads(img, layout, fat.fatHead32());
}

fn fatHeads(img: *image.Image, layout: fat.Layout, head: fat.Sector) Error!void {
    var copy: u32 = 0;
    while (copy < rule.fats) : (copy += 1) {
        try put(img, layout.reserved_sectors + copy * layout.fat_sectors, &head);
    }
}

fn put(img: *image.Image, index: u32, block: *const image.Block) Error!void {
    if (!img.write(index, block)) return error.WriteRefused;
}

/// The sectors the fixed FAT16 root directory occupies.
fn rootSectors() u32 {
    const bytes: u32 = @intCast(fat.sector_bytes);
    return (rule.root_entries * rule.dir_entry_bytes + bytes - 1) / bytes;
}

/// FAT16 geometry: grow the cluster until the count fits under the 16-bit
/// ceiling, recomputing the table length each round because each depends on
/// the other. dev's loop, with the two ends of the range enforced.
fn solveFat16(total_sectors: u32) Error!fat.Layout {
    const root = rootSectors();
    const overhead = rule.reserved_fat16 + root;
    var spc: u32 = 1;
    while (true) {
        if (total_sectors <= overhead + rule.fats) return error.CardTooSmall;
        const usable = total_sectors - overhead;
        // 256 entries of two bytes fit a sector, one per cluster.
        const per_sector: u64 = 256 * @as(u64, spc) + rule.fats;
        const fat_sectors_u64 = (@as(u64, usable) + per_sector - 1) / per_sector;
        if (usable <= @as(u64, rule.fats) * fat_sectors_u64) return error.CardTooSmall;
        const fat_sectors: u32 = @intCast(fat_sectors_u64);
        const clusters = (usable - rule.fats * fat_sectors) / spc;
        if (clusters <= rule.fat16_max_clusters) {
            if (clusters < rule.fat16_min_clusters) return error.TooFewClusters;
            return .{
                .total_sectors = total_sectors,
                .sectors_per_cluster = spc,
                .reserved_sectors = rule.reserved_fat16,
                .fat_sectors = fat_sectors,
                .root_sectors = root,
                .clusters = clusters,
            };
        }
        if (spc >= rule.max_sectors_per_cluster) return error.TooManyClusters;
        spc *= 2;
    }
}

/// FAT32 geometry: the same shape, grown until the table is bounded rather
/// than until the count fits, since a 32-bit FAT has room to spare.
fn solveFat32(total_sectors: u32) Error!fat.Layout {
    var spc: u32 = 1;
    while (true) {
        if (total_sectors <= rule.reserved_fat32 + rule.fats) return error.CardTooSmall;
        const usable = total_sectors - rule.reserved_fat32;
        // 128 entries of four bytes fit a sector; the divisor is Microsoft's.
        const per_sector: u64 = 128 * @as(u64, spc) + 1;
        const fat_sectors_u64 = (@as(u64, usable) + per_sector - 1) / per_sector;
        if (usable <= @as(u64, rule.fats) * fat_sectors_u64) return error.CardTooSmall;
        const fat_sectors: u32 = @intCast(fat_sectors_u64);
        const clusters = (usable - rule.fats * fat_sectors) / spc;
        const bounded = clusters <= rule.fat32_preferred_clusters;
        if (bounded or spc >= rule.max_sectors_per_cluster) {
            if (clusters < rule.fat32_min_clusters) return error.TooFewClusters;
            if (clusters > rule.fat32_max_clusters) return error.TooManyClusters;
            return .{
                .total_sectors = total_sectors,
                .sectors_per_cluster = spc,
                .reserved_sectors = rule.reserved_fat32,
                .fat_sectors = fat_sectors,
                .root_sectors = 0,
                .clusters = clusters,
            };
        }
        spc *= 2;
    }
}

/// Whether a card of `mib` whole megabytes solves for `kind` at all.
fn works(kind: Kind, mib: u32) bool {
    if (solve(kind, mib *| search.sectors_per_mib)) |_| return true else |_| return false;
}

/// The smallest card, in whole megabytes, this model will format `kind` on.
///
/// Worth computing rather than stating: the floor is not a round number and
/// it moves with the reserved region, the FAT copies and the cluster count
/// the specification fixes. A FAT32 volume needs 65525 clusters before it
/// is allowed to call itself one, and at 512 bytes a cluster that is more
/// than the 32 MB card this model comes up with, which is exactly the
/// refusal a reader meets first.
///
/// Double until a size works, then halve in on the boundary. The search
/// leans on the two widths being solvable over one unbroken run of sizes,
/// which is what the solvers do: below the run the cluster count is short,
/// above it the table has outgrown its width. Null means nothing in the
/// window works, which is reported rather than guessed at.
pub fn smallestCardMib(kind: Kind) ?u32 {
    var hi: u32 = 1;
    while (!works(kind, hi)) {
        if (hi > search.max_mib) return null;
        hi *= 2;
    }
    var lo: u32 = hi / 2;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (works(kind, mid)) hi = mid else lo = mid;
    }
    return hi;
}

/// The largest card, in whole megabytes, this model will format `kind` on,
/// which is the answer to a FAT16 volume refused for having outgrown a
/// 16-bit table. Null means the search window never ran out, which is the
/// honest answer for FAT32: its ceiling is past anything worth naming.
///
/// Starts from the floor rather than from one megabyte, because the small
/// end of the range does not solve either and a walk upward from there
/// stops before it has begun.
pub fn largestCardMib(kind: Kind) ?u32 {
    var lo = smallestCardMib(kind) orelse return null;
    var hi = lo;
    while (works(kind, hi)) {
        if (hi > search.max_mib) return null;
        lo = hi;
        hi *= 2;
    }
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (works(kind, mid)) lo = mid else hi = mid;
    }
    return lo;
}

const megabyte_blocks: u32 = 1024 * 1024 / image.geometry.block_bytes;

fn card(megabytes: u32) image.Image {
    var img = image.Image.init(std.testing.allocator);
    std.debug.assert(img.resize(megabytes * megabyte_blocks));
    return img;
}

fn read16(sector: *const image.Block, at: usize) u16 {
    return std.mem.readInt(u16, sector[at..][0..2], .little);
}

fn read32(sector: *const image.Block, at: usize) u32 {
    return std.mem.readInt(u32, sector[at..][0..4], .little);
}

test "a width is named, never guessed" {
    try std.testing.expectEqual(Kind.fat16, Kind.parse("fat16").?);
    try std.testing.expectEqual(Kind.fat32, Kind.parse("FAT32").?);
    try std.testing.expect(Kind.parse("fat12") == null);
    try std.testing.expect(Kind.parse("") == null);
}

test "a 32 MiB card solves to a FAT16 volume inside the 16-bit range" {
    const layout = try solve(.fat16, 32 * megabyte_blocks);
    try std.testing.expectEqual(@as(u32, 32 * megabyte_blocks), layout.total_sectors);
    try std.testing.expectEqual(@as(u32, 1), layout.reserved_sectors);
    try std.testing.expectEqual(@as(u32, 32), layout.root_sectors);
    try std.testing.expect(layout.clusters >= rule.fat16_min_clusters);
    try std.testing.expect(layout.clusters <= rule.fat16_max_clusters);
    try std.testing.expect(layout.fat_sectors * 256 * layout.sectors_per_cluster >= layout.clusters);
}

test "the cluster grows until the count fits under the 16-bit ceiling" {
    const small = try solve(.fat16, 32 * megabyte_blocks);
    const big = try solve(.fat16, 512 * megabyte_blocks);
    try std.testing.expect(big.sectors_per_cluster > small.sectors_per_cluster);
    try std.testing.expect(big.clusters <= rule.fat16_max_clusters);
}

test "a card with more clusters than a 16-bit FAT can address is refused" {
    // dev caps the cluster size and writes the BPB anyway.
    try std.testing.expectError(
        error.TooManyClusters,
        solve(.fat16, 8 * 1024 * megabyte_blocks),
    );
}

test "a card with too few clusters for the width it was asked for is refused" {
    try std.testing.expectError(error.TooFewClusters, solve(.fat16, 2 * megabyte_blocks));
    try std.testing.expectError(error.TooFewClusters, solve(.fat32, 32 * megabyte_blocks));
}

test "a card smaller than its own metadata is refused, not wrapped around" {
    try std.testing.expectError(error.CardTooSmall, solve(.fat16, 16));
    try std.testing.expectError(error.CardTooSmall, solve(.fat32, 16));
}

test "a 64 MiB card solves to a FAT32 volume above the 32-bit floor" {
    const layout = try solve(.fat32, 64 * megabyte_blocks);
    try std.testing.expectEqual(@as(u32, 32), layout.reserved_sectors);
    try std.testing.expectEqual(@as(u32, 0), layout.root_sectors);
    try std.testing.expect(layout.clusters >= rule.fat32_min_clusters);
}

test "a formatted FAT16 card carries its boot sector and both FAT copies" {
    var img = card(32);
    defer img.deinit();
    const volume = try apply(&img, .fat16, "book");
    var block: image.Block = undefined;

    try std.testing.expect(img.read(0, &block));
    try std.testing.expectEqual(@as(u8, 0x55), block[510]);
    try std.testing.expectEqualSlices(u8, "FAT16   ", block[fat.offset16.fs_type..][0..8]);
    try std.testing.expectEqualSlices(u8, "BOOK       ", block[fat.offset16.label..][0..11]);

    try std.testing.expect(img.read(volume.layout.reserved_sectors, &block));
    try std.testing.expectEqual(@as(u16, 0xFFF8), read16(&block, 0));
    try std.testing.expect(img.read(volume.layout.reserved_sectors + volume.layout.fat_sectors, &block));
    try std.testing.expectEqual(@as(u16, 0xFFF8), read16(&block, 0));
}

test "a formatted FAT32 card carries the backup boot sector and its FSInfo" {
    var img = card(64);
    defer img.deinit();
    const volume = try apply(&img, .fat32, "library");
    var block: image.Block = undefined;

    try std.testing.expect(img.read(0, &block));
    try std.testing.expectEqualSlices(u8, "FAT32   ", block[fat.offset32.fs_type..][0..8]);
    try std.testing.expect(img.read(fat.fsinfo_sector, &block));
    try std.testing.expectEqual(fat.value.fsinfo_lead, read32(&block, fat.fsinfo_offset.lead));

    // The pair dev leaves half-written: the backup boot sector AND its FSInfo.
    try std.testing.expect(img.read(fat.backup_sector, &block));
    try std.testing.expectEqualSlices(u8, "FAT32   ", block[fat.offset32.fs_type..][0..8]);
    try std.testing.expect(img.read(fat.backup_sector + fat.fsinfo_sector, &block));
    try std.testing.expectEqual(fat.value.fsinfo_lead, read32(&block, fat.fsinfo_offset.lead));
    try std.testing.expectEqual(volume.layout.clusters - 1, read32(&block, fat.fsinfo_offset.free_clusters));
}

test "a format clears what the card was still holding in the metadata region" {
    var img = card(32);
    defer img.deinit();
    const junk: image.Block = @splat(0xA5);
    try std.testing.expect(img.write(3, &junk));
    try std.testing.expect(img.write(40, &junk));
    const beyond: u32 = 40_000;
    try std.testing.expect(img.write(beyond, &junk));

    const volume = try apply(&img, .fat16, "book");
    try std.testing.expect(volume.cleared >= 2);

    var block: image.Block = undefined;
    try std.testing.expect(img.read(3, &block));
    for (block) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expect(img.read(40, &block));
    for (block) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }

    // Past the metadata region a format changes nothing: the data area is the
    // volume's to hand out, not the formatter's to wipe.
    try std.testing.expect(img.read(beyond, &block));
    try std.testing.expectEqualSlices(u8, &junk, &block);
}

test "a bad label refuses the format and leaves the card alone" {
    var img = card(32);
    defer img.deinit();
    try std.testing.expectError(error.BadLabel, apply(&img, .fat16, "FAR TOO LONG"));
    var block: image.Block = undefined;
    try std.testing.expect(img.read(0, &block));
    for (block) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
}

test "a refused width writes nothing at all" {
    var img = card(32);
    defer img.deinit();
    try std.testing.expectError(error.TooFewClusters, apply(&img, .fat32, "ra8"));
    try std.testing.expectEqual(@as(usize, 0), img.held());
}

test "the default card is big enough for FAT32" {
    const mib = smallestCardMib(.fat32) orelse return error.TestExpectedSize;
    const default_mib = image.geometry.default_capacity_blocks / megabyte_blocks;
    try std.testing.expect(default_mib >= mib);
}

test "the smallest card the search names really does format" {
    inline for (.{ Kind.fat16, Kind.fat32 }) |kind| {
        const mib = smallestCardMib(kind) orelse return error.TestExpectedSize;
        _ = try solve(kind, mib * megabyte_blocks);
    }
}

test "one megabyte below the floor is refused" {
    inline for (.{ Kind.fat16, Kind.fat32 }) |kind| {
        const mib = smallestCardMib(kind) orelse return error.TestExpectedSize;
        if (mib > 1) {
            try std.testing.expectError(
                error.TooFewClusters,
                solve(kind, (mib - 1) * megabyte_blocks),
            );
        }
    }
}

test "a FAT16 card has a ceiling and the card above it is refused" {
    const mib = largestCardMib(.fat16) orelse return error.TestExpectedSize;
    _ = try solve(.fat16, mib * megabyte_blocks);
    try std.testing.expectError(
        error.TooManyClusters,
        solve(.fat16, (mib + 1) * megabyte_blocks),
    );
}

test "the default card formats as FAT16 and FAT32" {
    const blocks = image.geometry.default_capacity_blocks;
    _ = try solve(.fat32, blocks);
    _ = try solve(.fat16, blocks);
}

test "max u32 sector count solves FAT32 and rejects FAT16 without overflow" {
    const layout = try solve(.fat32, std.math.maxInt(u32));
    try std.testing.expect(layout.clusters >= rule.fat32_min_clusters);
    try std.testing.expectError(error.TooManyClusters, solve(.fat16, std.math.maxInt(u32)));
}
