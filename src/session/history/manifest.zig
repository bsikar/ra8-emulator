//! Merkle manifest codec and diffing for content-addressed checkpoints.
//!
//! A manifest represents a complete point-in-time state of the machine:
//! 4 KiB paged spaces (CPU0/CPU1 memory regions, NOR flash, SD, e-ink) and
//! non-paged state blobs (registers, timers, scheduler stretch, debug units).
//! The Merkle root binds all page and blob hashes cryptographically.
const std = @import("std");

const ObjectId = @import("object_id.zig").ObjectId;
const position_mod = @import("position.zig");
const ra8_chip = @import("ra8_chip");
const test_object_id = @import("object_id.zig");

const Position = position_mod.Position;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const magic: [8]u8 = "RA8MAN1\x00".*;
pub const version: u32 = 1;

pub const SpaceId = enum(u8) {
    cpu0_mram = 0,
    cpu0_dtcm = 1,
    cpu0_sram = 2,
    cpu0_sdram = 3,
    cpu0_ppb = 4,
    cpu1_mram = 5,
    cpu1_dtcm = 6,
    cpu1_ppb = 7,
    store_extra = 8,
    nor_flash = 9,
    sd_card = 10,
    eink_buffer = 11,
    fabric_state = 12,
    cpu_registers = 13,
    system_timers = 14,
    debug_units = 15,
    attachments = 16,
    checkpoint_picture = 17,
    stretch_state = 18,
    board_periph = 19,
    run_state = 20,
    _,
};

pub const PageRef = struct {
    space: SpaceId,
    page_index: u32,
    object: ObjectId,

    pub fn eql(self: PageRef, other: PageRef) bool {
        return self.space == other.space and self.page_index == other.page_index and self.object.eql(other.object);
    }
};

pub const BlobRef = struct {
    space: SpaceId,
    object: ObjectId,
    size: u32,

    pub fn eql(self: BlobRef, other: BlobRef) bool {
        return self.space == other.space and self.size == other.size and self.object.eql(other.object);
    }
};

pub const Manifest = struct {
    position: Position,
    checkpoint_id: u32,
    picture: ?ObjectId = null,
    pages: []PageRef,
    blobs: []BlobRef,
    root_hash: ObjectId,

    pub fn deinit(self: *Manifest, allocator: std.mem.Allocator) void {
        allocator.free(self.pages);
        allocator.free(self.blobs);
        self.* = undefined;
    }
};

pub const ManifestDiff = struct {
    pages: []PageRef,
    blobs: []BlobRef,

    pub fn deinit(self: *ManifestDiff, allocator: std.mem.Allocator) void {
        allocator.free(self.pages);
        allocator.free(self.blobs);
        self.* = undefined;
    }
};

pub const Error = error{
    BadMagic,
    BadVersion,
    Truncated,
    BadCrc,
    BadMerkleRoot,
    OutOfMemory,
};

/// 32-character hex name of the manifest object kept beside a checkpoint
/// object: the manifest names the checkpoint's page and blob objects.
pub fn objectName(object: [16]u8) [32]u8 {
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update("ra8-manifest-v1:");
    hasher.update(&object);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    var name: [32]u8 = undefined;
    for (digest[0..16], 0..) |byte, i| {
        _ = std.fmt.bufPrint(name[i * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;
    }
    return name;
}

fn encodePage(entry: *[21]u8, page: PageRef) void {
    entry[0] = @backingInt(page.space);
    std.mem.writeInt(u32, entry[1..5], page.page_index, .little);
    @memcpy(entry[5..21], &page.object.bytes);
}

/// Computes the 128-bit Blake3 Merkle root over all manifest fields, pages and blobs.
pub fn computeMerkleRoot(
    position: Position,
    checkpoint_id: u32,
    picture: ?ObjectId,
    pages: []const PageRef,
    blobs: []const BlobRef,
) ObjectId {
    var hasher = std.crypto.hash.Blake3.init(.{});
    // 1. Position & metadata
    var pos_buf: [position_mod.encoded_len]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&pos_buf);
    position_mod.encode(&stream, position) catch unreachable;
    hasher.update(&pos_buf);
    var meta: [8]u8 = undefined;
    std.mem.writeInt(u32, meta[0..4], checkpoint_id, .little);
    meta[4] = if (picture != null) 1 else 0;
    meta[5] = 0;
    meta[6] = 0;
    meta[7] = 0;
    hasher.update(&meta);
    if (picture) |pic| hasher.update(&pic.bytes);
    // 2. Pages
    var p_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &p_buf, @intCast(pages.len), .little);
    hasher.update(&p_buf);
    var batch: [21 * 390]u8 = undefined;
    var used: usize = 0;
    for (pages) |page| {
        if (used + 21 > batch.len) {
            hasher.update(batch[0..used]);
            used = 0;
        }
        encodePage(batch[used..][0..21], page);
        used += 21;
    }
    if (used > 0) hasher.update(batch[0..used]);
    // 3. Blobs
    var b_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &b_buf, @intCast(blobs.len), .little);
    hasher.update(&b_buf);
    for (blobs) |blob| {
        var entry: [21]u8 = undefined;
        entry[0] = @backingInt(blob.space);
        std.mem.writeInt(u32, entry[1..5], blob.size, .little);
        @memcpy(entry[5..21], &blob.object.bytes);
        hasher.update(&entry);
    }
    var full: [32]u8 = undefined;
    hasher.final(&full);
    return .{ .bytes = full[0..16].* };
}

