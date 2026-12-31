//! Content-addressed checkpoint engine.
//!
//! Produces Merkle manifests capturing machine state. Clean pages reuse
//! previous manifest identities without rehashing or disk I/O; dirty pages
//! are hashed and deduplicated across spaces and time before being emitted
//! to an injected object sink.
const std = @import("std");

const capture_types = @import("capture_types.zig");
const DirtyPages = @import("dirty_pages.zig").DirtyPages;
const manifest_lookup = @import("manifest_lookup.zig");
const manifest_mod = @import("manifest.zig");
pub const ObjectId = @import("object_id.zig").ObjectId;
const page_size = @import("dirty_pages.zig").page_size;
const Position = @import("position.zig").Position;
const ra8_chip = @import("ra8_chip");
const snap_state = @import("../root.zig").board.state;
const SpaceMap = @import("dirty_pages.zig").SpaceMap;
const test_dirty_pages = @import("dirty_pages.zig");
const test_object_id = @import("object_id.zig");
const test_position = @import("position.zig");
const Touched = @import("touched_pages.zig").Touched;

const Files = snap_state.Files;
const inc_restore = @import("incremental_restore.zig");

const getSpaceSlice = inc_restore.getSpaceSlice;
const SpaceAccessor = inc_restore.SpaceAccessor;

const zero_page_bytes: [page_size]u8 = @splat(0);

const SpaceSpan = capture_types.SpaceSpan;
const BlobSpan = capture_types.BlobSpan;
pub const ObjectSink = capture_types.ObjectSink;
const CaptureStats = capture_types.CaptureStats;
const CaptureResult = capture_types.CaptureResult;

const DirtyCoord = struct { space: manifest_mod.SpaceId, page_index: u32 };

