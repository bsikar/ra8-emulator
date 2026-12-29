//! Incremental copy-on-write restore and bidirectional checkpoint scrub cache
//! backing the served history bridge.
const std = @import("std");

const history = @import("ra8_host").history;
const history_bridge = @import("history_bridge.zig");
const prefetch_pool = @import("prefetch_pool.zig");
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");

const dirty_pages = ra8_session.history_dirty_pages;
const inc_restore = ra8_session.history_incremental_restore;
const manifest_mod = ra8_session.history_manifest;
const object_id = ra8_session.history_object_id;
const observer_mod = ra8_chip.core.cpu.memory.observer;
const position_mod = ra8_session.history_position;
const scrub_cache = ra8_session.history_scrub_cache;
const store_mod = ra8_chip.core.cpu.memory.store;

pub const Position = position_mod.Position;
pub const WarmSpan = scrub_cache.WarmSpan;

pub const RestoreState = struct {
    scrub: ?scrub_cache.ScrubCache = null,
    resident_manifest: ?manifest_mod.Manifest = null,
    resident_pos: ?Position = null,
    resident_cpu0_retired: u64 = 0,
    resident_cpu1_retired: u64 = 0,
    resident_walk_gen: u64 = 0,
    resident_dirty: ?*dirty_pages.DirtyPages = null,
    dirty_observer: observer_mod.Observer = undefined,
    prev_observer: ?*const observer_mod.Observer = null,
    observed_store: ?*store_mod.Store = null,
    incremental_restores: u64 = 0,
    full_restores: u64 = 0,
    scrub_cache_hits: u64 = 0,

    pub fn deinit(self: *RestoreState, gpa: std.mem.Allocator) void {
        self.detachDirtyObserver(gpa);
        if (self.resident_manifest) |*m| m.deinit(gpa);
        self.resident_manifest = null;
        if (self.scrub) |*s| s.deinit();
        self.scrub = null;
    }

    pub fn attachDirtyObserver(self: *RestoreState, gpa: std.mem.Allocator, store: *store_mod.Store) !void {
        if (self.observed_store != null) return;
        const dirty = try gpa.create(dirty_pages.DirtyPages);
        errdefer gpa.destroy(dirty);
        dirty.* = try dirty_pages.DirtyPages.init(gpa);
        errdefer dirty.deinit();
        self.prev_observer = store.observer;
        dirty.prev_observer = store.observer;
        self.dirty_observer = dirty.storeObserver();
        store.observer = &self.dirty_observer;
        self.resident_dirty = dirty;
        self.observed_store = store;
    }

    pub fn detachDirtyObserver(self: *RestoreState, gpa: std.mem.Allocator) void {
        if (self.observed_store) |store| {
            if (store.observer == &self.dirty_observer) store.observer = self.prev_observer;
            self.observed_store = null;
            self.prev_observer = null;
        }
        if (self.resident_dirty) |dirty| {
            dirty.deinit();
            gpa.destroy(dirty);
            self.resident_dirty = null;
        }
    }

    pub fn ensureScrub(self: *RestoreState, gpa: std.mem.Allocator) *scrub_cache.ScrubCache {
        if (self.scrub == null) {
            self.scrub = scrub_cache.ScrubCache.init(
                gpa,
                scrub_cache.default_max_entries,
                scrub_cache.default_max_bytes,
            );
        }
        return &self.scrub.?;
    }

    pub fn isWarm(self: *const RestoreState, pos: Position) bool {
        const cache = if (self.scrub) |*s| s else return false;
        return cache.isWarm(pos);
    }

    pub fn warmSpans(self: *const RestoreState, branch: u32, out: []WarmSpan) usize {
        const cache = if (self.scrub) |*s| s else return 0;
        return cache.warmSpans(branch, out);
    }

    pub fn hasCachedObject(self: *const RestoreState, object: [16]u8) bool {
        const cache = if (self.scrub) |*s| s else return false;
        return cache.peek(object) != null;
    }

    pub fn recordDelta(
        self: *RestoreState,
        gpa: std.mem.Allocator,
        object: [16]u8,
        pos: Position,
        touched_mask: u64,
        micro_bytes: []const u8,
    ) void {
        const cache = self.ensureScrub(gpa);
        _ = cache.recordDelta(object, pos, touched_mask, micro_bytes) catch return;
    }
};

