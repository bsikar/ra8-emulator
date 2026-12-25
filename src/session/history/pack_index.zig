//! Pure index layout and lookup for pack files, with sorted binary search
//! and XxHash3-64 prefilter check. Equal prefilter never implies equal identity.
//! Also provides crash recovery index rebuilding from raw pack bytes.
const std = @import("std");

const ObjectId = @import("object_id.zig").ObjectId;
const pack_mod = @import("pack.zig");
const test_object_id = @import("object_id.zig");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const magic: [8]u8 = "RA8PIDX1".*;
const trailer_magic: [4]u8 = "EDPX".*;
pub const version: u32 = 1;
pub const header_len: usize = 32;
pub const entry_len: usize = 40;
const trailer_len: usize = 8;

pub const Error = error{
    BadMagic,
    BadVersion,
    TruncatedIndex,
    BadCrc,
    NotSorted,
    CorruptPack,
    OutOfMemory,
};

pub const Entry = struct {
    object_id: ObjectId,
    xxh3_prefilter: u64,
    pack_offset: u64,
    compressed_len: u32,
    uncompressed_len: u32,

    pub fn order(context: void, a: Entry, b: Entry) bool {
        _ = context;
        return a.object_id.order(b.object_id) == .lt;
    }
};

pub const Index = struct {
    pack_id: u32,
    entries: []Entry,

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        self.* = undefined;
    }

    /// Fast lookup by ObjectId using binary search.
    pub fn lookup(self: *const Index, id: ObjectId) ?Entry {
        var low: usize = 0;
        var high: usize = self.entries.len;

        while (low < high) {
            const mid = low + (high - low) / 2;
            const entry = &self.entries[mid];
            const ord = id.order(entry.object_id);

            switch (ord) {
                .eq => return entry.*,
                .lt => high = mid,
                .gt => low = mid + 1,
            }
        }
        return null;
    }
};

/// Encodes index entries to writer, asserting or sorting them lexicographically.
pub fn encode(allocator: std.mem.Allocator, writer: anytype, pack_id: u32, entries: []const Entry) !void {
    const sorted = try allocator.dupe(Entry, entries);
    defer allocator.free(sorted);
    std.mem.sort(Entry, sorted, {}, Entry.order);

    var crc = Crc32c.init();

    var header_buf: [header_len]u8 = @splat(0);
    @memcpy(header_buf[0..8], &magic);
    std.mem.writeInt(u32, header_buf[8..12], version, .little);
    std.mem.writeInt(u32, header_buf[12..16], pack_id, .little);
    std.mem.writeInt(u32, header_buf[16..20], @intCast(sorted.len), .little);

    try writer.writeAll(&header_buf);
    crc.update(&header_buf);

    for (sorted) |entry| {
        var e_buf: [entry_len]u8 = undefined;
        @memcpy(e_buf[0..16], &entry.object_id.bytes);
        std.mem.writeInt(u64, e_buf[16..24], entry.xxh3_prefilter, .little);
        std.mem.writeInt(u64, e_buf[24..32], entry.pack_offset, .little);
        std.mem.writeInt(u32, e_buf[32..36], entry.compressed_len, .little);
        std.mem.writeInt(u32, e_buf[36..40], entry.uncompressed_len, .little);
        try writer.writeAll(&e_buf);
        crc.update(&e_buf);
    }

    var trailer_buf: [trailer_len]u8 = undefined;
    std.mem.writeInt(u32, trailer_buf[0..4], crc.final(), .little);
    @memcpy(trailer_buf[4..8], &trailer_magic);
    try writer.writeAll(&trailer_buf);
}

