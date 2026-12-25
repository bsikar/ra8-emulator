//! Pure codecs for pack file framing and flate1-compressed object storage.
//!
//! Pack file layout:
//!   [Header: 32 bytes]  magic: "RA8PACK1", version: 1, pack_id: u32, reserved
//!   [Record 0: ...]     header: 28 bytes, compressed payload, crc32c: 4 bytes
//!   [Record 1: ...]     ...
//!
//! Record framing:
//!   object_id:        16 bytes (truncated Blake3-128)
//!   uncompressed_len:  4 bytes
//!   compressed_len:    4 bytes
//!   compression:       1 byte (0 = uncompressed, 1 = flate level 1)
//!   flags:             1 byte (bit 0 = page, bit 1 = blob, bit 2 = picture)
//!   reserved:          2 bytes
//!   payload:           compressed_len bytes
//!   crc32c:            4 bytes (Castagnoli CRC32-C over record header + payload)
const std = @import("std");

const ObjectId = @import("object_id.zig").ObjectId;
const ra8_chip = @import("ra8_chip");
const test_manifest = @import("manifest.zig");
const test_object_id = @import("object_id.zig");
const test_pack_index = @import("pack_index.zig");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const magic: [8]u8 = "RA8PACK1".*;
pub const version: u32 = 1;
pub const header_len: usize = 32;
pub const record_header_len: usize = 28;
const trailer_len: usize = 4;
pub const record_overhead: usize = record_header_len + trailer_len;

pub const flags = struct {
    pub const page: u8 = 1 << 0;
    pub const blob: u8 = 1 << 1;
    pub const picture: u8 = 1 << 2;
};

pub const Error = error{
    BadMagic,
    BadVersion,
    TruncatedPack,
    CorruptCrc,
    ForgedIdentity,
    DecompressFailed,
    CompressFailed,
    OutOfMemory,
    WriteFailed,
    ReadFailed,
};

const DecodedRecord = struct {
    object_id: ObjectId,
    flags: u8,
    uncompressed_len: u32,
    compressed_len: u32,
    data: []u8,

    pub fn deinit(self: *DecodedRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
        self.* = undefined;
    }
};

/// Writes the 32-byte pack header.
pub fn writeHeader(writer: anytype, pack_id: u32) !void {
    var buf: [header_len]u8 = @splat(0);
    @memcpy(buf[0..8], &magic);
    std.mem.writeInt(u32, buf[8..12], version, .little);
    std.mem.writeInt(u32, buf[12..16], pack_id, .little);
    try writer.writeAll(&buf);
}

/// Reads and validates the 32-byte pack header, returning the pack_id.
pub fn readHeader(bytes: []const u8) Error!u32 {
    if (bytes.len < header_len) return Error.TruncatedPack;
    if (!std.mem.eql(u8, bytes[0..8], &magic)) return Error.BadMagic;
    const v = std.mem.readInt(u32, bytes[8..12], .little);
    if (v != version) return Error.BadVersion;
    return std.mem.readInt(u32, bytes[12..16], .little);
}

fn compressFlate1(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, data.len / 2 + 64);
    defer out.deinit();

    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);

    var deflater = std.compress.flate.Compress.init(
        &out.writer,
        window,
        .raw,
        .level_1,
    ) catch return Error.CompressFailed;
    deflater.writer.writeAll(data) catch return Error.CompressFailed;
    deflater.finish() catch return Error.CompressFailed;

    return out.toOwnedSlice();
}

fn decompressFlate(allocator: std.mem.Allocator, compressed: []const u8, uncompressed_len: usize) ![]u8 {
    var in_reader: std.Io.Reader = .fixed(compressed);
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);

    var inflater: std.compress.flate.Decompress = .init(&in_reader, .raw, window);
    const dest = try allocator.alloc(u8, uncompressed_len);
    errdefer allocator.free(dest);

    inflater.reader.readSliceAll(dest) catch return Error.DecompressFailed;
    return dest;
}