const CheckpointMeta = struct {
    id: u32 = 0,
    position: Position = .{},
};

fn metaFor(bridge: *const history_bridge.Bridge, digest: [16]u8) CheckpointMeta {
    const facts = bridge.facts_scratch orelse return .{};
    for (facts.checkpoints) |cp| {
        if (std.mem.eql(u8, &cp.object, &digest)) return .{ .id = cp.id, .position = cp.position };
    }
    return .{};
}

fn cloneManifest(gpa: std.mem.Allocator, src: *const manifest_mod.Manifest) !manifest_mod.Manifest {
    const pages = try gpa.dupe(manifest_mod.PageRef, src.pages);
    errdefer gpa.free(pages);
    const blobs = try gpa.dupe(manifest_mod.BlobRef, src.blobs);
    return .{
        .position = src.position,
        .checkpoint_id = src.checkpoint_id,
        .picture = src.picture,
        .pages = pages,
        .blobs = blobs,
        .root_hash = src.root_hash,
    };
}

fn loadTargetManifest(
    bridge: *history_bridge.Bridge,
    id: object_id.ObjectId,
) ?*const manifest_mod.Manifest {
    const cache = bridge.restore_state.ensureScrub(bridge.gpa);
    if (cache.get(id.bytes)) |entry| {
        if (entry.manifest) |*man| return man;
    }
    const man_name = manifest_mod.objectName(id.bytes);
    const bytes = history_bridge.Bridge.readObject(bridge, bridge.gpa, &man_name) catch return null;
    defer bridge.gpa.free(bytes);
    var decoded = manifest_mod.decode(bridge.gpa, bytes) catch return null;
    const cp_id = decoded.checkpoint_id;
    const cp_pos = decoded.position;
    const entry = cache.attachManifest(cp_id, id.bytes, cp_pos, decoded) catch {
        decoded.deinit(bridge.gpa);
        return null;
    };
    return if (entry.manifest) |*man| man else null;
}

fn manifestOf(bridge: *const history_bridge.Bridge, digest: [16]u8) ?*const manifest_mod.Manifest {
    const cache = if (bridge.restore_state.scrub) |*s| s else return null;
    const entry = cache.peek(digest) orelse return null;
    return if (entry.manifest) |*man| man else null;
}

const BridgeObjects = struct {
    bridge: *history_bridge.Bridge,
    owned: std.ArrayList([]u8) = .empty,

    fn deinit(self: *BridgeObjects) void {
        for (self.owned.items) |buf| {
            self.bridge.gpa.free(buf);
        }
        self.owned.deinit(self.bridge.gpa);
    }

    fn store(self: *BridgeObjects) inc_restore.ObjectStore {
        return .{ .context = self, .get = &getObj, .put = &putObj };
    }

    fn getObj(context: *anyopaque, id: object_id.ObjectId) ?[]const u8 {
        const self: *BridgeObjects = @ptrCast(@alignCast(context));
        var name: [object_id.ObjectId.hex_len]u8 = undefined;
        id.formatHex(&name);
        if (self.bridge.ram) |r| return r.get(&name);
        const bytes = history_bridge.Bridge.readObject(self.bridge, self.bridge.gpa, &name) catch return null;
        self.owned.append(self.bridge.gpa, bytes) catch {
            self.bridge.gpa.free(bytes);
            return null;
        };
        return bytes;
    }

    fn putObj(_: *anyopaque, _: object_id.ObjectId, _: []const u8) anyerror!void {
        return error.ReadOnly;
    }
};