pub const CheckpointEngine = struct {
    allocator: std.mem.Allocator,
    seen_objects: std.AutoHashMap([16]u8, void),
    registered_root: ?ObjectId = null,
    last_stats: CaptureStats = .{},
    /// The pages written between the previous capture and the last one,
    /// null after a first capture. The engine owns it; `takeTouched` hands
    /// it to whoever keeps it beside the manifest.
    last_touched: ?Touched = null,

    pub fn init(allocator: std.mem.Allocator) CheckpointEngine {
        return .{ .allocator = allocator, .seen_objects = std.AutoHashMap([16]u8, void).init(allocator) };
    }

    pub fn deinit(self: *CheckpointEngine) void {
        self.dropTouched();
        self.seen_objects.deinit();
        self.* = undefined;
    }

    pub fn reset(self: *CheckpointEngine) void {
        self.seen_objects.clearRetainingCapacity();
        self.registered_root = null;
        self.last_stats = .{};
        self.dropTouched();
    }

    fn dropTouched(self: *CheckpointEngine) void {
        if (self.last_touched) |*held| held.deinit();
        self.last_touched = null;
    }

    /// Transfers the last capture's touched-page record to the caller,
    /// who owns it and must deinit it.
    pub fn takeTouched(self: *CheckpointEngine) ?Touched {
        const held = self.last_touched;
        self.last_touched = null;
        return held;
    }

    fn registerManifest(self: *CheckpointEngine, manifest: *const manifest_mod.Manifest) !void {
        var last_page: ?ObjectId = null;
        for (manifest.pages) |page| {
            if (last_page) |prev| if (prev.eql(page.object)) continue;
            last_page = page.object;
            try self.seen_objects.put(page.object.bytes, {});
        }
        for (manifest.blobs) |blob| {
            try self.seen_objects.put(blob.object.bytes, {});
        }
        self.registered_root = manifest.root_hash;
    }

    fn storeObject(
        self: *CheckpointEngine,
        id: ObjectId,
        bytes: []const u8,
        sink: ?ObjectSink,
        stats: *CaptureStats,
    ) !void {
        const gop = try self.seen_objects.getOrPut(id.bytes);
        if (!gop.found_existing) {
            errdefer _ = self.seen_objects.remove(id.bytes);
            if (sink) |s| try s.put(id, bytes);
            stats.objects_stored += 1;
        }
    }

    const PageWalk = struct {
        dirty: *const DirtyPages,
        dirty_clears: *std.ArrayList(DirtyCoord),
        prev_manifest: ?*const manifest_mod.Manifest,
        prev_pages: []const manifest_mod.PageRef,
        prev_cursor: usize = 0,
        force_rehash: bool = false,
        zero_id: ?ObjectId,
        sink: ?ObjectSink,
        stats: *CaptureStats,
    };

    fn dirtySpaceOf(space: manifest_mod.SpaceId) manifest_mod.SpaceId {
        return if (inc_restore.extraWindowSlot(space) != null) .store_extra else space;
    }

    fn resolvePage(self: *CheckpointEngine, walk: *PageWalk, span: SpaceSpan, p_idx: usize) !ObjectId {
        const dirty_space = dirtySpaceOf(span.space);
        const tracked = SpaceMap.indexOf(dirty_space) != null;
        if (walk.prev_manifest != null and !walk.force_rehash and tracked and
            !walk.dirty.isDirty(dirty_space, @intCast(p_idx)))
        {
            if (reuseCleanPage(walk, span.space, @intCast(p_idx))) |obj| return obj;
        }
        if (walk.prev_manifest != null and !walk.force_rehash and tracked) {
            try walk.dirty_clears.append(self.allocator, .{ .space = dirty_space, .page_index = @intCast(p_idx) });
        }
        return self.hashAndStorePage(walk, span, p_idx);
    }
    fn reuseCleanPage(walk: *PageWalk, space: manifest_mod.SpaceId, page_index: u32) ?ObjectId {
        if (walk.prev_cursor < walk.prev_pages.len) {
            const cur = walk.prev_pages[walk.prev_cursor];
            if (cur.space == space and cur.page_index == page_index) {
                walk.prev_cursor += 1;
                walk.stats.pages_reused += 1;
                return cur.object;
            }
        }
        if (findPage(walk.prev_pages, space, page_index)) |obj| {
            walk.stats.pages_reused += 1;
            return obj;
        }
        return null;
    }
    fn hashAndStorePage(self: *CheckpointEngine, walk: *PageWalk, span: SpaceSpan, p_idx: usize) !ObjectId {
        const start = p_idx * page_size;
        const end = @min(span.bytes.len, start + page_size);
        if (isNonResidentSdramPage(span, p_idx, end - start, walk.zero_id)) {
            try self.storeObject(walk.zero_id.?, &zero_page_bytes, walk.sink, walk.stats);
            walk.stats.pages_hashed += 1;
            return walk.zero_id.?;
        }
        const page_data = span.bytes[start..end];
        const id = if (walk.zero_id != null and page_data.len == page_size and inc_restore.isZeroPage(page_data))
            walk.zero_id.?
        else
            ObjectId.compute(page_data);
        try self.storeObject(id, page_data, walk.sink, walk.stats);
        walk.stats.pages_hashed += 1;
        return id;
    }
    fn isNonResidentSdramPage(span: SpaceSpan, p_idx: usize, len: usize, zero_id: ?ObjectId) bool {
        if (zero_id == null or len != page_size) return false;
        const res = span.sdram_resident orelse return false;
        return p_idx < res.capacity() and !res.isSet(p_idx);
    }

    fn collectPages(
        self: *CheckpointEngine,
        dirty: *const DirtyPages,
        dirty_clears: *std.ArrayList(DirtyCoord),
        prev_manifest: ?*const manifest_mod.Manifest,
        spaces: []const SpaceSpan,
        sink: ?ObjectSink,
        stats: *CaptureStats,
    ) ![]manifest_mod.PageRef {
        var total_pages: usize = 0;
        var ordered = true;
        var last_space: ?u8 = null;
        for (spaces) |span| {
            total_pages += (span.bytes.len + page_size - 1) / page_size;
            const sid = @backingInt(span.space);
            if (last_space) |prev| if (sid <= prev) {
                ordered = false;
            };
            last_space = sid;
        }
        const page_refs = try self.allocator.alloc(manifest_mod.PageRef, total_pages);
        errdefer self.allocator.free(page_refs);
        const force_rehash = dirty.overflowed;
        var walk = PageWalk{
            .dirty = dirty,
            .dirty_clears = dirty_clears,
            .prev_manifest = prev_manifest,
            .prev_pages = if (prev_manifest) |prev| prev.pages else &[_]manifest_mod.PageRef{},
            .force_rehash = force_rehash,
            .zero_id = if (prev_manifest == null or force_rehash) ObjectId.compute(&zero_page_bytes) else null,
            .sink = sink,
            .stats = stats,
        };
        var out_idx: usize = 0;
        for (spaces) |span| {
            out_idx += try self.collectSpanPages(&walk, span, page_refs[out_idx..]);
        }
        if (!ordered and !std.sort.isSorted(manifest_mod.PageRef, page_refs, {}, pageLessThan)) {
            std.mem.sort(manifest_mod.PageRef, page_refs, {}, pageLessThan);
        }
        return page_refs;
    }
    fn collectSpanPages(
        self: *CheckpointEngine,
        walk: *PageWalk,
        span: SpaceSpan,
        out: []manifest_mod.PageRef,
    ) !usize {
        const count = (span.bytes.len + page_size - 1) / page_size;
        const s_idx = SpaceMap.indexOf(dirtySpaceOf(span.space));
        var written: usize = 0;
        var p_idx: usize = 0;
        while (p_idx < count) {
            if (canReuseCleanWord64(walk, span.space, s_idx, p_idx, count)) {
                @memcpy(out[written..][0..64], walk.prev_pages[walk.prev_cursor..][0..64]);
                walk.prev_cursor += 64;
                written += 64;
                walk.stats.pages_reused += 64;
                p_idx += 64;
                continue;
            }
            const obj_id = try self.resolvePage(walk, span, p_idx);
            out[written] = .{ .space = span.space, .page_index = @intCast(p_idx), .object = obj_id };
            written += 1;
            p_idx += 1;
        }
        return written;
    }
    fn canReuseCleanWord64(w: *const PageWalk, sp: manifest_mod.SpaceId, s_idx: ?usize, p: usize, n: usize) bool {
        if (w.prev_manifest == null or w.force_rehash or (p & 63) != 0 or p + 64 > n or s_idx == null) return false;
        const w_idx = p >> 6;
        const mask = if (w_idx < w.dirty.masks[s_idx.?].len) w.dirty.masks[s_idx.?][w_idx] else 0;
        if (mask != 0 or w.prev_cursor + 64 > w.prev_pages.len) return false;
        return w.prev_pages[w.prev_cursor].space == sp and
            w.prev_pages[w.prev_cursor].page_index == @as(u32, @intCast(p)) and
            w.prev_pages[w.prev_cursor + 63].space == sp and
            w.prev_pages[w.prev_cursor + 63].page_index == @as(u32, @intCast(p + 63));
    }
    fn collectBlobs(
        self: *CheckpointEngine,
        blobs: []const BlobSpan,
        sink: ?ObjectSink,
        stats: *CaptureStats,
    ) ![]manifest_mod.BlobRef {
        const blob_refs = try self.allocator.alloc(manifest_mod.BlobRef, blobs.len);
        errdefer self.allocator.free(blob_refs);
        for (blobs, 0..) |blob, i| {
            const id = ObjectId.compute(blob.bytes);
            try self.storeObject(id, blob.bytes, sink, stats);
            blob_refs[i] = .{ .space = blob.space, .object = id, .size = @intCast(blob.bytes.len) };
        }
        std.mem.sort(manifest_mod.BlobRef, blob_refs, {}, blobLessThan);
        return blob_refs;
    }

    pub fn capture(
        self: *CheckpointEngine,
        dirty: *DirtyPages,
        prev_manifest: ?*const manifest_mod.Manifest,
        pos: Position,
        checkpoint_id: u32,
        picture: ?ObjectId,
        spaces: []const SpaceSpan,
        blobs: []const BlobSpan,
        sink: ?ObjectSink,
    ) !CaptureResult {
        if (prev_manifest) |prev| {
            const same = if (self.registered_root) |r| r.eql(prev.root_hash) else false;
            if (!same) try self.registerManifest(prev);
        }
        var stats: CaptureStats = .{};
        var dirty_clears: std.ArrayList(DirtyCoord) = .empty;
        defer dirty_clears.deinit(self.allocator);
        const pages = try self.collectPages(dirty, &dirty_clears, prev_manifest, spaces, sink, &stats);
        errdefer self.allocator.free(pages);
        const blob_refs = try self.collectBlobs(blobs, sink, &stats);
        errdefer self.allocator.free(blob_refs);
        const root = manifest_mod.computeMerkleRoot(pos, checkpoint_id, picture, pages, blob_refs);
        // The write record for the interval since the previous capture,
        // copied before the bits clear. When dirty tracking overflowed, omit
        // the incomplete bitmap so reverse search replays conservatively.
        var touched: ?Touched = if (prev_manifest) |prev|
            if (dirty.overflowed) null else try Touched.fromDirty(self.allocator, prev.checkpoint_id, dirty)
        else
            null;
        errdefer if (touched) |*t| t.deinit();
        // Atomic dirty clearing: only upon full capture success
        if (prev_manifest == null or dirty.overflowed) {
            dirty.clearAll();
            dirty.overflowed = false;
        } else {
            for (dirty_clears.items) |coord| {
                dirty.clearDirty(coord.space, coord.page_index);
            }
        }
        self.registered_root = root;
        self.last_stats = stats;
        self.dropTouched();
        self.last_touched = touched;
        touched = null;
        const manifest: manifest_mod.Manifest = .{
            .position = pos,
            .checkpoint_id = checkpoint_id,
            .picture = picture,
            .pages = pages,
            .blobs = blob_refs,
            .root_hash = root,
        };
        return .{ .manifest = manifest, .stats = stats };
    }

    pub fn captureFromFiles(
        self: *CheckpointEngine,
        files: *Files,
        dirty: *DirtyPages,
        prev_manifest: ?*const manifest_mod.Manifest,
        pos: Position,
        checkpoint_id: u32,
        picture: ?ObjectId,
        sink: ?ObjectSink,
        accessor: ?SpaceAccessor,
    ) !CaptureResult {
        var full_snap: std.Io.Writer.Allocating = try .initCapacity(self.allocator, 1024);
        defer full_snap.deinit();
        try files.writeParts(&full_snap.writer, .{ .memory = false });
        return self.captureFromFilesWithRunState(
            files,
            dirty,
            prev_manifest,
            pos,
            checkpoint_id,
            picture,
            full_snap.written(),
            sink,
            accessor,
        );
    }

    pub fn captureFromFilesWithRunState(
        self: *CheckpointEngine,
        files: *Files,
        dirty: *DirtyPages,
        prev_manifest: ?*const manifest_mod.Manifest,
        pos: Position,
        checkpoint_id: u32,
        picture: ?ObjectId,
        run_state: []const u8,
        sink: ?ObjectSink,
        accessor: ?SpaceAccessor,
    ) !CaptureResult {
        var spans: [12 + inc_restore.extra_capacity - 1]SpaceSpan = undefined;
        var count: usize = 0;
        const res = if (accessor == null and files.store.owns_port and files.store.sdram_demand_zero)
            files.store.sdramResident()
        else
            null;
        for (SpaceMap.tracked) |space| {
            const slice = getSpaceSlice(files, space, accessor) orelse continue;
            const sdram_res = if (space == .cpu0_sdram and slice.len <= 128 * 1024 * 1024) res else null;
            spans[count] = .{ .space = space, .bytes = slice, .sdram_resident = sdram_res };
            count += 1;
        }
        for (1..inc_restore.extra_capacity) |slot| {
            const space = inc_restore.extraWindowSpace(slot);
            const slice = getSpaceSlice(files, space, accessor) orelse continue;
            spans[count] = .{ .space = space, .bytes = slice };
            count += 1;
        }
        const blob_spans = [_]BlobSpan{.{ .space = .run_state, .bytes = run_state }};
        return self.capture(dirty, prev_manifest, pos, checkpoint_id, picture, spans[0..count], &blob_spans, sink);
    }
};