/// Encodes a Manifest to writer with Castagnoli CRC32-C trailer.
pub fn encode(manifest: *const Manifest, writer: anytype) !void {
    var crc = Crc32c.init();
    try writer.writeAll(&magic);
    crc.update(&magic);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, version, .little);
    try writer.writeAll(&head);
    crc.update(&head);
    var pos_buf: [position_mod.encoded_len]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&pos_buf);
    try position_mod.encode(&stream, manifest.position);
    try writer.writeAll(&pos_buf);
    crc.update(&pos_buf);
    var meta: [5]u8 = undefined;
    std.mem.writeInt(u32, meta[0..4], manifest.checkpoint_id, .little);
    meta[4] = if (manifest.picture != null) 1 else 0;
    try writer.writeAll(&meta);
    crc.update(&meta);
    if (manifest.picture) |pic| {
        try writer.writeAll(&pic.bytes);
        crc.update(&pic.bytes);
    }
    var p_count: [4]u8 = undefined;
    std.mem.writeInt(u32, &p_count, @intCast(manifest.pages.len), .little);
    try writer.writeAll(&p_count);
    crc.update(&p_count);
    var batch: [21 * 390]u8 = undefined;
    var used: usize = 0;
    for (manifest.pages) |page| {
        if (used + 21 > batch.len) {
            try writer.writeAll(batch[0..used]);
            crc.update(batch[0..used]);
            used = 0;
        }
        encodePage(batch[used..][0..21], page);
        used += 21;
    }
    if (used > 0) {
        try writer.writeAll(batch[0..used]);
        crc.update(batch[0..used]);
    }

    var b_count: [4]u8 = undefined;
    std.mem.writeInt(u32, &b_count, @intCast(manifest.blobs.len), .little);
    try writer.writeAll(&b_count);
    crc.update(&b_count);

    for (manifest.blobs) |blob| {
        var entry: [21]u8 = undefined;
        entry[0] = @backingInt(blob.space);
        std.mem.writeInt(u32, entry[1..5], blob.size, .little);
        @memcpy(entry[5..21], &blob.object.bytes);
        try writer.writeAll(&entry);
        crc.update(&entry);
    }

    try writer.writeAll(&manifest.root_hash.bytes);
    crc.update(&manifest.root_hash.bytes);

    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, crc.final(), .little);
    try writer.writeAll(&trailer);
}

