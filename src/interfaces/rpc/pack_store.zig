//! A disk history's pack store: the page and blob objects the checkpoint
//! engine emits, kept in append-only `pack-N.pack` files with a sorted
//! `pack-N.idx` beside each, instead of one loose file per 4 KiB page.
//!
//! Objects put during a checkpoint wait in memory and reach disk when the
//! recorder syncs its object space: the pack is appended and synced first,
//! then the index is written atomically, so a crash leaves either the whole
//! pack indexed or a pack the next open re-indexes from its bytes. A pack
//! file is never changed once sealed; compaction writes a new pack of the
//! live objects and only then removes the packs it replaces.
const builtin = @import("builtin");
const std = @import("std");

const history = @import("ra8_host").history;
const history_bind = @import("history_bind.zig");
const history_live = @import("history_live.zig");
const history_maint = @import("history_maint.zig");
const object_read = @import("object_read.zig");
const ra8_chip = @import("ra8_chip");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");

const pack_file = history.pack_file;
const compaction = @import("ra8_session").history_compaction;
const ObjectId = @import("ra8_session").history_object_id.ObjectId;
const pack_index = @import("ra8_session").history_pack_index;
const session_pack = @import("ra8_session").history_pack;

pub const Report = struct {
    packs_removed: usize = 0,
    objects_copied: usize = 0,
    bytes_before: u64 = 0,
    bytes_after: u64 = 0,
};

