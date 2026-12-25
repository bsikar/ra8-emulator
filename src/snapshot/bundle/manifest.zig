//! Small, versioned description of the opaque state and recording payloads.
const std = @import("std");

const file = @import("../file.zig");

pub const Image = struct {
    name: []const u8,
    /// Existing history image identity: the first 16 bytes of BLAKE3.
    identity: [16]u8,
    size: u64,
};

pub const Metadata = struct {
    board: []const u8,
    elf0: Image,
    elf1: ?Image = null,
    labels: ?[]const u8 = null,
};

pub const Elf = struct {
    name: []const u8,
    /// Lowercase hexadecimal, avoiding JSON string treatment of raw identity bytes.
    identity: [32]u8,
    size: u64,

    fn from(image: Image) Elf {
        return .{ .name = image.name, .identity = std.fmt.bytesToHex(image.identity, .lower), .size = image.size };
    }
};

pub const Manifest = struct {
    format: []const u8,
    version: u32,
    snapshot_version: u32,
    board: []const u8,
    elf0: Elf,
    elf1: ?Elf,
    recording: bool,
    labels: ?[]const u8 = null,
};

pub const max_labels_bytes: usize = 4096;

pub fn encode(buffer: []u8, metadata: Metadata, recording: bool) ![]const u8 {
    try text(metadata.board);
    try text(metadata.elf0.name);
    if (metadata.elf1) |image| {
        try text(image.name);
    }
    if (metadata.labels) |labels| {
        try labelsCheck(labels);
    }

    var out = std.Io.Writer.fixed(buffer);
    try std.json.Stringify.value(Manifest{
        .format = "ra8-session-bundle",
        .version = 1,
        .snapshot_version = file.version,
        .board = metadata.board,
        .elf0 = Elf.from(metadata.elf0),
        .elf1 = if (metadata.elf1) |image| Elf.from(image) else null,
        .recording = recording,
        .labels = metadata.labels,
    }, .{}, &out);
    return out.buffered();
}

fn text(value: []const u8) !void {
    if (value.len == 0 or value.len > 256) return error.InvalidMetadata;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidMetadata;
    if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidMetadata;
}

fn labelsCheck(value: []const u8) !void {
    if (value.len > max_labels_bytes) return error.InvalidMetadata;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidMetadata;
    if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidMetadata;
}

/// Required fields have no parse defaults: a truncated manifest cannot masquerade as version 1.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    if (bytes.len > 8192) return error.TooLarge;
    const parsed = try std.json.parseFromSlice(Manifest, allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const value = parsed.value;
    if (!std.mem.eql(u8, value.format, "ra8-session-bundle")) return error.BadFormat;
    if (value.version != 1) return error.BadBundleVersion;
    if (value.snapshot_version != file.version) return error.BadSnapshotVersion;
    try text(value.board);
    try imageCheck(value.elf0);
    if (value.elf1) |image| {
        try imageCheck(image);
    }
    if (value.labels) |labels| {
        try labelsCheck(labels);
    }
    return parsed;
}

fn imageCheck(image: Elf) !void {
    try text(image.name);
    for (image.identity) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.BadIdentity;
    }
}

const test_metadata: Metadata = .{
    .board = "board\"\nname",
    .elf0 = .{ .name = "image.elf", .identity = @splat(42), .size = 123 },
};

test "bounded manifest preserves escaped metadata and snapshot format version" {
    var buffer: [8192]u8 = undefined;
    const json = try encode(&buffer, test_metadata, true);
    const parsed = try std.json.parseFromSlice(Manifest, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(test_metadata.board, parsed.value.board);
    try std.testing.expectEqualStrings("ra8-session-bundle", parsed.value.format);
    try std.testing.expectEqual(1, parsed.value.version);
    try std.testing.expectEqual(file.version, parsed.value.snapshot_version);
    try std.testing.expectEqualStrings(test_metadata.elf0.name, parsed.value.elf0.name);
    try std.testing.expectEqualStrings("2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a", &parsed.value.elf0.identity);
    try std.testing.expectEqual(test_metadata.elf0.size, parsed.value.elf0.size);
    try std.testing.expectEqual(null, parsed.value.elf1);
    try std.testing.expect(parsed.value.recording);
}

test "metadata bounds and encoding failures are explicit" {
    var buffer: [8192]u8 = undefined;
    var value = test_metadata;
    for ([_][]const u8{ "", "\x00", "\xff", &(@as([257]u8, @splat('x'))) }) |bad| {
        value.board = bad;
        try std.testing.expectError(error.InvalidMetadata, encode(&buffer, value, false));
    }
    value = test_metadata;
    value.elf1 = .{ .name = "", .identity = @splat(0), .size = 0 };
    try std.testing.expectError(error.InvalidMetadata, encode(&buffer, value, false));
    var tiny: [8]u8 = undefined;
    try std.testing.expectError(error.WriteFailed, encode(&tiny, test_metadata, false));
}

test "maximum escaped labels and two images fit the bounded manifest" {
    const label: [256]u8 = @splat(1);
    var value = test_metadata;
    value.board = &label;
    value.elf0.name = &label;
    value.elf1 = value.elf0;
    var buffer: [8192]u8 = undefined;
    const bytes = try encode(&buffer, value, false);
    const parsed = try std.json.parseFromSlice(Manifest, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(value.elf1.?.name, parsed.value.elf1.?.name);
    try std.testing.expectEqualStrings("2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a", &parsed.value.elf1.?.identity);
    try std.testing.expect(!parsed.value.recording);
}

test "manifest admission rejects missing fields unknown versions and malformed identities" {
    var buffer: [8192]u8 = undefined;
    const bytes = try encode(&buffer, test_metadata, false);
    var parsed = try decode(std.testing.allocator, bytes);
    defer parsed.deinit();
    parsed.value.version = 2;
    const bad_version = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(bad_version);
    try std.testing.expectError(error.BadBundleVersion, decode(std.testing.allocator, bad_version));
    parsed.value.version = 1;
    parsed.value.elf0.identity[0] = 'G';
    const bad_identity = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(bad_identity);
    try std.testing.expectError(error.BadIdentity, decode(std.testing.allocator, bad_identity));
    try std.testing.expectError(error.MissingField, decode(std.testing.allocator, "{}"));
}

test "manifest rejects NUL invalid UTF-8 and oversized labels on encode and decode" {
    var buffer: [8192]u8 = undefined;
    var value = test_metadata;
    const too_long: [max_labels_bytes + 1]u8 = @splat('a');
    for ([_][]const u8{ "bad\x00label", "\xff\xfe", &too_long }) |bad| {
        value.labels = bad;
        try std.testing.expectError(error.InvalidMetadata, encode(&buffer, value, false));
    }

    const base_bytes = try encode(&buffer, test_metadata, false);
    var parsed = try decode(std.testing.allocator, base_bytes);
    defer parsed.deinit();

    parsed.value.labels = "has\x00nul";
    const nul_json = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(nul_json);
    try std.testing.expectError(error.InvalidMetadata, decode(std.testing.allocator, nul_json));

    parsed.value.labels = &too_long;
    const huge_json = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(huge_json);
    try std.testing.expectError(error.InvalidMetadata, decode(std.testing.allocator, huge_json));
}