const findPage = manifest_lookup.findPage;

fn pageLessThan(_: void, a: manifest_mod.PageRef, b: manifest_mod.PageRef) bool {
    return manifest_mod.pageOrder(a, b) == .lt;
}

fn blobLessThan(_: void, a: manifest_mod.BlobRef, b: manifest_mod.BlobRef) bool {
    const sa = @backingInt(a.space);
    const sb = @backingInt(b.space);
    return if (sa != sb) sa < sb else std.mem.order(u8, &a.object.bytes, &b.object.bytes) == .lt;
}

test "CheckpointEngine unchanged machine produces zero hashed pages and identical Merkle root" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();

    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var mram_buf: [4 * 4096]u8 = undefined;
    @memset(&mram_buf, 0x11);
    var sram_buf: [4 * 4096]u8 = undefined;
    @memset(&sram_buf, 0x22);

    const spaces = [_]test_SpaceSpan{
        .{ .space = .cpu0_mram, .bytes = &mram_buf },
        .{ .space = .cpu0_sram, .bytes = &sram_buf },
    };
    const pos = test_Position{ .r = 10, .phase = .cpu0 };

    var sink_tracker = CountingSink.init(allocator);
    defer sink_tracker.deinit();

    var res1 = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, sink_tracker.sink());
    defer res1.manifest.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 8), res1.stats.pages_hashed);
    try std.testing.expectEqual(@as(usize, 0), res1.stats.pages_reused);

    var res2 = try engine.capture(&dirty, &res1.manifest, pos, 1, null, &spaces, &.{}, sink_tracker.sink());
    defer res2.manifest.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), res2.stats.pages_hashed);
    try std.testing.expectEqual(@as(usize, 8), res2.stats.pages_reused);
    try std.testing.expectEqual(@as(usize, 0), res2.stats.objects_stored);
    try std.testing.expect(res2.manifest.root_hash.eql(res1.manifest.root_hash));
}