/// Decodes an index from bytes, validating magic, version, CRC and sorted order.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Index {
    if (bytes.len < header_len + trailer_len) return Error.TruncatedIndex;

    if (!std.mem.eql(u8, bytes[0..8], &magic)) return Error.BadMagic;
    const v = std.mem.readInt(u32, bytes[8..12], .little);
    if (v != version) return Error.BadVersion;

    const pack_id = std.mem.readInt(u32, bytes[12..16], .little);
    const count = std.mem.readInt(u32, bytes[16..20], .little);

    const entry_bytes = std.math.mul(usize, @as(usize, count), entry_len) catch return Error.TruncatedIndex;
    if (bytes.len - header_len - trailer_len != entry_bytes) return Error.TruncatedIndex;

    var crc = Crc32c.init();
    crc.update(bytes[0 .. bytes.len - trailer_len]);
    const stored_crc = std.mem.readInt(u32, bytes[bytes.len - 8 ..][0..4], .little);
    if (crc.final() != stored_crc) return Error.BadCrc;
    if (!std.mem.eql(u8, bytes[bytes.len - 4 ..], &trailer_magic)) return Error.BadMagic;

    const entries = try allocator.alloc(Entry, count);
    errdefer allocator.free(entries);

    var at: usize = header_len;
    for (0..count) |i| {
        entries[i] = .{
            .object_id = ObjectId{ .bytes = bytes[at..][0..16].* },
            .xxh3_prefilter = std.mem.readInt(u64, bytes[at + 16 ..][0..8], .little),
            .pack_offset = std.mem.readInt(u64, bytes[at + 24 ..][0..8], .little),
            .compressed_len = std.mem.readInt(u32, bytes[at + 32 ..][0..4], .little),
            .uncompressed_len = std.mem.readInt(u32, bytes[at + 36 ..][0..4], .little),
        };
        if (i > 0) {
            if (entries[i - 1].object_id.order(entries[i].object_id) != .lt) {
                return Error.NotSorted;
            }
        }
        at += entry_len;
    }

    return .{
        .pack_id = pack_id,
        .entries = entries,
    };
}

/// Rebuilds a lost or missing index by sequentially scanning pack bytes.
pub fn rebuildFromPack(allocator: std.mem.Allocator, pack_bytes: []const u8) Error!Index {
    const pack_id = pack_mod.readHeader(pack_bytes) catch return Error.CorruptPack;

    var list: std.ArrayList(Entry) = .empty;
    defer list.deinit(allocator);

    var at: usize = pack_mod.header_len;
    while (at < pack_bytes.len) {
        const decoded = pack_mod.decodeRecordFromSlice(allocator, pack_bytes[at..]) catch |err| switch (err) {
            error.OutOfMemory => return Error.OutOfMemory,
            else => return Error.CorruptPack,
        };
        var rec = decoded.record;
        defer rec.deinit(allocator);

        list.append(allocator, .{
            .object_id = rec.object_id,
            .xxh3_prefilter = rec.object_id.prefilter(),
            .pack_offset = at,
            .compressed_len = rec.compressed_len,
            .uncompressed_len = rec.uncompressed_len,
        }) catch return Error.OutOfMemory;

        at += decoded.consumed;
    }

    if (list.items.len == 0) return Error.CorruptPack;
    const entries = list.toOwnedSlice(allocator) catch return Error.OutOfMemory;
    errdefer allocator.free(entries);
    std.mem.sort(Entry, entries, {}, Entry.order);
    for (1..entries.len) |i| {
        if (entries[i - 1].object_id.order(entries[i].object_id) != .lt) return Error.CorruptPack;
    }

    return .{
        .pack_id = pack_id,
        .entries = entries,
    };
}

const test_self = @This();

const test_pack = pack_mod;
const pack_index = test_self;
const test_ObjectId = test_object_id.ObjectId;

test "Pack index encode and decode round trip" {
    const allocator = std.testing.allocator;

    const id1 = test_ObjectId.compute("Object 1 data");
    const id2 = test_ObjectId.compute("Object 2 data");
    const id3 = test_ObjectId.compute("Object 3 data");

    const entries = [_]pack_index.Entry{
        .{
            .object_id = id1,
            .xxh3_prefilter = id1.prefilter(),
            .pack_offset = 32,
            .compressed_len = 10,
            .uncompressed_len = 12,
        },
        .{
            .object_id = id2,
            .xxh3_prefilter = id2.prefilter(),
            .pack_offset = 74,
            .compressed_len = 20,
            .uncompressed_len = 25,
        },
        .{
            .object_id = id3,
            .xxh3_prefilter = id3.prefilter(),
            .pack_offset = 126,
            .compressed_len = 15,
            .uncompressed_len = 18,
        },
    };

    var list: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer list.deinit();

    try pack_index.encode(allocator, &list.writer, 1, &entries);

    var idx = try pack_index.decode(allocator, list.written());
    defer idx.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 1), idx.pack_id);
    try std.testing.expectEqual(@as(usize, 3), idx.entries.len);

    const hit = idx.lookup(id2);
    try std.testing.expect(hit != null);
    try std.testing.expect(hit.?.object_id.eql(id2));
    try std.testing.expectEqual(@as(u64, 74), hit.?.pack_offset);

    const miss = idx.lookup(test_ObjectId.compute("Non existent"));
    try std.testing.expect(miss == null);
}