pub const PackStore = struct {
    gpa: std.mem.Allocator,
    store: history.storage.Store,
    bytes: pack_file.Storage,
    sealed: std.ArrayList(pack_index.Index) = .empty,
    next_id: u32 = 1,
    /// The pack being built: header, then one record per pending object.
    building: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(pack_index.Entry) = .empty,
    /// O(1) index from object id bytes into `entries`, cleared on `seal()`.
    pending_index: std.AutoHashMapUnmanaged([16]u8, usize) = .empty,
    /// When true, `put` reads and compares existing bytes on duplicate IDs
    /// (default in Debug/ReleaseSafe). When false, `put` verifies `id` and
    /// skips disk decompression on duplicates.
    verify_duplicates: bool = (builtin.mode == .debug or builtin.mode == .safe),

    /// Opens the store over `session`'s object space, loading every sealed
    /// pack's index and rebuilding one that is missing or damaged.
    pub fn open(gpa: std.mem.Allocator, session: *history.session.Session) !*PackStore {
        const self = try gpa.create(PackStore);
        self.* = .{ .gpa = gpa, .store = history.storage.Store.from(session), .bytes = pack_file.storage(session) };
        errdefer self.close();
        var names: Names = .{ .gpa = gpa };
        defer names.deinit();
        try self.store.vtable.list(self.store.context, .objects, .{ .context = &names, .visit = &Names.visit });
        for (names.tmps.items) |tmp| {
            try self.store.vtable.remove(self.store.context, .objects, tmp);
        }
        std.mem.sort(u32, names.packs.items, {}, std.sort.asc(u32));
        for (names.packs.items) |id| {
            try self.load(id);
        }
        return self;
    }

    /// Writes any pending objects and frees the store.
    pub fn close(self: *PackStore) void {
        self.seal() catch |err| std.log.warn("history: pack seal on close failed: {s}", .{@errorName(err)});
        for (self.sealed.items) |*index| {
            index.deinit(self.gpa);
        }
        self.sealed.deinit(self.gpa);
        self.building.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.pending_index.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Whether the object is held, sealed or waiting.
    pub fn has(self: *const PackStore, id: ObjectId) bool {
        if (self.pending_index.contains(id.bytes)) return true;
        for (self.sealed.items) |*index| if (index.lookup(id) != null) return true;
        return false;
    }

    fn checkDuplicate(self: *PackStore, id: ObjectId, data: []const u8) !bool {
        if (!self.verify_duplicates) {
            if (!ObjectId.compute(data).eql(id)) return error.ForgedIdentity;
            return self.has(id);
        }
        if (try self.get(self.gpa, id)) |existing| {
            defer self.gpa.free(existing);
            if (!std.mem.eql(u8, existing, data)) return error.ObjectConflict;
            if (!ObjectId.compute(data).eql(id)) return error.ForgedIdentity;
            return true;
        }
        if (!ObjectId.compute(data).eql(id)) return error.ForgedIdentity;
        return false;
    }

    /// Queues one object for the next seal; verifies full bytes when already held
    /// in `verify_duplicates` mode, otherwise skips disk decompression on duplicates.
    pub fn put(self: *PackStore, id: ObjectId, data: []const u8) !void {
        if (try self.checkDuplicate(id, data)) return;
        if (self.building.items.len == 0) {
            var w: std.Io.Writer.Allocating = .fromArrayList(self.gpa, &self.building);
            defer self.building = w.toArrayList();
            try session_pack.writeHeader(&w.writer, self.next_id);
        }
        const offset = self.building.items.len;
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        try self.pending_index.ensureUnusedCapacity(self.gpa, 1);
        var w: std.Io.Writer.Allocating = .fromArrayList(self.gpa, &self.building);
        defer self.building = w.toArrayList();
        const total = try session_pack.encodeRecord(self.gpa, &w.writer, id, session_pack.flags.page, data);
        const idx = self.entries.items.len;
        self.entries.appendAssumeCapacity(.{
            .object_id = id,
            .xxh3_prefilter = id.prefilter(),
            .pack_offset = offset,
            .compressed_len = @intCast(total - session_pack.record_overhead),
            .uncompressed_len = @intCast(data.len),
        });
        self.pending_index.putAssumeCapacity(id.bytes, idx);
    }

    /// Makes the pending objects durable: atomic pack temp+sync+rename first, then its index.
    pub fn seal(self: *PackStore) !void {
        if (self.entries.items.len == 0) return;
        var leaf: [32]u8 = undefined;
        const pack_leaf = try packName(&leaf, self.next_id, "pack");
        try self.bytes.writeAtomic(self.bytes.context, pack_leaf, self.building.items);
        if (try self.bytes.length(self.bytes.context, pack_leaf) != self.building.items.len) return error.TruncatedPack;
        try self.writeIndex(self.next_id, self.entries.items);
        const owned = try self.gpa.dupe(pack_index.Entry, self.entries.items);
        errdefer self.gpa.free(owned);
        std.mem.sort(pack_index.Entry, owned, {}, pack_index.Entry.order);
        try self.sealed.append(self.gpa, .{ .pack_id = self.next_id, .entries = owned });
        self.next_id += 1;
        self.building.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
        self.pending_index.clearRetainingCapacity();
    }

    /// The bytes of the object, read from its pack or the waiting buffer;
    /// null when the store does not hold it. The caller owns the bytes.
    pub fn get(self: *PackStore, allocator: std.mem.Allocator, id: ObjectId) !?[]u8 {
        if (self.pending_index.get(id.bytes)) |idx| {
            const entry = self.entries.items[idx];
            const want: usize = session_pack.record_overhead + entry.compressed_len;
            const start: usize = @intCast(entry.pack_offset);
            if (start > self.building.items.len or want > self.building.items.len - start) return error.TruncatedPack;
            return try decodeVerified(allocator, id, entry, self.building.items[start .. start + want]);
        }
        for (self.sealed.items) |*index| {
            const entry = index.lookup(id) orelse continue;
            var leaf: [32]u8 = undefined;
            const pack_leaf = try packName(&leaf, index.pack_id, "pack");
            const want: usize = session_pack.record_overhead + entry.compressed_len;
            const buf = try allocator.alloc(u8, want);
            defer allocator.free(buf);
            const got = try self.bytes.readAt(self.bytes.context, pack_leaf, entry.pack_offset, buf);
            if (got != want) return error.TruncatedPack;
            return try decodeVerified(allocator, id, entry, buf);
        }
        return null;
    }

    fn decodeVerified(
        allocator: std.mem.Allocator,
        expected_id: ObjectId,
        entry: pack_index.Entry,
        bytes: []const u8,
    ) ![]u8 {
        const got = try session_pack.decodeRecordFromSlice(allocator, bytes);
        var rec = got.record;
        errdefer rec.deinit(allocator);
        if (got.consumed != bytes.len) return error.CorruptPack;
        if (rec.compressed_len != entry.compressed_len or
            rec.uncompressed_len != entry.uncompressed_len) return error.CorruptPack;
        if (!rec.object_id.eql(expected_id)) return error.ForgedIdentity;
        if (!ObjectId.compute(rec.data).eql(expected_id)) return error.ForgedIdentity;
        return rec.data;
    }

    /// Compacts the sealed packs against `live`: a pack more than 30% dead
    /// has its live objects copied into one new pack, durable and indexed
    /// before the old packs go. Objects waiting to be sealed are untouched.
    pub fn compact(self: *PackStore, live: *const compaction.LiveSet) !Report {
        var plan = try compaction.planCompaction(self.gpa, self.sealed.items, live, self.next_id);
        defer plan.deinit(self.gpa);
        var report: Report = .{};
        for (plan.pack_stats) |s| {
            report.bytes_before += s.total_bytes;
        }
        if (plan.obsolete_packs.len == 0) return report;

        var pack: std.ArrayList(u8) = .empty;
        defer pack.deinit(self.gpa);
        var entries: std.ArrayList(pack_index.Entry) = .empty;
        defer entries.deinit(self.gpa);
        {
            var w: std.Io.Writer.Allocating = .fromArrayList(self.gpa, &pack);
            defer pack = w.toArrayList();
            try session_pack.writeHeader(&w.writer, plan.new_pack_id);
            for (plan.copy_objects) |item| {
                const data = (try self.get(self.gpa, item.object_id)) orelse return error.ObjectMissing;
                defer self.gpa.free(data);
                const offset = w.writer.end;
                const total = try session_pack.encodeRecord(
                    self.gpa,
                    &w.writer,
                    item.object_id,
                    session_pack.flags.page,
                    data,
                );
                try entries.append(self.gpa, .{
                    .object_id = item.object_id,
                    .xxh3_prefilter = item.object_id.prefilter(),
                    .pack_offset = offset,
                    .compressed_len = @intCast(total - session_pack.record_overhead),
                    .uncompressed_len = item.uncompressed_len,
                });
            }
        }
        if (entries.items.len > 0) {
            var leaf: [32]u8 = undefined;
            const pack_leaf = try packName(&leaf, plan.new_pack_id, "pack");
            try self.bytes.writeAtomic(self.bytes.context, pack_leaf, pack.items);
            if (try self.bytes.length(self.bytes.context, pack_leaf) != pack.items.len) return error.TruncatedPack;
            try self.writeIndex(plan.new_pack_id, entries.items);
            const owned = try self.gpa.dupe(pack_index.Entry, entries.items);
            errdefer self.gpa.free(owned);
            std.mem.sort(pack_index.Entry, owned, {}, pack_index.Entry.order);
            try self.sealed.append(self.gpa, .{ .pack_id = plan.new_pack_id, .entries = owned });
            self.next_id = plan.new_pack_id + 1;
            report.objects_copied = entries.items.len;
            report.bytes_after = pack.items.len;
        }
        for (plan.obsolete_packs) |old| {
            try self.drop(old);
        }
        report.packs_removed = plan.obsolete_packs.len;
        return report;
    }

    fn drop(self: *PackStore, pack_id: u32) !void {
        var leaf: [32]u8 = undefined;
        // The index goes first: a pack without one is rebuilt on open, an
        // index without a pack would name bytes that are gone.
        try self.store.vtable.remove(self.store.context, .objects, try packName(&leaf, pack_id, "idx"));
        try self.store.vtable.remove(self.store.context, .objects, try packName(&leaf, pack_id, "pack"));
        for (self.sealed.items, 0..) |*index, i| {
            if (index.pack_id != pack_id) continue;
            index.deinit(self.gpa);
            _ = self.sealed.orderedRemove(i);
            return;
        }
    }

    fn writeIndex(self: *PackStore, pack_id: u32, entries: []const pack_index.Entry) !void {
        var buf: std.Io.Writer.Allocating = .init(self.gpa);
        defer buf.deinit();
        try pack_index.encode(self.gpa, &buf.writer, pack_id, entries);
        var leaf: [32]u8 = undefined;
        try self.bytes.writeAtomic(self.bytes.context, try packName(&leaf, pack_id, "idx"), buf.written());
    }

    fn load(self: *PackStore, pack_id: u32) !void {
        var leaf: [32]u8 = undefined;
        const idx_leaf = try packName(&leaf, pack_id, "idx");
        var index = self.readIndex(pack_id, idx_leaf) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => try self.rebuild(pack_id),
        };
        errdefer index.deinit(self.gpa);
        try self.validatePack(pack_id, index.entries);
        try self.sealed.append(self.gpa, index);
        self.next_id = @max(self.next_id, pack_id + 1);
    }

    fn validatePack(self: *PackStore, pack_id: u32, entries: []const pack_index.Entry) !void {
        var leaf: [32]u8 = undefined;
        const pack_leaf = try packName(&leaf, pack_id, "pack");
        const len = try self.bytes.length(self.bytes.context, pack_leaf);
        if (len < session_pack.header_len) return error.TruncatedPack;
        var hdr: [session_pack.header_len]u8 = undefined;
        if (try self.bytes.readAt(self.bytes.context, pack_leaf, 0, &hdr) != hdr.len) return error.TruncatedPack;
        if (try session_pack.readHeader(&hdr) != pack_id) return error.CorruptPack;
        var expected_len: u64 = session_pack.header_len;
        for (entries) |entry| {
            if (entry.pack_offset < session_pack.header_len) return error.CorruptIndex;
            const span: u64 = @as(u64, session_pack.record_overhead) + entry.compressed_len;
            if (entry.pack_offset > len or span > len - entry.pack_offset) return error.TruncatedPack;
            expected_len += span;
        }
        if (len < expected_len) return error.TruncatedPack;
        if (len != expected_len) return error.CorruptPack;
    }

    fn readIndex(self: *PackStore, pack_id: u32, leaf: []const u8) !pack_index.Index {
        const len = try self.bytes.length(self.bytes.context, leaf);
        const buf = try self.gpa.alloc(u8, @intCast(len));
        defer self.gpa.free(buf);
        if (try self.bytes.readAt(self.bytes.context, leaf, 0, buf) != buf.len) return error.TruncatedIndex;
        var index = try pack_index.decode(self.gpa, buf);
        errdefer index.deinit(self.gpa);
        if (index.pack_id != pack_id) return error.CorruptIndex;
        return index;
    }

    fn rebuild(self: *PackStore, pack_id: u32) !pack_index.Index {
        var leaf: [32]u8 = undefined;
        const pack_leaf = try packName(&leaf, pack_id, "pack");
        const len = try self.bytes.length(self.bytes.context, pack_leaf);
        const buf = try self.gpa.alloc(u8, @intCast(len));
        defer self.gpa.free(buf);
        if (try self.bytes.readAt(self.bytes.context, pack_leaf, 0, buf) != buf.len) return error.TruncatedPack;
        var index = try pack_index.rebuildFromPack(self.gpa, buf);
        errdefer index.deinit(self.gpa);
        if (index.pack_id != pack_id) return error.CorruptPack;
        try self.writeIndex(pack_id, index.entries);
        return index;
    }
};