test "CheckpointEngine one dirty page hashes exactly one page" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();

    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var mram_buf: [4 * 4096]u8 = undefined;
    @memset(&mram_buf, 0xAA);
    var sram_buf: [4 * 4096]u8 = undefined;
    @memset(&sram_buf, 0xBB);

    const spaces = [_]test_SpaceSpan{
        .{ .space = .cpu0_mram, .bytes = &mram_buf },
        .{ .space = .cpu0_sram, .bytes = &sram_buf },
    };
    const pos = test_Position{ .r = 20, .phase = .cpu0 };

    var res1 = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, null);
    defer res1.manifest.deinit(allocator);

    mram_buf[2 * 4096 + 50] ^= 0x55;
    dirty.markDirty(.cpu0_mram, 2);

    var res2 = try engine.capture(&dirty, &res1.manifest, pos, 2, null, &spaces, &.{}, null);
    defer res2.manifest.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), res2.stats.pages_hashed);
    try std.testing.expectEqual(@as(usize, 7), res2.stats.pages_reused);
    try std.testing.expect(!res2.manifest.root_hash.eql(res1.manifest.root_hash));
}

test "CheckpointEngine identical pages across spaces deduplicate to one object" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();

    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var sink_tracker = CountingSink.init(allocator);
    defer sink_tracker.deinit();

    var mram_buf: [2 * 4096]u8 = undefined;
    var dtcm_buf: [2 * 4096]u8 = undefined;
    @memset(mram_buf[0..4096], 0x77);
    @memset(dtcm_buf[0..4096], 0x77);
    @memset(mram_buf[4096..8192], 0x88);
    @memset(dtcm_buf[4096..8192], 0x99);

    const spaces = [_]test_SpaceSpan{
        .{ .space = .cpu0_mram, .bytes = &mram_buf },
        .{ .space = .cpu0_dtcm, .bytes = &dtcm_buf },
    };
    const pos = test_Position{ .r = 30, .phase = .cpu0 };

    var res = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, sink_tracker.sink());
    defer res.manifest.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 4), res.stats.pages_hashed);
    try std.testing.expectEqual(@as(usize, 3), res.stats.objects_stored);
    try std.testing.expectEqual(@as(usize, 3), sink_tracker.stored.count());
}