/// Encodes a single object into pack wire framing, applying flate1 compression.
/// Returns total bytes written (record_overhead + payload_len).
pub fn encodeRecord(
    allocator: std.mem.Allocator,
    writer: anytype,
    object_id: ObjectId,
    rec_flags: u8,
    data: []const u8,
) !usize {
    if (!ObjectId.compute(data).eql(object_id)) return Error.ForgedIdentity;
    const compressed = compressFlate1(allocator, data) catch null;
    defer if (compressed) |c| allocator.free(c);

    const use_flate = compressed != null and compressed.?.len < data.len;
    const payload = if (use_flate) compressed.? else data;
    const compression_mode: u8 = if (use_flate) 1 else 0;

    var header_buf: [record_header_len]u8 = undefined;
    @memcpy(header_buf[0..16], &object_id.bytes);
    std.mem.writeInt(u32, header_buf[16..20], @intCast(data.len), .little);
    std.mem.writeInt(u32, header_buf[20..24], @intCast(payload.len), .little);
    header_buf[24] = compression_mode;
    header_buf[25] = rec_flags;
    header_buf[26] = 0;
    header_buf[27] = 0;

    var crc = Crc32c.init();
    crc.update(&header_buf);
    crc.update(payload);

    try writer.writeAll(&header_buf);
    try writer.writeAll(payload);
    var trailer_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer_buf, crc.final(), .little);
    try writer.writeAll(&trailer_buf);

    return record_overhead + payload.len;
}

/// Decodes one record from a slice, verifying CRC, decompressing, and verifying Blake3 hash.
pub fn decodeRecordFromSlice(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) Error!struct { record: DecodedRecord, consumed: usize } {
    if (bytes.len < record_overhead) return Error.TruncatedPack;

    const obj_id = ObjectId{ .bytes = bytes[0..16].* };
    const uncompressed_len = std.mem.readInt(u32, bytes[16..20], .little);
    const compressed_len = std.mem.readInt(u32, bytes[20..24], .little);
    const compression_mode = bytes[24];
    const rec_flags = bytes[25];

    if (bytes.len - record_overhead < compressed_len) return Error.TruncatedPack;
    const total_len = record_overhead + @as(usize, compressed_len);

    const payload = bytes[record_header_len .. record_header_len + compressed_len];
    const stored_crc = std.mem.readInt(u32, bytes[record_header_len + compressed_len ..][0..4], .little);

    var crc = Crc32c.init();
    crc.update(bytes[0..record_header_len]);
    crc.update(payload);
    if (crc.final() != stored_crc) return Error.CorruptCrc;

    const data = switch (compression_mode) {
        0 => blk: {
            if (compressed_len != uncompressed_len) return Error.DecompressFailed;
            break :blk try allocator.dupe(u8, payload);
        },
        1 => try decompressFlate(allocator, payload, uncompressed_len),
        else => return Error.DecompressFailed,
    };
    errdefer allocator.free(data);

    if (data.len != uncompressed_len) return Error.DecompressFailed;

    const computed = ObjectId.compute(data);
    if (!computed.eql(obj_id)) return Error.ForgedIdentity;

    return .{
        .record = .{
            .object_id = obj_id,
            .flags = rec_flags,
            .uncompressed_len = uncompressed_len,
            .compressed_len = compressed_len,
            .data = data,
        },
        .consumed = total_len,
    };
}

const test_self = @This();

const test_pack = test_self;
const test_ObjectId = test_object_id.ObjectId;
const test_Crc32c = std.hash.crc.@"CRC-32/ISCSI";

test "Pack header encode and readHeader round trip" {
    var buf: [test_pack.header_len]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try test_pack.writeHeader(&stream, 42);

    const pack_id = try test_pack.readHeader(&buf);
    try std.testing.expectEqual(@as(u32, 42), pack_id);

    try std.testing.expectError(error.TruncatedPack, test_pack.readHeader(buf[0..10]));
    var bad_magic = buf;
    bad_magic[0] = 'X';
    try std.testing.expectError(error.BadMagic, test_pack.readHeader(&bad_magic));
}