/// The leaf of pack `id`'s `ext` file (`pack` or `idx`).
fn packName(buf: *[32]u8, id: u32, ext: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "pack-{d:0>6}.{s}", .{ id, ext });
}

const Names = struct {
    gpa: std.mem.Allocator,
    packs: std.ArrayList(u32) = .empty,
    tmps: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Names) void {
        for (self.tmps.items) |leaf| {
            self.gpa.free(leaf);
        }
        self.tmps.deinit(self.gpa);
        self.packs.deinit(self.gpa);
    }

    fn visit(context: *anyopaque, name: []const u8, size: u64) anyerror!void {
        _ = size;
        const self: *Names = @ptrCast(@alignCast(context));
        if (!std.mem.startsWith(u8, name, "pack-")) return;
        if (std.mem.endsWith(u8, name, ".tmp")) {
            const copy = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(copy);
            try self.tmps.append(self.gpa, copy);
            return;
        }
        if (!std.mem.endsWith(u8, name, ".pack")) return;
        const id = std.fmt.parseInt(u32, name[5 .. name.len - 5], 10) catch return;
        try self.packs.append(self.gpa, id);
    }
};

test "objects wait unsealed, then seal into an indexed pack" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const a = object(1);
    const id_a = ObjectId.compute(&a);
    {
        const bind = try openBind(gpa, root);
        try bind.packs.put(id_a, &a);
        try std.testing.expect(bind.packs.has(id_a));
        // Still waiting: readable, but no pack is on disk yet.
        const waiting = (try bind.packs.get(gpa, id_a)).?;
        gpa.free(waiting);
        try std.testing.expectEqual(@as(usize, 0), bind.packs.sealed.items.len);
        try bind.packs.seal();
        try std.testing.expectEqual(@as(usize, 1), bind.packs.sealed.items.len);
        const got = (try bind.packs.get(gpa, id_a)).?;
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, &a, got);
        _ = try bind.close();
    }
}