test "CheckpointEngine incremental manifest matches from-scratch after writes and barrier" {
    const allocator = std.testing.allocator;
    var dirty_incr = try test_DirtyPages.init(allocator);
    defer dirty_incr.deinit();
    var dirty_scratch = try test_DirtyPages.init(allocator);
    defer dirty_scratch.deinit();

    var engine_incr = test_CheckpointEngine.init(allocator);
    defer engine_incr.deinit();
    var engine_scratch = test_CheckpointEngine.init(allocator);
    defer engine_scratch.deinit();

    var mram: [4 * 4096]u8 = undefined;
    @memset(&mram, 0x12);
    var sram: [4 * 4096]u8 = undefined;
    @memset(&sram, 0x34);

    const spaces = [_]test_SpaceSpan{
        .{ .space = .cpu0_mram, .bytes = &mram },
        .{ .space = .cpu0_sram, .bytes = &sram },
    };
    const pos1 = test_Position{ .r = 40, .phase = .cpu0 };

    var base = try engine_incr.capture(&dirty_incr, null, pos1, 1, null, &spaces, &.{}, null);
    defer base.manifest.deinit(allocator);

    const obs = dirty_incr.storeObserver();
    var pre: [8]u8 = @splat(0);
    mram[0 * 4096 + 10] = 0xAA;
    obs.bytes(.{ .base = memmap.mram_base, .offset = 10, .initiator = .cpu0, .pre = &pre });

    sram[3 * 4096 + 20] = 0xBB;
    obs.bytes(.{ .base = memmap.sram_base, .offset = 3 * 4096 + 20, .initiator = .cpu0, .pre = &pre });

    const pos2 = test_Position{ .r = 41, .phase = .cpu0 };
    var m_incr1 = try engine_incr.capture(&dirty_incr, &base.manifest, pos2, 2, null, &spaces, &.{}, null);
    defer m_incr1.manifest.deinit(allocator);

    var m_scratch1 = try engine_scratch.capture(&dirty_scratch, null, pos2, 2, null, &spaces, &.{}, null);
    defer m_scratch1.manifest.deinit(allocator);

    try std.testing.expect(m_incr1.manifest.root_hash.eql(m_scratch1.manifest.root_hash));
    for (m_incr1.manifest.pages, 0..) |p, i| {
        try std.testing.expect(p.eql(m_scratch1.manifest.pages[i]));
    }

    obs.barrier(.wipe);
    mram[1 * 4096 + 5] = 0xCC;

    const pos3 = test_Position{ .r = 42, .phase = .cpu0 };
    var m_incr2 = try engine_incr.capture(&dirty_incr, &m_incr1.manifest, pos3, 3, null, &spaces, &.{}, null);
    defer m_incr2.manifest.deinit(allocator);

    var m_scratch2 = try engine_scratch.capture(&dirty_scratch, null, pos3, 3, null, &spaces, &.{}, null);
    defer m_scratch2.manifest.deinit(allocator);

    try std.testing.expect(m_incr2.manifest.root_hash.eql(m_scratch2.manifest.root_hash));
    for (m_incr2.manifest.pages, 0..) |p, i| {
        try std.testing.expect(p.eql(m_scratch2.manifest.pages[i]));
    }
}