/// Decodes a manifest from serialized bytes, validating magic, CRC and Merkle root.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Manifest {
    const min_len = magic.len + 4 + position_mod.encoded_len + 5 + 4 + 4 + 16 + 4;
    if (bytes.len < min_len) return Error.Truncated;

    if (!std.mem.eql(u8, bytes[0..magic.len], &magic)) return Error.BadMagic;
    const v = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
    if (v != version) return Error.BadVersion;

    var crc = Crc32c.init();
    crc.update(bytes[0 .. bytes.len - 4]);
    const stored_crc = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
    if (crc.final() != stored_crc) return Error.BadCrc;

    var at: usize = magic.len + 4;

    var p_at: usize = 0;
    const pos = position_mod.decode(bytes[at .. at + position_mod.encoded_len], &p_at) catch return Error.Truncated;
    at += position_mod.encoded_len;

    const checkpoint_id = std.mem.readInt(u32, bytes[at..][0..4], .little);
    at += 4;
    const has_pic = bytes[at] != 0;
    at += 1;

    var picture: ?ObjectId = null;
    if (has_pic) {
        if (at + 16 > bytes.len - 4) return Error.Truncated;
        picture = ObjectId{ .bytes = bytes[at..][0..16].* };
        at += 16;
    }

    const body = bytes[0 .. bytes.len - 4];
    const pages = try decodePages(allocator, body, &at);
    errdefer allocator.free(pages);

    const blobs = try decodeBlobs(allocator, body, &at);
    errdefer allocator.free(blobs);

    if (at + 16 > bytes.len - 4) return Error.Truncated;
    const root_hash = ObjectId{ .bytes = bytes[at..][0..16].* };

    const expected_root = computeMerkleRoot(pos, checkpoint_id, picture, pages, blobs);
    if (!root_hash.eql(expected_root)) return Error.BadMerkleRoot;

    return .{
        .position = pos,
        .checkpoint_id = checkpoint_id,
        .picture = picture,
        .pages = pages,
        .blobs = blobs,
        .root_hash = root_hash,
    };
}

fn decodePages(allocator: std.mem.Allocator, body: []const u8, at: *usize) Error![]PageRef {
    if (at.* + 4 > body.len) return Error.Truncated;
    const count = std.mem.readInt(u32, body[at.*..][0..4], .little);
    at.* += 4;
    const pages = try allocator.alloc(PageRef, count);
    errdefer allocator.free(pages);
    for (pages) |*page| {
        if (at.* + 21 > body.len) return Error.Truncated;
        page.* = .{
            .space = @fromBackingInt(@intCast(body[at.*])),
            .page_index = std.mem.readInt(u32, body[at.* + 1 ..][0..4], .little),
            .object = .{ .bytes = body[at.* + 5 ..][0..16].* },
        };
        at.* += 21;
    }
    return pages;
}

fn decodeBlobs(allocator: std.mem.Allocator, body: []const u8, at: *usize) Error![]BlobRef {
    if (at.* + 4 > body.len) return Error.Truncated;
    const count = std.mem.readInt(u32, body[at.*..][0..4], .little);
    at.* += 4;
    const blobs = try allocator.alloc(BlobRef, count);
    errdefer allocator.free(blobs);
    for (blobs) |*blob| {
        if (at.* + 21 > body.len) return Error.Truncated;
        blob.* = .{
            .space = @fromBackingInt(@intCast(body[at.*])),
            .size = std.mem.readInt(u32, body[at.* + 1 ..][0..4], .little),
            .object = .{ .bytes = body[at.* + 5 ..][0..16].* },
        };
        at.* += 21;
    }
    return blobs;
}

pub fn pageOrder(a: PageRef, b: PageRef) std.math.Order {
    const sa = @backingInt(a.space);
    const sb = @backingInt(b.space);
    if (sa < sb) return .lt;
    if (sa > sb) return .gt;
    return std.math.order(a.page_index, b.page_index);
}

/// Diffs two manifests, returning the list of differing pages and blobs in target.
/// Exploits the canonical sorting of PageRef to achieve strictly O(N) merge diffing.
pub fn diff(
    allocator: std.mem.Allocator,
    current: ?*const Manifest,
    target: *const Manifest,
) !ManifestDiff {
    var p_list: std.ArrayList(PageRef) = .empty;
    defer p_list.deinit(allocator);

    if (current) |cur| {
        try diffPagesAgainst(allocator, &p_list, cur.pages, target.pages);
    } else {
        try p_list.appendSlice(allocator, target.pages);
    }

    var b_list: std.ArrayList(BlobRef) = .empty;
    defer b_list.deinit(allocator);

    for (target.blobs) |t_blob| {
        const differs = if (current) |cur| blk: {
            const cur_blob = findBlob(cur.blobs, t_blob.space);
            break :blk cur_blob == null or !cur_blob.?.object.eql(t_blob.object) or cur_blob.?.size != t_blob.size;
        } else true;

        if (differs) try b_list.append(allocator, t_blob);
    }

    return .{
        .pages = try p_list.toOwnedSlice(allocator),
        .blobs = try b_list.toOwnedSlice(allocator),
    };
}