test "compaction rewrites a mostly dead pack into the live objects" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        const packs = bind.packs;
        var ids: [4]ObjectId = undefined;
        for (&ids, 0..) |*id, i| {
            const bytes = object(@intCast(i * 7 + 1));
            id.* = ObjectId.compute(&bytes);
            try packs.put(id.*, &bytes);
        }
        try packs.seal();
        // One of four objects is live: 75% of the pack is garbage.
        var live = compaction.LiveSet.init(gpa);
        defer live.deinit();
        try live.put(ids[2].bytes, {});
        const report = try packs.compact(&live);
        try std.testing.expectEqual(@as(usize, 1), report.packs_removed);
        try std.testing.expectEqual(@as(usize, 1), report.objects_copied);
        try std.testing.expect(report.bytes_after < report.bytes_before);
        try std.testing.expect(packs.has(ids[2]));
        try std.testing.expect(!packs.has(ids[0]));
        const bytes = object(2 * 7 + 1);
        const kept = (try packs.get(gpa, ids[2])).?;
        defer gpa.free(kept);
        try std.testing.expectEqualSlices(u8, &bytes, kept);

        // Everything live: nothing to do.
        try live.put(ids[2].bytes, {});
        const again = try packs.compact(&live);
        try std.testing.expectEqual(@as(usize, 0), again.packs_removed);
    }
    _ = try bind.close();
}