fn diffWithDirty(
    gpa: std.mem.Allocator,
    resident: *const manifest_mod.Manifest,
    target: *const manifest_mod.Manifest,
    dirty: ?*const dirty_pages.DirtyPages,
    force_cpu1: bool,
) !manifest_mod.ManifestDiff {
    var pages: std.ArrayList(manifest_mod.PageRef) = .empty;
    defer pages.deinit(gpa);
    var r_idx: usize = 0;
    for (target.pages) |t_page| {
        while (r_idx < resident.pages.len and
            manifest_mod.pageOrder(resident.pages[r_idx], t_page) == .lt) : (r_idx += 1)
        {}
        const same = r_idx < resident.pages.len and
            manifest_mod.pageOrder(resident.pages[r_idx], t_page) == .eq and
            resident.pages[r_idx].object.eql(t_page.object);
        const is_cpu1 = t_page.space == .cpu1_mram or t_page.space == .cpu1_dtcm or t_page.space == .cpu1_ppb;
        const page_dirty = (dirty != null and dirty.?.isDirty(t_page.space, t_page.page_index)) or
            (force_cpu1 and is_cpu1);
        if (!same or page_dirty) try pages.append(gpa, t_page);
    }
    const blobs = try gpa.dupe(manifest_mod.BlobRef, target.blobs);
    errdefer gpa.free(blobs);
    return .{ .pages = try pages.toOwnedSlice(gpa), .blobs = blobs };
}

fn canUseIncremental(bridge: *const history_bridge.Bridge, files: *const ra8_session.board.state.Files) bool {
    const st = &bridge.restore_state;
    if (st.resident_manifest == null) return false;
    const walk_gen: u64 = if (bridge.session.window) |w| w.walk_generation else 0;
    if (walk_gen != st.resident_walk_gen) return false;
    if (st.resident_dirty != null) return true;
    const cur_pos = bridge.session.currentPosition();
    const same_pos = if (st.resident_pos) |rp| std.meta.eql(rp, cur_pos) else false;
    const cpu1_retired: u64 = if (files.pair) |p| p.core.cpu.retired else 0;
    return same_pos and files.cpu.retired == st.resident_cpu0_retired and cpu1_retired == st.resident_cpu1_retired;
}

fn commitResident(
    bridge: *history_bridge.Bridge,
    files: *const ra8_session.board.state.Files,
    target: ?*const manifest_mod.Manifest,
) void {
    const st = &bridge.restore_state;
    if (st.resident_manifest) |*old| old.deinit(bridge.gpa);
    st.resident_manifest = if (target) |t| (cloneManifest(bridge.gpa, t) catch null) else null;
    st.resident_pos = bridge.session.currentPosition();
    st.resident_cpu0_retired = files.cpu.retired;
    st.resident_cpu1_retired = if (files.pair) |p| p.core.cpu.retired else 0;
    st.resident_walk_gen = if (bridge.session.window) |w| w.walk_generation else 0;
    if (st.resident_dirty) |d| d.clearAll();
}

fn tryIncremental(
    bridge: *history_bridge.Bridge,
    files: *ra8_session.board.state.Files,
    target: *const manifest_mod.Manifest,
) bool {
    if (!canUseIncremental(bridge, files)) return false;
    const st = &bridge.restore_state;
    const resident = &(st.resident_manifest orelse return false);
    const cpu1_retired: u64 = if (files.pair) |p| p.core.cpu.retired else 0;
    const force_cpu1 = files.pair != null and cpu1_retired != st.resident_cpu1_retired;
    var diff = diffWithDirty(bridge.gpa, resident, target, st.resident_dirty, force_cpu1) catch return false;
    defer diff.deinit(bridge.gpa);
    var objects: BridgeObjects = .{ .bridge = bridge };
    defer objects.deinit();
    inc_restore.applyDiff(files, diff, objects.store(), null) catch return false;
    if (files.session) |s| {
        s.dropWindow();
        if (s.history) |h| {
            if (!h.edits.restoring) h.edits.clear();
            h.cursor = 0;
        }
    }
    if (st.prev_observer) |prev| prev.barrier(.snapshot_load);
    st.incremental_restores += 1;
    commitResident(bridge, files, target);
    return true;
}

fn recordWindowDeltas(bridge: *history_bridge.Bridge) void {
    const w = bridge.session.window orelse return;
    if (!w.ready() or w.count() == 0) return;
    const cache = if (bridge.restore_state.scrub) |*s| s else return;
    const total = w.count();
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const slot = w.slotAt(i);
        if (slot.kind != .complex) continue;
        const payload = w.trail.slotAt(i);
        if (payload.micro_bytes.len == 0) continue;
        attachDeltaToNearest(cache, slot.pre, payload.micro_bytes);
    }
}

