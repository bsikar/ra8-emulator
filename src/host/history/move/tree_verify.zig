//! Recursive post-move completeness verification for `tree.zig`.
const std = @import("std");

const file = @import("file.zig");
const h = @import("../root.zig");
const limits = @import("tree.zig").limits;
const proof = @import("receipt.zig");

pub fn complete(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    record: proof.Record,
    depth: usize,
) anyerror!void {
    if (depth >= limits.depth) return error.TooDeep;
    const expected = record.target orelse return error.BadReceipt;
    if (!expected.same(try file.here(dir))) return error.IdentityConflict;
    var names = dir.iterate();
    while (try names.next(io)) |entry| {
        if (proof.internal(entry.name)) continue;
        if (!hasKnownEntry(record.entries, entry.name)) return error.UnexpectedEntry;
    }
    for (record.entries) |entry| {
        try verifyCompleteEntry(allocator, io, dir, record, entry, depth);
    }
}

fn hasKnownEntry(entries: []const proof.Entry, entry_name: []const u8) bool {
    for (entries) |item| {
        if (std.mem.eql(u8, item.name, entry_name)) return true;
    }
    return false;
}

fn verifyCompleteEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    record: proof.Record,
    entry: proof.Entry,
    depth: usize,
) anyerror!void {
    const id = try file.state(dir, entry.name);
    if (entry.id.kind == .file) {
        if (!entry.id.same(id) or id.links != 1) return error.IdentityConflict;
        return;
    }
    var child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
    defer child.close(io);
    const parsed = try proof.read(allocator, io, child, proof.origin);
    defer parsed.deinit();
    if (!entry.id.same(parsed.value.source) or !std.mem.eql(u8, &record.nonce, &parsed.value.nonce)) {
        return error.IdentityConflict;
    }
    if (!record.target.?.same(parsed.value.to_parent)) return error.IdentityConflict;
    try complete(allocator, io, child, parsed.value, depth + 1);
    try h.metadata.expect(io, child, proof.ready, "");
}