test "put refuses corrupt sealed pack payload without overwriting" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const a = object(11);
    const id_a = ObjectId.compute(&a);

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        try bind.packs.put(id_a, &a);
        try bind.packs.seal();

        var leaf_buf: [32]u8 = undefined;
        const pack_leaf = try packName(&leaf_buf, 1, "pack");
        const store = ra8_host.history.storage.Store.from(&bind.session);
        const before = try object_read.read(store, gpa, pack_leaf);
        defer gpa.free(before);

        var corrupted = try gpa.dupe(u8, before);
        defer gpa.free(corrupted);
        corrupted[ra8_session.history_pack.header_len + ra8_session.history_pack.record_header_len] ^= 0x01;
        try overwriteObjectFile(store, pack_leaf, corrupted);

        try std.testing.expectError(error.CorruptCrc, bind.packs.put(id_a, &a));
        try std.testing.expectEqual(@as(usize, 0), bind.packs.entries.items.len);
        const after = try object_read.read(store, gpa, pack_leaf);
        defer gpa.free(after);
        try std.testing.expectEqualSlices(u8, corrupted, after);
    }
    _ = try bind.close();
}

test "put refuses pending full-byte mismatch and forged fresh identity, and get refuses forged index" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const a = object(21);
    const b = object(39);
    const id_a = ObjectId.compute(&a);
    const id_b = ObjectId.compute(&b);
    const id_c = ObjectId.compute("other genuine payload");

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        try std.testing.expectError(error.ForgedIdentity, bind.packs.put(id_c, &b));
        try std.testing.expect(!bind.packs.has(id_c));
        try bind.packs.put(id_a, &a);
        try std.testing.expectError(error.ObjectConflict, bind.packs.put(id_a, &b));
        const still_a = (try bind.packs.get(gpa, id_a)).?;
        defer gpa.free(still_a);
        try std.testing.expectEqualSlices(u8, &a, still_a);

        try bind.packs.put(id_b, &b);
        try bind.packs.seal();
        const entry_a = bind.packs.sealed.items[0].lookup(id_a).?;
        const entry_b = bind.packs.sealed.items[0].lookup(id_b).?;
        const forged_entries = [_]ra8_session.history_pack_index.Entry{
            entry_a,
            .{
                .object_id = id_c,
                .xxh3_prefilter = id_c.prefilter(),
                .pack_offset = entry_b.pack_offset,
                .compressed_len = entry_b.compressed_len,
                .uncompressed_len = entry_b.uncompressed_len,
            },
        };
        var idx_buf: std.Io.Writer.Allocating = .init(gpa);
        defer idx_buf.deinit();
        try ra8_session.history_pack_index.encode(gpa, &idx_buf.writer, 1, &forged_entries);
        try ra8_host.history.pack_file.writeAtomic(&bind.session, "pack-000001.idx", idx_buf.written());

        const reopened = try pack_store.PackStore.open(gpa, &bind.session);
        defer reopened.close();
        try std.testing.expectError(error.ForgedIdentity, reopened.get(gpa, id_c));
        try std.testing.expectError(error.ForgedIdentity, reopened.put(id_c, "other genuine payload"));
    }
    _ = try bind.close();
}

const PackFault = struct {
    inner: ra8_host.history.pack_file.Storage,
    fail_ext: ?[]const u8 = null,
    err: anyerror = error.NoSpaceLeft,
    reads: usize = 0,

    fn cast(ctx: *anyopaque) *PackFault {
        return @ptrCast(@alignCast(ctx));
    }
    fn storage(self: *PackFault) ra8_host.history.pack_file.Storage {
        return .{
            .context = self,
            .append = struct {
                fn f(c: *anyopaque, l: []const u8, b: []const u8) anyerror!void {
                    return cast(c).inner.append(cast(c).inner.context, l, b);
                }
            }.f,
            .readAt = struct {
                fn f(c: *anyopaque, l: []const u8, o: u64, d: []u8) anyerror!usize {
                    cast(c).reads += 1;
                    return cast(c).inner.readAt(cast(c).inner.context, l, o, d);
                }
            }.f,
            .length = struct {
                fn f(c: *anyopaque, l: []const u8) anyerror!u64 {
                    return cast(c).inner.length(cast(c).inner.context, l);
                }
            }.f,
            .sync = struct {
                fn f(c: *anyopaque, l: []const u8) anyerror!void {
                    return cast(c).inner.sync(cast(c).inner.context, l);
                }
            }.f,
            .writeAtomic = struct {
                fn f(c: *anyopaque, l: []const u8, b: []const u8) anyerror!void {
                    if (cast(c).fail_ext) |ext| if (std.mem.endsWith(u8, l, ext)) return cast(c).err;
                    return cast(c).inner.writeAtomic(cast(c).inner.context, l, b);
                }
            }.f,
        };
    }
};