fn attachDeltaToNearest(cache: *scrub_cache.ScrubCache, pos: Position, micro_bytes: []const u8) void {
    var best_obj: ?[16]u8 = null;
    var best_dist: u64 = std.math.maxInt(u64);
    for (cache.entries.items) |entry| {
        if (!entry.covers(pos)) continue;
        const dist = if (pos.r >= entry.position.r) pos.r - entry.position.r else entry.position.r - pos.r;
        if (dist < best_dist) {
            best_dist = dist;
            best_obj = entry.object;
        }
    }
    if (best_obj) |obj| {
        _ = cache.recordDelta(obj, pos, 0, micro_bytes) catch return;
    }
}

fn loadFullBytes(bridge: *history_bridge.Bridge, object: []const u8, id: ?object_id.ObjectId) !struct {
    bytes: []const u8,
    owned: ?[]u8 = null,
    from_cache: bool = false,
} {
    if (id) |oid| {
        const cache = bridge.restore_state.ensureScrub(bridge.gpa);
        if (cache.get(oid.bytes)) |entry| if (entry.bytes.len > 0) {
            bridge.restore_state.scrub_cache_hits += 1;
            return .{ .bytes = entry.bytes, .from_cache = true };
        };
    }
    if (bridge.ram) |r| {
        const bytes = r.get(object) orelse return error.ObjectMissing;
        return .{ .bytes = bytes };
    }
    if (id) |oid| if (bridge.prefetched) |pool| {
        if (pool.take(oid)) |bytes| return .{ .bytes = bytes, .owned = bytes };
    };
    if (bridge.disk) |d| {
        const bytes = try readDiskObject(bridge.gpa, history.storage.Store.from(&d.session), object);
        return .{ .bytes = bytes, .owned = bytes };
    }
    return error.NoHistory;
}

const max_disk_object_bytes: usize = 256 * 1024 * 1024;

fn readDiskObject(gpa: std.mem.Allocator, store: history.storage.Store, object: []const u8) ![]u8 {
    var file = try store.vtable.open(store.context, .objects, object, .read);
    defer file.vtable.close(file.context);
    const len = try file.vtable.length(file.context);
    if (len > max_disk_object_bytes) return error.TooLarge;
    const size = std.math.cast(usize, len) orelse return error.TooLarge;
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = try file.vtable.read(file.context, @intCast(total), buf[total..]);
        if (n == 0) break;
        total += n;
    }
    if (total != buf.len) return error.Truncated;
    return buf;
}

fn cacheFullBytes(
    bridge: *history_bridge.Bridge,
    oid: object_id.ObjectId,
    meta: CheckpointMeta,
    bytes: []const u8,
) void {
    const man = manifestOf(bridge, oid.bytes);
    const cp_id = if (man) |m| m.checkpoint_id else meta.id;
    const cp_pos = if (man) |m| m.position else meta.position;
    _ = bridge.restore_state.ensureScrub(bridge.gpa).putBase(cp_id, oid.bytes, cp_pos, bytes) catch return;
}

fn tryIncrementalById(
    bridge: *history_bridge.Bridge,
    files: *ra8_session.board.state.Files,
    parsed_id: ?object_id.ObjectId,
) bool {
    const oid = parsed_id orelse return false;
    const man = loadTargetManifest(bridge, oid) orelse return false;
    return tryIncremental(bridge, files, man);
}

/// Restores a checkpoint object using incremental CoW page diffing when a
/// resident manifest is available, falling back cleanly to full restore.
pub fn restore(bridge: *history_bridge.Bridge, object: []const u8) anyerror!void {
    const session_history = bridge.session.history orelse return error.NoHistory;
    recordWindowDeltas(bridge);
    const parsed_id = prefetch_pool.ObjectId.fromHex(object) catch null;
    if (tryIncrementalById(bridge, session_history.files, parsed_id)) return;
    const loaded = try loadFullBytes(bridge, object, parsed_id);
    defer if (loaded.owned) |buf| bridge.gpa.free(buf);
    if (parsed_id) |oid| if (!loaded.from_cache) {
        cacheFullBytes(bridge, oid, metaFor(bridge, oid.bytes), loaded.bytes);
    };
    try session_history.restoreBytes(loaded.bytes);
    bridge.restore_state.full_restores += 1;
    const fresh_man = if (parsed_id) |oid| manifestOf(bridge, oid.bytes) else null;
    commitResident(bridge, session_history.files, fresh_man);
}