const FailingSink = struct {
    fail_on_count: usize,
    count: usize = 0,

    pub fn sink(self: *FailingSink) test_ObjectSink {
        return .{ .context = self, .putFn = &putImpl };
    }

    fn putImpl(ctx: *anyopaque, id: test_ObjectId, bytes: []const u8) anyerror!void {
        _ = id;
        _ = bytes;
        const self: *FailingSink = @ptrCast(@alignCast(ctx));
        self.count += 1;
        if (self.count >= self.fail_on_count) return error.DiskFull;
    }
};

test "CheckpointEngine atomic dirty clearing preserves dirty bits on capture failure" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();

    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var mram_buf: [2 * 4096]u8 = undefined;
    @memset(&mram_buf, 0x11);

    const spaces = [_]test_SpaceSpan{
        .{ .space = .cpu0_mram, .bytes = &mram_buf },
    };
    const pos = test_Position{ .r = 10, .phase = .cpu0 };

    var res1 = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, null);
    defer res1.manifest.deinit(allocator);

    mram_buf[10] ^= 0x55;
    mram_buf[4096 + 10] ^= 0xAA;
    dirty.markDirty(.cpu0_mram, 0);
    dirty.markDirty(.cpu0_mram, 1);

    var failing = FailingSink{ .fail_on_count = 1 };
    const err = engine.capture(&dirty, &res1.manifest, pos, 2, null, &spaces, &.{}, failing.sink());
    try std.testing.expectError(error.DiskFull, err);

    try std.testing.expect(dirty.isDirty(.cpu0_mram, 0));
    try std.testing.expect(dirty.isDirty(.cpu0_mram, 1));
}

test "CheckpointEngine records the pages written since the previous capture" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();
    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var mram_buf: [4 * 4096]u8 = undefined;
    @memset(&mram_buf, 0x11);
    const spaces = [_]test_SpaceSpan{.{ .space = .cpu0_mram, .bytes = &mram_buf }};
    const pos = test_Position{ .r = 10, .phase = .cpu0 };

    var res1 = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, null);
    defer res1.manifest.deinit(allocator);
    // A first capture has no earlier interval: no record.
    try std.testing.expect(engine.takeTouched() == null);

    // An unchanged write still marks its page.
    dirty.markDirty(.cpu0_mram, 2);
    var res2 = try engine.capture(&dirty, &res1.manifest, pos, 2, null, &spaces, &.{}, null);
    defer res2.manifest.deinit(allocator);
    var touched = engine.takeTouched().?;
    defer touched.deinit();
    try std.testing.expectEqual(@as(u32, 1), touched.since);
    try std.testing.expect(touched.isTouched(.{ .space = .cpu0_mram, .page_index = 2 }));
    try std.testing.expect(!touched.isTouched(.{ .space = .cpu0_mram, .page_index = 1 }));

    // The next interval starts clean.
    var res3 = try engine.capture(&dirty, &res2.manifest, pos, 3, null, &spaces, &.{}, null);
    defer res3.manifest.deinit(allocator);
    var quiet = engine.takeTouched().?;
    defer quiet.deinit();
    try std.testing.expectEqual(@as(u32, 2), quiet.since);
    try std.testing.expect(!quiet.isTouched(.{ .space = .cpu0_mram, .page_index = 2 }));
}

const test_self = @This();

const test_CheckpointEngine = test_self.CheckpointEngine;
const test_SpaceSpan = test_self.SpaceSpan;
const test_ObjectSink = test_self.ObjectSink;
const test_DirtyPages = test_dirty_pages.DirtyPages;
const test_Position = test_position.Position;
const test_ObjectId = test_object_id.ObjectId;
const memmap = ra8_chip.core.memmap;