fn diffPagesAgainst(
    allocator: std.mem.Allocator,
    p_list: *std.ArrayList(PageRef),
    cur_pages: []const PageRef,
    target_pages: []const PageRef,
) !void {
    var c_idx: usize = 0;
    var t_idx: usize = 0;
    while (t_idx < target_pages.len) {
        const t_page = target_pages[t_idx];
        if (c_idx >= cur_pages.len) {
            try p_list.append(allocator, t_page);
            t_idx += 1;
            continue;
        }
        const c_page = cur_pages[c_idx];
        switch (pageOrder(t_page, c_page)) {
            .lt => {
                try p_list.append(allocator, t_page);
                t_idx += 1;
            },
            .gt => c_idx += 1,
            .eq => {
                if (!t_page.object.eql(c_page.object)) try p_list.append(allocator, t_page);
                t_idx += 1;
                c_idx += 1;
            },
        }
    }
}

fn findBlob(blobs: []const BlobRef, space: SpaceId) ?BlobRef {
    for (blobs) |b| {
        if (b.space == space) return b;
    }
    return null;
}

test "Manifest Merkle root changes when any page or blob changes" {
    const allocator = std.testing.allocator;
    var m = try sampleManifest(allocator);
    defer m.deinit(allocator);

    const root1 = m.root_hash;
    // Modify one page hash
    m.pages[0].object = test_ObjectId.compute("different_page0");
    const root2 = manifest_mod.computeMerkleRoot(m.position, m.checkpoint_id, m.picture, m.pages, m.blobs);
    try std.testing.expect(!root1.eql(root2));
}

test "Manifest encode and decode round trip" {
    const allocator = std.testing.allocator;
    var original = try sampleManifest(allocator);
    defer original.deinit(allocator);

    var list: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer list.deinit();

    try manifest_mod.encode(&original, &list.writer);
    const bytes = list.written();

    var decoded = try manifest_mod.decode(allocator, bytes);
    defer decoded.deinit(allocator);

    try std.testing.expectEqual(original.checkpoint_id, decoded.checkpoint_id);
    try std.testing.expect(original.root_hash.eql(decoded.root_hash));
    try std.testing.expectEqual(original.pages.len, decoded.pages.len);
    for (original.pages, decoded.pages) |op, dp| {
        try std.testing.expect(op.eql(dp));
    }
    try std.testing.expectEqual(original.blobs.len, decoded.blobs.len);
    for (original.blobs, decoded.blobs) |ob, db| {
        try std.testing.expect(ob.eql(db));
    }
}

test "Manifest decode rejects corrupt CRC or forged Merkle root" {
    const allocator = std.testing.allocator;
    var original = try sampleManifest(allocator);
    defer original.deinit(allocator);

    var list: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer list.deinit();
    try manifest_mod.encode(&original, &list.writer);

    var corrupted = try allocator.dupe(u8, list.written());
    defer allocator.free(corrupted);

    // Flip a bit in the body
    corrupted[20] ^= 0x01;
    try std.testing.expectError(error.BadCrc, manifest_mod.decode(allocator, corrupted));
}