fn encodePageManifest(
    gpa: std.mem.Allocator,
    pos: ra8_chip.core.scheduler.Position,
    cp_id: u32,
    obj: ObjectId,
) ![]u8 {
    var pages = [_]ra8_session.history_manifest.PageRef{.{ .space = .cpu0_sram, .page_index = 0, .object = obj }};
    const man = ra8_session.history_manifest.Manifest{
        .position = pos,
        .checkpoint_id = cp_id,
        .picture = null,
        .pages = &pages,
        .blobs = &.{},
        .root_hash = ra8_session.history_manifest.computeMerkleRoot(pos, cp_id, null, &pages, &.{}),
    };
    var buf: std.Io.Writer.Allocating = .init(gpa);
    errdefer buf.deinit();
    try ra8_session.history_manifest.encode(&man, &buf.writer);
    return buf.toOwnedSlice();
}

fn overwriteObjectFile(store: ra8_host.history.storage.Store, leaf: []const u8, bytes: []const u8) !void {
    const f = try store.vtable.open(store.context, .objects, leaf, .update);
    defer f.vtable.close(f.context);
    try f.vtable.truncate(f.context, 0);
    try f.vtable.write(f.context, 0, bytes);
    try f.vtable.sync(f.context);
}

test "seal fault on pack or index is atomic, retry-idempotent, and open cleans stale tmp" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const a = object(61);
    const b = object(93);
    const id_a = ObjectId.compute(&a);
    const id_b = ObjectId.compute(&b);

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        var fault: PackFault = .{ .inner = bind.packs.bytes };
        bind.packs.bytes = fault.storage();
        defer bind.packs.bytes = fault.inner;

        try bind.packs.put(id_a, &a);
        try bind.packs.put(id_b, &b);
        const expected_len = bind.packs.building.items.len;

        fault.fail_ext = ".pack";
        try std.testing.expectError(error.NoSpaceLeft, bind.packs.seal());
        try std.testing.expectEqual(@as(usize, 0), bind.packs.sealed.items.len);
        var dir = try ra8_host.history.paths.area(&bind.session, .objects);
        defer dir.close(std.testing.io);
        try std.testing.expectError(error.FileNotFound, dir.statFile(std.testing.io, "pack-000001.pack", .{}));
        try std.testing.expectError(error.FileNotFound, dir.statFile(std.testing.io, "pack-000001.pack.tmp", .{}));

        fault.fail_ext = ".idx";
        fault.err = error.InjectedIndexFault;
        try std.testing.expectError(error.InjectedIndexFault, bind.packs.seal());
        const pack_stat = try dir.statFile(std.testing.io, "pack-000001.pack", .{});
        try std.testing.expectEqual(@as(u64, expected_len), pack_stat.size);

        fault.fail_ext = null;
        try bind.packs.seal();
        const pack_stat2 = try dir.statFile(std.testing.io, "pack-000001.pack", .{});
        try std.testing.expectEqual(@as(u64, expected_len), pack_stat2.size);

        try dir.deleteFile(std.testing.io, "pack-000001.idx");
        try dir.writeFile(std.testing.io, .{ .sub_path = "pack-000002.pack.tmp", .data = "stale-crash-tmp" });
        const reopened = try pack_store.PackStore.open(gpa, &bind.session);
        defer reopened.close();
        try std.testing.expectError(error.FileNotFound, dir.statFile(std.testing.io, "pack-000002.pack.tmp", .{}));
        const got_b = (try reopened.get(gpa, id_b)).?;
        defer gpa.free(got_b);
        try std.testing.expectEqualSlices(u8, &b, got_b);
    }
    _ = try bind.close();
}

test "reopen refuses truncated or corrupt pack under valid idx and corrupt manifest halts compaction" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const a = object(5);
    const b = object(29);
    const id_a = ObjectId.compute(&a);
    const id_b = ObjectId.compute(&b);

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        try bind.packs.put(id_a, &a);
        try bind.packs.put(id_b, &b);
        try bind.packs.seal();

        const store = ra8_host.history.storage.Store.from(&bind.session);
        const intact = try object_read.read(store, gpa, "pack-000001.pack");
        defer gpa.free(intact);
        const e0 = bind.packs.sealed.items[0].lookup(id_a).?;
        const e1 = bind.packs.sealed.items[0].lookup(id_b).?;
        const cut: usize = @intCast(@max(e0.pack_offset + 32 + e0.compressed_len, e1.pack_offset) - 1);
        try overwriteObjectFile(store, "pack-000001.pack", intact[0..cut]);
        try std.testing.expectError(error.TruncatedPack, pack_store.PackStore.open(gpa, &bind.session));

        var bad_hdr = try gpa.dupe(u8, intact);
        defer gpa.free(bad_hdr);
        bad_hdr[0] ^= 0xFF;
        try overwriteObjectFile(store, "pack-000001.pack", bad_hdr);
        try std.testing.expectError(error.BadMagic, pack_store.PackStore.open(gpa, &bind.session));
        try overwriteObjectFile(store, "pack-000001.pack", intact);

        var rec = try ra8_session.history_recorder.Recorder.init(gpa, bind.storage, .{});
        defer rec.deinit();
        rec.observe(0);
        rec.objects = bind.objects;
        const pos0 = ra8_chip.core.scheduler.Position{ .branch = 0, .r = 2 };
        const valid_man = try encodePageManifest(gpa, pos0, 1, id_a);
        defer gpa.free(valid_man);
        try rec.checkpointRecords(.{ .position = pos0, .seq = 1 }, 1, "cp-state", null, valid_man);
        try rec.commit(1);
        valid_man[16] ^= 0x01;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("cp-state", &digest, .{});
        const man_leaf = ra8_session.history_manifest.objectName(digest[0..16].*);
        try overwriteObjectFile(store, &man_leaf, valid_man);

        try std.testing.expectError(error.BadCrc, ra8_host.history.prune.orphans(store, gpa, bind_mod.prune_referrer));
        try std.testing.expectError(
            error.BadCrc,
            history_live.compactPacksWithReferrer(store, gpa, bind.packs, bind_mod.prune_referrer),
        );
    }
    _ = try bind.close();
}