const CountingSink = struct {
    stored: std.AutoHashMap([16]u8, usize),

    pub fn init(allocator: std.mem.Allocator) CountingSink {
        return .{ .stored = std.AutoHashMap([16]u8, usize).init(allocator) };
    }

    pub fn deinit(self: *CountingSink) void {
        self.stored.deinit();
    }

    pub fn sink(self: *CountingSink) test_ObjectSink {
        return .{ .context = self, .putFn = &putImpl };
    }

    fn putImpl(ctx: *anyopaque, id: test_ObjectId, bytes: []const u8) anyerror!void {
        _ = bytes;
        const self: *CountingSink = @ptrCast(@alignCast(ctx));
        const res = try self.stored.getOrPut(id.bytes);
        if (res.found_existing) {
            res.value_ptr.* += 1;
        } else {
            res.value_ptr.* = 1;
        }
    }
};

test "CheckpointEngine failed sink put does not poison seen_objects on retry" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();

    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var mram_buf: [2 * 4096]u8 = undefined;
    @memset(mram_buf[0..4096], 0x33);
    @memset(mram_buf[4096..8192], 0x44);

    const spaces = [_]test_SpaceSpan{
        .{ .space = .cpu0_mram, .bytes = &mram_buf },
    };
    const pos = test_Position{ .r = 10, .phase = .cpu0 };

    const PartialFailSink = struct {
        fail_on_count: usize,
        count: usize = 0,
        stored: std.AutoHashMap([16]u8, usize),

        fn sink(self: *@This()) test_ObjectSink {
            return .{ .context = self, .putFn = &putImpl };
        }

        fn putImpl(ctx: *anyopaque, id: test_ObjectId, bytes: []const u8) anyerror!void {
            _ = bytes;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == self.fail_on_count) return error.DiskFull;
            const gop = try self.stored.getOrPut(id.bytes);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
    };

    var failing = PartialFailSink{
        .fail_on_count = 2,
        .stored = std.AutoHashMap([16]u8, usize).init(allocator),
    };
    defer failing.stored.deinit();

    // First object succeeds; second fails with DiskFull.
    try std.testing.expectError(
        error.DiskFull,
        engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, failing.sink()),
    );
    try std.testing.expectEqual(@as(usize, 1), failing.stored.count());

    const id0 = test_ObjectId.compute(mram_buf[0..4096]);
    const id1 = test_ObjectId.compute(mram_buf[4096..8192]);
    try std.testing.expect(failing.stored.contains(id0.bytes));
    try std.testing.expect(!failing.stored.contains(id1.bytes));

    // Retry must persist the failed second object without losing it.
    var retry = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, failing.sink());
    defer retry.manifest.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), retry.stats.objects_stored);
    try std.testing.expectEqual(@as(usize, 2), failing.stored.count());
    try std.testing.expectEqual(@as(usize, 1), failing.stored.get(id0.bytes).?);
    try std.testing.expectEqual(@as(usize, 1), failing.stored.get(id1.bytes).?);
}

test "CheckpointEngine dirty.overflowed forces full rehash and clears overflowed only on success" {
    const allocator = std.testing.allocator;
    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();
    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    var mram_buf: [68 * 4096]u8 = @splat(0x11);
    const spaces = [_]test_SpaceSpan{.{ .space = .cpu0_mram, .bytes = &mram_buf }};
    const pos = test_Position{ .r = 10, .phase = .cpu0 };

    var base = try engine.capture(&dirty, null, pos, 1, null, &spaces, &.{}, null);
    defer base.manifest.deinit(allocator);

    // Mutate page 5 and page 65 WITHOUT marking them in dirty.masks, and latch dirty.overflowed.
    mram_buf[5 * 4096 + 7] = 0xAA;
    mram_buf[65 * 4096 + 9] = 0xBB;
    dirty.overflowed = true;

    // A failing sink must preserve dirty.overflowed for retry.
    var fail_sink = FailingSink{ .fail_on_count = 1 };
    try std.testing.expectError(
        error.DiskFull,
        engine.capture(&dirty, &base.manifest, pos, 2, null, &spaces, &.{}, fail_sink.sink()),
    );
    try std.testing.expect(dirty.overflowed);

    // On success, every page is rehashed (no stale clean reuse), touched is omitted, and overflowed resets.
    var full = try engine.capture(&dirty, &base.manifest, pos, 2, null, &spaces, &.{}, null);
    defer full.manifest.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 68), full.stats.pages_hashed);
    try std.testing.expectEqual(@as(usize, 0), full.stats.pages_reused);
    try std.testing.expect(!dirty.overflowed);
    try std.testing.expect(engine.takeTouched() == null);
    try std.testing.expect(!full.manifest.root_hash.eql(base.manifest.root_hash));
    try std.testing.expect(full.manifest.pages[5].object.eql(test_ObjectId.compute(mram_buf[5 * 4096 .. 6 * 4096])));
    try std.testing.expect(full.manifest.pages[65].object.eql(test_ObjectId.compute(mram_buf[65 * 4096 .. 66 * 4096])));

    // Subsequent clean capture resumes incremental reuse.
    var next = try engine.capture(&dirty, &full.manifest, pos, 3, null, &spaces, &.{}, null);
    defer next.manifest.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), next.stats.pages_hashed);
    try std.testing.expectEqual(@as(usize, 68), next.stats.pages_reused);
}