test "Pack index robustness: index rebuild from pack after index loss" {
    const allocator = std.testing.allocator;

    // 1. Build a synthetic pack containing 3 objects
    var pack_out: std.Io.Writer.Allocating = try .initCapacity(allocator, 512);
    defer pack_out.deinit();

    try test_pack.writeHeader(&pack_out.writer, 7);

    const data_a = "Payload A for pack reconstruction test";
    const data_b = "Payload B: another item in the pack";
    const data_c = "Payload C: a third object for recovery";

    const id_a = test_ObjectId.compute(data_a);
    const id_b = test_ObjectId.compute(data_b);
    const id_c = test_ObjectId.compute(data_c);

    _ = try test_pack.encodeRecord(allocator, &pack_out.writer, id_a, test_pack.flags.page, data_a);
    _ = try test_pack.encodeRecord(allocator, &pack_out.writer, id_b, test_pack.flags.blob, data_b);
    _ = try test_pack.encodeRecord(allocator, &pack_out.writer, id_c, test_pack.flags.page, data_c);

    const raw_pack = pack_out.written();

    // 2. Rebuild index from the raw pack bytes (simulating index loss)
    var rebuilt = try pack_index.rebuildFromPack(allocator, raw_pack);
    defer rebuilt.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 7), rebuilt.pack_id);
    try std.testing.expectEqual(@as(usize, 3), rebuilt.entries.len);

    // 3. Verify lookup on each object in the rebuilt index
    const hit_a = rebuilt.lookup(id_a);
    try std.testing.expect(hit_a != null);
    try std.testing.expect(hit_a.?.object_id.eql(id_a));

    const hit_b = rebuilt.lookup(id_b);
    try std.testing.expect(hit_b != null);
    try std.testing.expect(hit_b.?.object_id.eql(id_b));

    const hit_c = rebuilt.lookup(id_c);
    try std.testing.expect(hit_c != null);
    try std.testing.expect(hit_c.?.object_id.eql(id_c));

    // 4. Verify decoded record at the recorded pack_offset matches genuine data
    const rec_b_slice = raw_pack[hit_b.?.pack_offset..];
    const decoded_b_res = try test_pack.decodeRecordFromSlice(allocator, rec_b_slice);
    var rec_b = decoded_b_res.record;
    defer rec_b.deinit(allocator);
    try std.testing.expectEqualStrings(data_b, rec_b.data);
}

test "Pack index rebuild refuses CRC-valid record with forged ObjectId" {
    const allocator = std.testing.allocator;
    const genuine = "genuine object bytes";
    const forged = "forged bytes masquerading under genuine id";
    const genuine_id = test_ObjectId.compute(genuine);

    var raw: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer raw.deinit();
    try test_pack.writeHeader(&raw.writer, 3);

    var hdr: [test_pack.record_header_len]u8 = @splat(0);
    @memcpy(hdr[0..16], &genuine_id.bytes);
    std.mem.writeInt(u32, hdr[16..20], @intCast(forged.len), .little);
    std.mem.writeInt(u32, hdr[20..24], @intCast(forged.len), .little);
    hdr[24] = 0;
    hdr[25] = test_pack.flags.page;

    var crc = Crc32c.init();
    crc.update(&hdr);
    crc.update(forged);

    try raw.writer.writeAll(&hdr);
    try raw.writer.writeAll(forged);
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, crc.final(), .little);
    try raw.writer.writeAll(&trailer);

    try std.testing.expectError(error.CorruptPack, pack_index.rebuildFromPack(allocator, raw.written()));
}