test "Pack record encode and decode round trip with flate1" {
    const allocator = std.testing.allocator;
    var payload: [4096]u8 = undefined;
    // highly compressible pattern
    for (&payload, 0..) |*b, i| {
        b.* = @truncate(i % 17);
    }
    const id = test_ObjectId.compute(&payload);

    var list: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer list.deinit();

    const written = try test_pack.encodeRecord(allocator, &list.writer, id, test_pack.flags.page, &payload);
    try std.testing.expectEqual(written, list.written().len);

    const res = try test_pack.decodeRecordFromSlice(allocator, list.written());
    var rec = res.record;
    defer rec.deinit(allocator);

    try std.testing.expect(rec.object_id.eql(id));
    try std.testing.expectEqual(test_pack.flags.page, rec.flags);
    try std.testing.expectEqualSlices(u8, &payload, rec.data);
    try std.testing.expect(rec.compressed_len < payload.len);
}

test "Pack robustness: truncated pack refuses with TruncatedPack" {
    const allocator = std.testing.allocator;
    const payload = "Truncation test payload";
    const id = test_ObjectId.compute(payload);

    var list: std.Io.Writer.Allocating = try .initCapacity(allocator, 128);
    defer list.deinit();
    _ = try test_pack.encodeRecord(allocator, &list.writer, id, test_pack.flags.blob, payload);
    const full = list.written();

    // 1. Truncate in record header
    try std.testing.expectError(error.TruncatedPack, test_pack.decodeRecordFromSlice(allocator, full[0..15]));
    // 2. Truncate in payload
    try std.testing.expectError(
        error.TruncatedPack,
        test_pack.decodeRecordFromSlice(allocator, full[0 .. full.len - 3]),
    );
}

test "Pack robustness: flipped bit in payload refuses with CorruptCrc" {
    const allocator = std.testing.allocator;
    const payload = "Corrupt CRC bit flip test payload";
    const id = test_ObjectId.compute(payload);

    var list: std.Io.Writer.Allocating = try .initCapacity(allocator, 128);
    defer list.deinit();
    _ = try test_pack.encodeRecord(allocator, &list.writer, id, test_pack.flags.blob, payload);

    var corrupted = try allocator.dupe(u8, list.written());
    defer allocator.free(corrupted);

    // Flip bit in the payload area
    corrupted[test_pack.record_header_len + 2] ^= 0x01;

    try std.testing.expectError(error.CorruptCrc, test_pack.decodeRecordFromSlice(allocator, corrupted));
}

test "Pack robustness: forged identity refuses with ForgedIdentity" {
    const allocator = std.testing.allocator;
    const genuine_payload = "Genuine data that has an authentic Blake3 hash";
    const forged_payload = "Forged data attempting to masquerade under genuine id";
    const genuine_id = test_ObjectId.compute(genuine_payload);

    // Craft a forged packet that carries genuine_id in header, but forged_payload in uncompressed body,
    // with CRC correctly computed over the forged packet to pass CRC check.
    var forged_buf: [test_pack.record_overhead + forged_payload.len]u8 = undefined;
    @memcpy(forged_buf[0..16], &genuine_id.bytes);
    std.mem.writeInt(u32, forged_buf[16..20], @intCast(forged_payload.len), .little);
    std.mem.writeInt(u32, forged_buf[20..24], @intCast(forged_payload.len), .little);
    forged_buf[24] = 0; // uncompressed
    forged_buf[25] = test_pack.flags.blob;
    forged_buf[26] = 0;
    forged_buf[27] = 0;
    @memcpy(
        forged_buf[test_pack.record_header_len .. test_pack.record_header_len + forged_payload.len],
        forged_payload,
    );

    var crc = test_Crc32c.init();
    crc.update(forged_buf[0 .. test_pack.record_header_len + forged_payload.len]);
    std.mem.writeInt(u32, forged_buf[test_pack.record_header_len + forged_payload.len ..][0..4], crc.final(), .little);

    // Decoding must reject with ForgedIdentity because computed hash does not match genuine_id
    try std.testing.expectError(error.ForgedIdentity, test_pack.decodeRecordFromSlice(allocator, &forged_buf));
}