test "CheckpointEngine captures and incrementally restores store.extra windows 0..31 and partial tails" {
    const allocator = std.testing.allocator;
    const Store = ra8_chip.core.cpu.memory.store.Store;
    var store: Store = .{};
    defer store.deinit();
    try store.extra.map(0x0310_0000, 4096);
    try store.extra.map(0x0310_4000, 4096 + 256);
    try store.extra.map(0x0310_8000, 512);
    const fill0: [4096]u8 = @splat(0x11);
    const fill1: [4096 + 256]u8 = @splat(0x22);
    const fill2: [512]u8 = @splat(0x33);
    try store.write(.none, 0x0310_0000, &fill0);
    try store.write(.none, 0x0310_4000, &fill1);
    try store.write(.none, 0x0310_8000, &fill2);

    var dirty = try test_DirtyPages.init(allocator);
    defer dirty.deinit();
    const obs = dirty.storeObserver();
    store.observer = &obs;
    defer store.observer = null;

    var engine = test_CheckpointEngine.init(allocator);
    defer engine.deinit();

    const MapSink = struct {
        map: std.AutoHashMap([16]u8, []u8),
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            var it = self.map.valueIterator();
            while (it.next()) |v| {
                self.alloc.free(v.*);
            }
            self.map.deinit();
        }

        fn sink(self: *@This()) test_ObjectSink {
            return .{ .context = self, .putFn = putSink };
        }

        fn objStore(self: *@This()) inc_restore.ObjectStore {
            return .{ .context = self, .get = getObj, .put = putSink };
        }

        fn putSink(ctx: *anyopaque, id: test_ObjectId, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.map.contains(id.bytes)) return;
            const copy = try self.alloc.dupe(u8, bytes);
            errdefer self.alloc.free(copy);
            try self.map.put(id.bytes, copy);
        }

        fn getObj(ctx: *anyopaque, id: test_ObjectId) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.map.get(id.bytes);
        }
    };

    var objs: MapSink = .{ .map = std.AutoHashMap([16]u8, []u8).init(allocator), .alloc = allocator };
    defer objs.deinit();

    var files: Files = .{ .store = &store, .cpu = undefined, .board = undefined, .edge = undefined };
    const pos = test_Position{ .r = 1, .phase = .cpu0 };
    var cap1 = try engine.captureFromFilesWithRunState(&files, &dirty, null, pos, 1, null, &.{}, objs.sink(), null);
    defer cap1.manifest.deinit(allocator);

    // Mutate window 1 partial tail (offset 4096 + 10) and window 2 (offset 16) via Store.write so observer runs.
    try store.write(.cpu0, 0x0310_4000 + 4096 + 10, &.{ 0xDE, 0xAD });
    try store.write(.cpu0, 0x0310_8000 + 16, &.{ 0xBE, 0xEF });

    var cap2 = try engine.captureFromFilesWithRunState(
        &files,
        &dirty,
        &cap1.manifest,
        pos,
        2,
        null,
        &.{},
        objs.sink(),
        null,
    );
    defer cap2.manifest.deinit(allocator);

    var diff = try manifest_mod.diff(allocator, &cap2.manifest, &cap1.manifest);
    defer diff.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), diff.pages.len);
    // Restore only page diffs (run_state blob is empty in this unit test).
    try inc_restore.applyDiff(&files, .{ .pages = diff.pages, .blobs = &.{} }, objs.objStore(), null);
    try std.testing.expect(std.mem.allEqual(u8, store.span(0x0310_0000, 4096).?, 0x11));
    try std.testing.expect(std.mem.allEqual(u8, store.span(0x0310_4000, 4096 + 256).?, 0x22));
    try std.testing.expect(std.mem.allEqual(u8, store.span(0x0310_8000, 512).?, 0x33));
}
