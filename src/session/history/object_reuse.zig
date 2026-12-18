//! Existing immutable bytes and snapshot-keyed metadata have different reuse rules.
const std = @import("std");

const dirty = @import("dirty_pages.zig");
const manifest = @import("manifest.zig");
const position = @import("position.zig");
const touched_pages = @import("touched_pages.zig");

pub const Kind = enum { data, manifest, touched };

/// Never repairs or replaces a collision. Metadata retains the first writer.
pub fn validate(gpa: std.mem.Allocator, kind: Kind, old: []const u8, incoming: []const u8) !void {
    if (old.len != incoming.len) return error.ObjectConflict;
    switch (kind) {
        .data => if (!std.mem.eql(u8, old, incoming)) return error.ObjectConflict,
        .manifest => try sameManifest(gpa, old, incoming),
        .touched => try sameTouched(old, incoming),
    }
}

fn sameManifest(gpa: std.mem.Allocator, old: []const u8, incoming: []const u8) !void {
    try manifestShape(old);
    try manifestShape(incoming);
    var a = try manifest.decode(gpa, old);
    defer a.deinit(gpa);
    if (std.mem.eql(u8, old, incoming)) return;
    var b = try manifest.decode(gpa, incoming);
    defer b.deinit(gpa);
    if (!std.meta.eql(a.position, b.position) or !std.meta.eql(a.picture, b.picture)) return error.ObjectConflict;
    if (a.pages.len != b.pages.len or a.blobs.len != b.blobs.len) return error.ObjectConflict;
    for (a.pages, b.pages) |x, y| if (!x.eql(y)) return error.ObjectConflict;
    for (a.blobs, b.blobs) |x, y| if (!x.eql(y)) return error.ObjectConflict;
}

/// Bound codec allocations by the actual input and refuse trailing bytes.
fn manifestShape(bytes: []const u8) !void {
    const flag_at = manifest.magic.len + 4 + position.encoded_len + 4;
    if (bytes.len <= flag_at or bytes[flag_at] > 1) return error.ObjectConflict;
    var at = flag_at + 1;
    if (bytes[flag_at] == 1) at += 16;
    for (0..2) |_| {
        if (at > bytes.len or bytes.len - at < 4) return error.ObjectConflict;
        const count = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
        if (count > (bytes.len - at) / 21) return error.ObjectConflict;
        at += @as(usize, count) * 21;
    }
    if (bytes.len - at != 20) return error.ObjectConflict;
}

fn sameTouched(old: []const u8, incoming: []const u8) !void {
    if (old.len < 4) return error.ObjectConflict;
    const same_since = std.mem.eql(u8, old[0..4], incoming[0..4]);
    var at: usize = 4;
    for (0..dirty.space_count) |_| {
        if (old.len - at < 4) return error.ObjectConflict;
        const count = std.mem.readInt(u32, old[at..][0..4], .little);
        if (count != std.mem.readInt(u32, incoming[at..][0..4], .little)) return error.ObjectConflict;
        at += 4;
        if (count > (old.len - at) / 8) return error.ObjectConflict;
        const end = at + @as(usize, count) * 8;
        // An older interval is safe: value search sees a since mismatch and
        // replays. The same interval must never lose a write from its mask.
        if (same_since and !std.mem.eql(u8, old[at..end], incoming[at..end])) return error.ObjectConflict;
        at = end;
    }
    if (at != old.len) return error.ObjectConflict;
}

const test_self = @This();

const test_reuse = test_self;
const test_touched = touched_pages;
const test_gpa = std.testing.allocator;

test "immutable objects require every byte including length" {
    try test_reuse.validate(test_gpa, .data, "", "");
    try test_reuse.validate(test_gpa, .data, "complete", "complete");
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .data, "co", "complete"));
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .data, "Complete", "complete"));
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .data, "complete!", "complete"));
}

fn manifestBytes(id: u32, round: u64) ![]u8 {
    const pos: position.Position = .{ .r = round };
    var pages = [_]manifest.PageRef{.{ .space = .cpu0_sram, .page_index = 0, .object = .compute("page") }};
    const value: manifest.Manifest = .{
        .position = pos,
        .checkpoint_id = id,
        .pages = &pages,
        .blobs = &.{},
        .root_hash = manifest.computeMerkleRoot(pos, id, null, &pages, &.{}),
    };
    var out: std.Io.Writer.Allocating = try .initCapacity(test_gpa, 256);
    defer out.deinit();
    try manifest.encode(&value, &out.writer);
    return test_gpa.dupe(u8, out.written());
}

test "manifest aliases permit checkpoint IDs while verifying state and integrity" {
    const a = try manifestBytes(1, 4);
    defer test_gpa.free(a);
    const b = try manifestBytes(2, 4);
    defer test_gpa.free(b);
    const other = try manifestBytes(3, 5);
    defer test_gpa.free(other);
    try test_reuse.validate(test_gpa, .manifest, a, a);
    try test_reuse.validate(test_gpa, .manifest, a, b);
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .manifest, a, other));
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .manifest, a[0 .. a.len - 1], b));
    a[a.len - 1] ^= 1;
    try std.testing.expectError(error.BadCrc, test_reuse.validate(test_gpa, .manifest, a, b));
    try std.testing.expectError(error.BadCrc, test_reuse.validate(test_gpa, .manifest, a, a));
}

fn touchedBytes(since: u32, words: []const u64) ![]u8 {
    var value: test_touched.Touched = .{ .allocator = test_gpa, .since = since, .masks = @splat(&.{}) };
    value.masks[0] = @constCast(words);
    var out: std.Io.Writer.Allocating = try .initCapacity(test_gpa, 256);
    defer out.deinit();
    try value.encode(&out.writer);
    return test_gpa.dupe(u8, out.written());
}

test "touched aliases retain first-writer intervals and reject malformed or conflicting masks" {
    const a = try touchedBytes(0, &.{1});
    defer test_gpa.free(a);
    const later = try touchedBytes(1, &.{0});
    defer test_gpa.free(later);
    const conflict = try touchedBytes(0, &.{0});
    defer test_gpa.free(conflict);
    try test_reuse.validate(test_gpa, .touched, a, a);
    try test_reuse.validate(test_gpa, .touched, a, later);
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .touched, a, conflict));
    try std.testing.expectError(
        error.ObjectConflict,
        test_reuse.validate(test_gpa, .touched, a[0 .. a.len - 1], later),
    );
    std.mem.writeInt(u32, a[4..8], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .touched, a, later));
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .touched, a, a));
}

test "metadata shape checks reject trailing bytes and impossible counts before allocation" {
    const original = try manifestBytes(1, 4);
    defer test_gpa.free(original);
    const extra = try std.mem.concat(test_gpa, u8, &.{ original, "x" });
    defer test_gpa.free(extra);
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .manifest, extra, extra));
    const count_at = manifest.magic.len + 4 + position.encoded_len + 5;
    std.mem.writeInt(u32, original[count_at..][0..4], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .manifest, original, original));
    const t = try touchedBytes(0, &.{1});
    defer test_gpa.free(t);
    const t_extra = try std.mem.concat(test_gpa, u8, &.{ t, "x" });
    defer test_gpa.free(t_extra);
    try std.testing.expectError(error.ObjectConflict, test_reuse.validate(test_gpa, .touched, t_extra, t_extra));
}