test "Pack and index deterministic bitflip and truncate corpus never panics or leaks" {
    const allocator = std.testing.allocator;
    const pack_index = test_pack_index;

    const payload = "Deterministic fuzz target payload for pack, index, and manifest codecs";
    const id = test_ObjectId.compute(payload);
    var pack_buf: std.Io.Writer.Allocating = .init(allocator);
    defer pack_buf.deinit();
    try test_pack.writeHeader(&pack_buf.writer, 7);
    _ = try test_pack.encodeRecord(allocator, &pack_buf.writer, id, test_pack.flags.page, payload);
    const valid_pack = pack_buf.written();

    for (0..valid_pack.len) |cut| {
        if (pack_index.rebuildFromPack(allocator, valid_pack[0..cut])) |*idx| {
            var mut = idx.*;
            mut.deinit(allocator);
            return error.UnexpectedSuccessOnTruncatedPack;
        } else |_| {}
    }
    for (0..valid_pack.len) |pos| {
        const mutated = try allocator.dupe(u8, valid_pack);
        defer allocator.free(mutated);
        mutated[pos] ^= 0x80;
        if (pack_index.rebuildFromPack(allocator, mutated)) |*idx| {
            var mut = idx.*;
            const ok = (pos >= 12 and pos < 16 and mut.pack_id != 7) or
                (pos >= 16 and pos < test_pack.header_len and mut.pack_id == 7);
            mut.deinit(allocator);
            if (!ok) return error.UnexpectedSuccessOnBitflippedPack;
        } else |_| {}
    }
}

test "Manifest bitflip/truncate and seeded PRNG fuzz corpus never panics or leaks" {
    const allocator = std.testing.allocator;
    const pack_index = test_pack_index;
    const manifest = test_manifest;
    const id = test_ObjectId.compute("Deterministic fuzz target payload for pack, index, and manifest codecs");

    var pages = [_]manifest.PageRef{.{ .space = .cpu0_sram, .page_index = 0, .object = id }};
    const pos0 = ra8_chip.core.scheduler.Position{ .branch = 0, .r = 5 };
    const m = manifest.Manifest{
        .position = pos0,
        .checkpoint_id = 1,
        .picture = null,
        .pages = &pages,
        .blobs = &.{},
        .root_hash = manifest.computeMerkleRoot(pos0, 1, null, &pages, &.{}),
    };
    var man_buf: std.Io.Writer.Allocating = .init(allocator);
    defer man_buf.deinit();
    try manifest.encode(&m, &man_buf.writer);
    const valid_man = man_buf.written();
    for (0..valid_man.len) |cut| {
        if (manifest.decode(allocator, valid_man[0..cut])) |*dec| {
            var mut = dec.*;
            mut.deinit(allocator);
            return error.UnexpectedSuccessOnTruncatedManifest;
        } else |_| {}
    }
    for (0..valid_man.len) |pos| {
        const mutated = try allocator.dupe(u8, valid_man);
        defer allocator.free(mutated);
        mutated[pos] ^= 0x01;
        if (manifest.decode(allocator, mutated)) |*dec| {
            var mut = dec.*;
            mut.deinit(allocator);
            return error.UnexpectedSuccessOnBitflippedManifest;
        } else |_| {}
    }

    var prng = std.Random.DefaultPrng.init(0x5EED_CAFE_1234_5678);
    const rng = prng.random();
    var noise: [160]u8 = undefined;
    for (0..128) |len_seed| {
        const n = len_seed % (noise.len + 1);
        rng.bytes(noise[0..n]);
        if (test_pack.decodeRecordFromSlice(allocator, noise[0..n])) |res| {
            var r = res.record;
            r.deinit(allocator);
        } else |_| {}
        if (pack_index.decode(allocator, noise[0..n])) |*idx| {
            var mut = idx.*;
            mut.deinit(allocator);
        } else |_| {}
        if (manifest.decode(allocator, noise[0..n])) |*dec| {
            var mut = dec.*;
            mut.deinit(allocator);
        } else |_| {}
    }
}