test "child-safe thinning and compaction keep fork-base and child pages; ephemeral close leaves 0 bytes" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    const eph = try bind_mod.Bind.open(gpa, std.testing.io, root, .{ .kept = false });
    const d = object(3);
    try eph.packs.put(ObjectId.compute(&d), &d);
    try eph.packs.seal();
    try eph.storage.append(eph.storage.context, "ephemeral");
    try eph.storage.flush(eph.storage.context);
    try std.testing.expectEqual(ra8_host.history.session.Outcome.deleted, try eph.close());
    var base = try ra8_host.history.base.Base.existing(gpa, std.testing.io, root, .cache);
    var it = try ra8_host.history.catalog.Iterator.init(&base);
    try std.testing.expect((try it.next()) == null);
    base.close();

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        const store = ra8_host.history.storage.Store.from(&bind.session);
        var rec = try ra8_session.history_recorder.Recorder.init(gpa, bind.storage, .{});
        defer rec.deinit();
        rec.observe(0);
        rec.objects = bind.objects;

        const child_id = try bind.graph.addBranch(0, .{ .branch = 0, .r = 11 }, .writes, 100);
        var cnode = bind.graph.get(child_id).?;
        cnode.recorded_end = .{ .branch = child_id, .r = 40 };
        try bind.graph.insertNode(cnode);

        var ids: [6]ObjectId = undefined;
        for (&ids, 0..) |*id, i| {
            const page = object(@intCast(i * 13 + 7));
            id.* = ObjectId.compute(&page);
            try bind.packs.put(id.*, &page);
        }
        try bind.packs.seal();

        const rounds = [_]u64{ 0, 10, 12, 14, 1000, 35 };
        const branches = [_]u32{ 0, 0, 0, 0, 0, child_id };
        for (rounds, branches, 0..) |r, br, i| {
            const pos = ra8_chip.core.scheduler.Position{ .branch = br, .r = r };
            const man = try encodePageManifest(gpa, pos, @intCast(i), ids[i]);
            defer gpa.free(man);
            var sb: [16]u8 = undefined;
            const st = try std.fmt.bufPrint(&sb, "cp-{d}", .{i});
            try rec.checkpointRecords(.{ .position = pos, .seq = @intCast(i + 1) }, @intCast(i), st, null, man);
        }
        try rec.commit(1);

        const thin_rep = try history_maint.thin(gpa, store, &bind.graph, 2000);
        try std.testing.expectEqual(@as(usize, 2), thin_rep.dropped);
        try std.testing.expectError(error.NotConfirmed, history_maint.reroot(gpa, store, &bind.graph, 4, false));

        const comp_rep = try history_live.compactPacksWithReferrer(store, gpa, bind.packs, bind_mod.prune_referrer);
        try std.testing.expectEqual(@as(usize, 1), comp_rep.packs_removed);
        try std.testing.expectEqual(@as(usize, 4), comp_rep.objects_copied);
        try std.testing.expect(bind.packs.has(ids[1]) and bind.packs.has(ids[5]));
        try std.testing.expect(!bind.packs.has(ids[2]) and !bind.packs.has(ids[3]));

        const rr_rep = try history_maint.reroot(gpa, store, &bind.graph, 4, true);
        try std.testing.expectEqual(@as(usize, 2), rr_rep.dropped);
        try std.testing.expectEqual(@as(usize, 2), rr_rep.kept);
    }
    _ = try bind.close();
}

const bind_mod = history_bind;
const pack_store = @This();

