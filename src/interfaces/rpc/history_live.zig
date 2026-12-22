//! Which objects a disk history's committed checkpoints are made of: the
//! page, blob and picture objects their manifests name, and the live set
//! the pack compaction keeps. Applications bind the log walk in.
const session = @import("ra8_session");

const std = @import("std");

const history = @import("ra8_host").history;
const object_read = @import("object_read.zig");
const pack_store = @import("pack_store.zig");
const session_compaction = @import("ra8_session").history_compaction;
const session_manifest = @import("ra8_session").history_manifest;
const session_object_id = @import("ra8_session").history_object_id;

pub const Collect = history.prune.Collect;

/// Names the page, blob and picture objects every checkpoint's manifest
/// holds, so the sweep keeps what a kept checkpoint is made of. A
/// checkpoint without a manifest (a history from before they were kept)
/// names nothing more.
fn addRootMediaObject(
    store: history.storage.Store,
    allocator: std.mem.Allocator,
    names: *std.StringHashMap(void),
) !void {
    const root_bytes = object_read.readTopRoot(store, allocator) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer allocator.free(root_bytes);
    const root = try session.history_root.decode(root_bytes);
    if (root.media) |id| try addObject(allocator, names, .{ .bytes = id });
}

fn addSingleManifest(
    store: history.storage.Store,
    allocator: std.mem.Allocator,
    names: *std.StringHashMap(void),
    hex: []const u8,
) !void {
    const object = session_object_id.ObjectId.fromHex(hex) catch return;
    const manifest_name = session_manifest.objectName(object.bytes);
    const bytes = object_read.read(store, allocator, &manifest_name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer allocator.free(bytes);
    var decoded = try session_manifest.decode(allocator, bytes);
    defer decoded.deinit(allocator);
    var last_page: ?session_object_id.ObjectId = null;
    for (decoded.pages) |page| {
        if (last_page) |prev| if (prev.eql(page.object)) continue;
        last_page = page.object;
        try addObject(allocator, names, page.object);
    }
    for (decoded.blobs) |blob| {
        try addObject(allocator, names, blob.object);
    }
    if (decoded.picture) |pic| try addObject(allocator, names, pic);
}

pub fn addManifestObjects(
    store: history.storage.Store,
    allocator: std.mem.Allocator,
    names: *std.StringHashMap(void),
) !void {
    // Immutable startup media belongs to the root, even when checkpoint zero
    // has been thinned or the retained line starts later.
    try addRootMediaObject(store, allocator, names);
    var held: std.ArrayList([]const u8) = .empty;
    defer held.deinit(allocator);
    var keys = names.keyIterator();
    while (keys.next()) |key| {
        try held.append(allocator, key.*);
    }
    for (held.items) |hex| {
        try addSingleManifest(store, allocator, names, hex);
    }
}

fn addObject(allocator: std.mem.Allocator, names: *std.StringHashMap(void), object: session_object_id.ObjectId) !void {
    var name: [session_object_id.ObjectId.hex_len]u8 = undefined;
    object.formatHex(&name);
    if (names.contains(&name)) return;
    const key = try allocator.dupe(u8, &name);
    errdefer allocator.free(key);
    try names.put(key, {});
}

/// Compacts `packs` against every object the committed log's manifests
/// reach, on every line.
pub fn compactPacks(
    store: history.storage.Store,
    allocator: std.mem.Allocator,
    packs: *pack_store.PackStore,
    collect: *const history.prune.Collect,
) !pack_store.Report {
    return compactPacksWithReferrer(store, allocator, packs, .{ .collect = collect });
}

pub fn compactPacksWithReferrer(
    store: history.storage.Store,
    allocator: std.mem.Allocator,
    packs: *pack_store.PackStore,
    referrer: history.prune.Referrer,
) !pack_store.Report {
    var names = std.StringHashMap(void).init(allocator);
    defer freeNames(allocator, &names);
    try referrer.collectAll(store, allocator, &names);
    var live = session_compaction.LiveSet.init(allocator);
    defer live.deinit();
    var keys = names.keyIterator();
    while (keys.next()) |key| {
        const id = session_object_id.ObjectId.fromHex(key.*) catch continue;
        try live.put(id.bytes, {});
    }
    return packs.compact(&live);
}

fn freeNames(allocator: std.mem.Allocator, names: *std.StringHashMap(void)) void {
    var it = names.keyIterator();
    while (it.next()) |key| {
        allocator.free(key.*);
    }
    names.deinit();
}