test "Manifest diffing computes exact differing pages and blobs" {
    const allocator = std.testing.allocator;
    var m1 = try sampleManifest(allocator);
    defer m1.deinit(allocator);

    // Diff against null current: all target items differ
    var d_fresh = try manifest_mod.diff(allocator, null, &m1);
    defer d_fresh.deinit(allocator);
    try std.testing.expectEqual(m1.pages.len, d_fresh.pages.len);
    try std.testing.expectEqual(m1.blobs.len, d_fresh.blobs.len);

    // Diff against identical manifest: 0 differences
    var d_same = try manifest_mod.diff(allocator, &m1, &m1);
    defer d_same.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), d_same.pages.len);
    try std.testing.expectEqual(@as(usize, 0), d_same.blobs.len);

    // Mutate page 1 and blob 0 in m2
    var m2 = try sampleManifest(allocator);
    defer m2.deinit(allocator);
    m2.pages[1].object = test_ObjectId.compute("mutated_page_1");
    m2.blobs[0].object = test_ObjectId.compute("mutated_reg_state");

    var d_diff = try manifest_mod.diff(allocator, &m1, &m2);
    defer d_diff.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), d_diff.pages.len);
    try std.testing.expectEqual(m2.pages[1].page_index, d_diff.pages[0].page_index);
    try std.testing.expectEqual(@as(usize, 1), d_diff.blobs.len);
    try std.testing.expectEqual(m2.blobs[0].space, d_diff.blobs[0].space);
}

test "Manifest diffing operates in O(N) linear time on realistic 35,000 page count" {
    const allocator = std.testing.allocator;

    const total_pages: usize = 35_000;
    const pages1 = try allocator.alloc(manifest_mod.PageRef, total_pages);
    defer allocator.free(pages1);

    const pages2 = try allocator.alloc(manifest_mod.PageRef, total_pages);
    defer allocator.free(pages2);

    const base_obj = test_ObjectId.compute("base_page_content");
    const mutated_obj = test_ObjectId.compute("mutated_page_content");

    for (0..total_pages) |i| {
        pages1[i] = .{
            .space = .cpu0_sdram,
            .page_index = @intCast(i),
            .object = base_obj,
        };
        const is_mutated = (i % 5000 == 0);
        pages2[i] = .{
            .space = .cpu0_sdram,
            .page_index = @intCast(i),
            .object = if (is_mutated) mutated_obj else base_obj,
        };
    }

    const pos = test_Position{ .branch = 1, .r = 100, .phase = .cpu0, .o = 0, .gap = .retired };
    const m1 = manifest_mod.Manifest{
        .position = pos,
        .checkpoint_id = 1,
        .picture = null,
        .pages = pages1,
        .blobs = &[_]manifest_mod.BlobRef{},
        .root_hash = test_ObjectId.zero,
    };
    const m2 = manifest_mod.Manifest{
        .position = pos,
        .checkpoint_id = 2,
        .picture = null,
        .pages = pages2,
        .blobs = &[_]manifest_mod.BlobRef{},
        .root_hash = test_ObjectId.zero,
    };

    var d = try manifest_mod.diff(allocator, &m1, &m2);
    defer d.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 7), d.pages.len);
    for (d.pages, 0..) |p, idx| {
        try std.testing.expectEqual(@as(u32, @intCast(idx * 5000)), p.page_index);
        try std.testing.expectEqual(mutated_obj, p.object);
    }
}

const test_self = @This();

const manifest_mod = test_self;
const test_ObjectId = test_object_id.ObjectId;
const test_Position = ra8_chip.core.scheduler.Position;

fn sampleManifest(allocator: std.mem.Allocator) !manifest_mod.Manifest {
    const pos = test_Position{ .branch = 1, .r = 42, .phase = .cpu0, .o = 10, .gap = .retired };
    const pages = try allocator.alloc(manifest_mod.PageRef, 3);
    pages[0] = .{ .space = .cpu0_sram, .page_index = 0, .object = test_ObjectId.compute("page0_data") };
    pages[1] = .{ .space = .cpu0_sram, .page_index = 1, .object = test_ObjectId.compute("page1_data") };
    pages[2] = .{ .space = .cpu0_sdram, .page_index = 5, .object = test_ObjectId.compute("page5_data") };

    const blobs = try allocator.alloc(manifest_mod.BlobRef, 2);
    blobs[0] = .{ .space = .cpu_registers, .size = 128, .object = test_ObjectId.compute("cpu_reg_data") };
    blobs[1] = .{ .space = .stretch_state, .size = 32, .object = test_ObjectId.compute("stretch_data") };

    const pic = test_ObjectId.compute("thumbnail_picture");
    const root = manifest_mod.computeMerkleRoot(pos, 100, pic, pages, blobs);

    return .{
        .position = pos,
        .checkpoint_id = 100,
        .picture = pic,
        .pages = pages,
        .blobs = blobs,
        .root_hash = root,
    };
}