fn object(seed: u8) [64]u8 {
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*b, i| {
        b.* = seed +% @as(u8, @intCast(i));
    }
    return bytes;
}

fn openBind(gpa: std.mem.Allocator, root: []const u8) !*bind_mod.Bind {
    return bind_mod.Bind.open(gpa, std.testing.io, root, .{ .kept = true });
}

fn closeBindOnErr(bind: *bind_mod.Bind) void {
    _ = bind.close() catch |err| {
        std.log.err("pack_store: test bind.close cleanup failed: {s}", .{@errorName(err)});
    };
}

test "compact frees pack buffer on error without leaking" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        const packs = bind.packs;
        var ids: [4]ObjectId = undefined;
        for (&ids, 0..) |*id, i| {
            const bytes = object(@intCast(i * 17 + 3));
            id.* = ObjectId.compute(&bytes);
            try packs.put(id.*, &bytes);
        }
        try packs.seal();

        // Corrupt the sealed pack after header so compaction allocates pack buffer
        // (and writes at least one record/header) before hitting error.CorruptCrc.
        var leaf_buf: [32]u8 = undefined;
        const pack_leaf = try packName(&leaf_buf, 1, "pack");
        const store = ra8_host.history.storage.Store.from(&bind.session);
        const before = try object_read.read(store, gpa, pack_leaf);
        defer gpa.free(before);
        const corrupted = try gpa.dupe(u8, before);
        defer gpa.free(corrupted);
        const e_last = packs.sealed.items[0].entries[packs.sealed.items[0].entries.len - 1];
        const flip_at: usize = @intCast(e_last.pack_offset + ra8_session.history_pack.record_header_len);
        corrupted[flip_at] ^= 0x01;
        try overwriteObjectFile(store, pack_leaf, corrupted);

        var live = compaction.LiveSet.init(gpa);
        defer live.deinit();
        // Two live objects out of four (50% dead > 30% threshold); one is valid,
        // the last entry is corrupted so compact errors mid-loop.
        const first_id = packs.sealed.items[0].entries[0].object_id;
        const last_id = e_last.object_id;
        try live.put(first_id.bytes, {});
        try live.put(last_id.bytes, {});
        try std.testing.expectError(error.CorruptCrc, packs.compact(&live));
    }
    _ = try bind.close();
}

test "duplicate put skips disk reads when verify_duplicates is off and pending_index tracks entries" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    const bind = try openBind(gpa, root);
    errdefer closeBindOnErr(bind);
    {
        const packs = bind.packs;
        var fault: PackFault = .{ .inner = packs.bytes };
        packs.bytes = fault.storage();
        defer packs.bytes = fault.inner;
        packs.verify_duplicates = false;

        var ids: [32]ObjectId = undefined;
        var payloads: [32][64]u8 = undefined;
        for (&ids, &payloads, 0..) |*id, *buf, i| {
            buf.* = object(@intCast(i * 5 + 1));
            id.* = ObjectId.compute(buf);
            try packs.put(id.*, buf);
        }
        try std.testing.expectEqual(@as(usize, 32), packs.pending_index.count());
        try std.testing.expectEqual(@as(usize, 32), packs.entries.items.len);

        // Pending duplicate put and forged identity check.
        try packs.put(ids[17], &payloads[17]);
        try std.testing.expectEqual(@as(usize, 32), packs.entries.items.len);
        try std.testing.expectError(error.ForgedIdentity, packs.put(ids[17], &payloads[18]));
        const got_pending = (try packs.get(gpa, ids[17])).?;
        defer gpa.free(got_pending);
        try std.testing.expectEqualSlices(u8, &payloads[17], got_pending);

        try packs.seal();
        try std.testing.expectEqual(@as(usize, 0), packs.pending_index.count());
        try std.testing.expectEqual(@as(usize, 0), packs.entries.items.len);

        // Sealed duplicate put must perform zero disk reads.
        fault.reads = 0;
        try packs.put(ids[0], &payloads[0]);
        try packs.put(ids[31], &payloads[31]);
        try std.testing.expectEqual(@as(usize, 0), fault.reads);
        try std.testing.expectEqual(@as(usize, 0), packs.entries.items.len);
        try std.testing.expectError(error.ForgedIdentity, packs.put(ids[0], &payloads[1]));

        // Normal compaction after deduplicated puts still succeeds.
        var live = compaction.LiveSet.init(gpa);
        defer live.deinit();
        try live.put(ids[5].bytes, {});
        const rep = try packs.compact(&live);
        try std.testing.expectEqual(@as(usize, 1), rep.packs_removed);
        try std.testing.expectEqual(@as(usize, 1), rep.objects_copied);
        try std.testing.expect(packs.has(ids[5]));
        try std.testing.expect(!packs.has(ids[0]));
    }
    _ = try bind.close();
}
