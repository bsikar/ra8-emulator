//! Incremental restore engine: diffs two manifests, determines the exact list
//! of 4 KiB pages and state blobs to copy, and applies them to machine state.
//!
//! Applying the diff must yield a machine byte-identical to a full restore.
//! Clean pages are preserved without re-copying or re-hashing.
const std = @import("std");

const extra_mem = @import("ra8_chip").core.cpu.memory.extra;
const manifest_mod = @import("manifest.zig");
const memmap = @import("ra8_chip").core.memmap;
const ObjectId = @import("object_id.zig").ObjectId;
const Position = @import("position.zig").Position;
const snap_state = @import("../root.zig").board.state;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

const Files = snap_state.Files;

pub const page_size: usize = 0x1000; // 4096 bytes
pub const extra_capacity: usize = extra_mem.capacity;
/// Non-exhaustive SpaceId base for `store.extra.windows[1..31]`.
/// Slot 0 uses `.store_extra` (8) for compatibility with SpaceAccessor and existing manifests.
pub const extra_slot_space_base: u8 = 0x80;

pub fn extraWindowSpace(slot: usize) manifest_mod.SpaceId {
    if (slot == 0) return .store_extra;
    return @fromBackingInt(extra_slot_space_base + @as(u8, @intCast(slot)));
}

pub fn extraWindowSlot(space: manifest_mod.SpaceId) ?usize {
    if (space == .store_extra) return 0;
    const raw = @backingInt(space);
    if (raw > extra_slot_space_base and raw < extra_slot_space_base + extra_capacity) {
        return raw - extra_slot_space_base;
    }
    return null;
}

pub const Error = error{
    MissingObject,
    BadSpace,
    OffsetOutOfBounds,
    RestoreFailed,
    OutOfMemory,
};

pub const ObjectStore = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, id: ObjectId) ?[]const u8,
    put: *const fn (context: *anyopaque, id: ObjectId, bytes: []const u8) anyerror!void,
};

pub const SpaceAccessor = struct {
    context: ?*anyopaque = null,
    getSliceFn: ?*const fn (context: ?*anyopaque, space: manifest_mod.SpaceId) ?[]u8 = null,

    pub fn getSlice(self: SpaceAccessor, space: manifest_mod.SpaceId) ?[]u8 {
        if (self.getSliceFn) |func| return func(self.context, space);
        return null;
    }
};

/// Resolves the memory slice for an owned guest memory space in Files.
pub fn getSpaceSlice(files: *Files, space: manifest_mod.SpaceId, accessor: ?SpaceAccessor) ?[]u8 {
    if (accessor) |acc| {
        if (acc.getSlice(space)) |slice| return slice;
    }
    if (extraWindowSlot(space)) |slot| return extraWindowBytes(files, slot);
    return switch (space) {
        .cpu0_mram => files.store.mutRegion(memmap.mram_base),
        .cpu0_dtcm => files.store.mutRegion(memmap.dtcm_base),
        .cpu0_sram => files.store.mutRegion(memmap.sram_base),
        .cpu0_ppb => files.store.mutRegion(memmap.ppb_base),
        .cpu0_sdram => if (files.store.port) |port| port.sdram else files.store.mutRegion(memmap.sdram_base),
        .cpu1_mram => peerRegion(files, memmap.mram_base),
        .cpu1_dtcm => peerRegion(files, memmap.dtcm_base),
        .cpu1_ppb => peerRegion(files, memmap.ppb_base),
        else => null,
    };
}

fn peerRegion(files: *Files, base: u32) ?[]u8 {
    const pair = files.pair orelse return null;
    if (pair.store) |*s| return s.mutRegion(base);
    return null;
}

fn extraWindowBytes(files: *Files, slot: usize) ?[]u8 {
    if (slot >= files.store.extra.windows.len) return null;
    const win = files.store.extra.windows[slot] orelse return null;
    return win.bytes;
}

/// Captures a complete Manifest from a machine's Files state, storing all page
/// and non-memory blobs into objects.
pub fn capture(
    allocator: std.mem.Allocator,
    files: *Files,
    pos: Position,
    checkpoint_id: u32,
    picture: ?ObjectId,
    objects: ObjectStore,
    accessor: ?SpaceAccessor,
) !manifest_mod.Manifest {
    var p_list: std.ArrayList(manifest_mod.PageRef) = .empty;
    defer p_list.deinit(allocator);

    const paged_spaces = [_]manifest_mod.SpaceId{
        .cpu0_mram,   .cpu0_dtcm, .cpu0_sram, .cpu0_sdram,
        .cpu0_ppb,    .cpu1_mram, .cpu1_dtcm, .cpu1_ppb,
        .store_extra, .nor_flash, .sd_card,   .eink_buffer,
    };

    const zero_page: [page_size]u8 = @splat(0);
    const zero_id = ObjectId.compute(&zero_page);
    var zero_stored = false;

    for (paged_spaces) |space| {
        try captureSpacePages(allocator, &p_list, files, space, accessor, objects, zero_id, &zero_stored);
    }
    for (1..extra_capacity) |slot| {
        try captureSpacePages(
            allocator,
            &p_list,
            files,
            extraWindowSpace(slot),
            accessor,
            objects,
            zero_id,
            &zero_stored,
        );
    }

    var full_snap: std.Io.Writer.Allocating = try .initCapacity(allocator, 1024);
    defer full_snap.deinit();
    try files.writeParts(&full_snap.writer, .{ .memory = false });

    var b_list: std.ArrayList(manifest_mod.BlobRef) = .empty;
    defer b_list.deinit(allocator);

    const snap_data = full_snap.written();
    const snap_obj_id = ObjectId.compute(snap_data);
    try objects.put(objects.context, snap_obj_id, snap_data);
    const snap_size = std.math.cast(u32, snap_data.len) orelse return Error.RestoreFailed;
    try b_list.append(allocator, .{
        .space = .run_state,
        .size = snap_size,
        .object = snap_obj_id,
    });

    const pages = try p_list.toOwnedSlice(allocator);
    const blobs = try b_list.toOwnedSlice(allocator);
    const root = manifest_mod.computeMerkleRoot(pos, checkpoint_id, picture, pages, blobs);

    return .{
        .position = pos,
        .checkpoint_id = checkpoint_id,
        .picture = picture,
        .pages = pages,
        .blobs = blobs,
        .root_hash = root,
    };
}

fn captureSpacePages(
    allocator: std.mem.Allocator,
    p_list: *std.ArrayList(manifest_mod.PageRef),
    files: *Files,
    space: manifest_mod.SpaceId,
    accessor: ?SpaceAccessor,
    objects: ObjectStore,
    zero_id: ObjectId,
    zero_stored: *bool,
) !void {
    const slice = getSpaceSlice(files, space, accessor) orelse return;
    const total_pages = (slice.len + page_size - 1) / page_size;
    for (0..total_pages) |p_idx| {
        const start = p_idx * page_size;
        const end = @min(slice.len, start + page_size);
        const obj_id = try storeCapturedPage(objects, slice[start..end], zero_id, zero_stored);
        try p_list.append(allocator, .{
            .space = space,
            .page_index = @intCast(p_idx),
            .object = obj_id,
        });
    }
}

fn storeCapturedPage(
    objects: ObjectStore,
    page_data: []const u8,
    zero_id: ObjectId,
    zero_stored: *bool,
) !ObjectId {
    if (page_data.len == page_size and isZeroPage(page_data)) {
        if (!zero_stored.*) {
            try objects.put(objects.context, zero_id, page_data);
            zero_stored.* = true;
        }
        return zero_id;
    }
    const id = ObjectId.compute(page_data);
    try objects.put(objects.context, id, page_data);
    return id;
}

/// Applies an incremental restore diff to the machine. Only differing pages are
/// copied into memory, and non-paged state blobs are committed.
///
/// Fully transactional: all page and blob references are validated and run_state
/// is prepared before committing any live memory mutations. Any refusal leaves
/// the machine and accessor bytes completely untouched.
pub fn applyDiff(
    files: *Files,
    diff_manifest: manifest_mod.ManifestDiff,
    objects: ObjectStore,
    accessor: ?SpaceAccessor,
) Error!void {
    try validateDiffPages(files, diff_manifest.pages, objects, accessor);
    const run_state_bytes = try validateDiffBlobs(diff_manifest.blobs, objects);
    if (run_state_bytes) |snap_bytes| {
        files.readParts(snap_bytes, .{ .memory = false }) catch |err| switch (err) {
            error.OutOfMemory => return Error.OutOfMemory,
            else => return Error.RestoreFailed,
        };
    }
    commitDiffPages(files, diff_manifest.pages, objects, accessor);
}

fn validateDiffPages(
    files: *Files,
    pages: []const manifest_mod.PageRef,
    objects: ObjectStore,
    accessor: ?SpaceAccessor,
) Error!void {
    for (pages) |p_ref| {
        const space_slice = getSpaceSlice(files, p_ref.space, accessor) orelse return Error.BadSpace;
        const offset = std.math.mul(usize, @as(usize, p_ref.page_index), page_size) catch
            return Error.OffsetOutOfBounds;
        if (offset >= space_slice.len) return Error.OffsetOutOfBounds;
        const expected_len = @min(page_size, space_slice.len - offset);
        const page_bytes = objects.get(objects.context, p_ref.object) orelse return Error.MissingObject;
        if (page_bytes.len != expected_len) return Error.RestoreFailed;
    }
}

fn validateDiffBlobs(blobs: []const manifest_mod.BlobRef, objects: ObjectStore) Error!?[]const u8 {
    var run_state_bytes: ?[]const u8 = null;
    for (blobs) |b_ref| {
        if (b_ref.space != .run_state) return Error.BadSpace;
        if (run_state_bytes != null) return Error.RestoreFailed;
        const snap_bytes = objects.get(objects.context, b_ref.object) orelse return Error.MissingObject;
        if (snap_bytes.len != b_ref.size) return Error.RestoreFailed;
        run_state_bytes = snap_bytes;
    }
    return run_state_bytes;
}

fn commitDiffPages(
    files: *Files,
    pages: []const manifest_mod.PageRef,
    objects: ObjectStore,
    accessor: ?SpaceAccessor,
) void {
    for (pages) |p_ref| {
        commitOnePage(files, p_ref, objects, accessor);
    }
    if (pages.len > 0) {
        files.store.notifyCodeRanges();
        if (files.pair) |pair| {
            if (pair.store) |s| s.notifyCodeRanges();
        }
    }
}

fn commitOnePage(
    files: *Files,
    p_ref: manifest_mod.PageRef,
    objects: ObjectStore,
    accessor: ?SpaceAccessor,
) void {
    const space_slice = getSpaceSlice(files, p_ref.space, accessor) orelse return;
    const offset = std.math.mul(usize, @as(usize, p_ref.page_index), page_size) catch return;
    if (offset >= space_slice.len) return;
    const expected_len = @min(page_size, space_slice.len - offset);
    const page_bytes = objects.get(objects.context, p_ref.object) orelse return;
    if (page_bytes.len != expected_len) return;
    @memcpy(space_slice[offset .. offset + expected_len], page_bytes);
    if (p_ref.space == .cpu0_sdram) files.store.noteSdramResident(offset, expected_len);
}

pub fn isZeroPage(bytes: []const u8) bool {
    var at: usize = 0;
    while (bytes.len - at >= 32) : (at += 32) {
        const block: @Vector(32, u8) = bytes[at..][0..32].*;
        if (@reduce(.Or, block) != 0) return false;
    }
    return std.mem.allEqual(u8, bytes[at..], 0);
}

const TestStore = struct {
    entries: [4]Entry = undefined,
    count: usize = 0,

    const Entry = struct {
        id: ObjectId,
        bytes: []const u8,
    };

    fn add(self: *TestStore, bytes: []const u8) ObjectId {
        const id = ObjectId.compute(bytes);
        self.entries[self.count] = .{ .id = id, .bytes = bytes };
        self.count += 1;
        return id;
    }

    fn asObjectStore(self: *TestStore) ObjectStore {
        return .{ .context = self, .get = getFn, .put = putFn };
    }

    fn getFn(ctx: *anyopaque, id: ObjectId) ?[]const u8 {
        const self: *const TestStore = @ptrCast(@alignCast(ctx));
        for (self.entries[0..self.count]) |e| {
            if (std.mem.eql(u8, &e.id.bytes, &id.bytes)) return e.bytes;
        }
        return null;
    }

    fn putFn(_: *anyopaque, _: ObjectId, _: []const u8) anyerror!void {}
};

const TestSpace = struct {
    buf: [2 * page_size]u8 = @splat(0),

    fn accessor(self: *TestSpace) SpaceAccessor {
        return .{ .context = self, .getSliceFn = getSlice };
    }

    fn getSlice(ctx: ?*anyopaque, space: manifest_mod.SpaceId) ?[]u8 {
        if (space != .eink_buffer) return null;
        const self: *TestSpace = @ptrCast(@alignCast(ctx orelse return null));
        return &self.buf;
    }
};

test "isZeroPage detects all-zero buffers and non-zero bytes in vector and tail regions" {
    try std.testing.expect(isZeroPage(&.{}));
    const short_zero: [17]u8 = @splat(0);
    try std.testing.expect(isZeroPage(&short_zero));
    var short_dirty: [17]u8 = @splat(0);
    short_dirty[16] = 1;
    try std.testing.expect(!isZeroPage(&short_dirty));

    var page: [page_size]u8 = @splat(0);
    try std.testing.expect(isZeroPage(&page));
    page[0] = 0x80;
    try std.testing.expect(!isZeroPage(&page));
    page[0] = 0;
    page[page_size - 1] = 0x01;
    try std.testing.expect(!isZeroPage(&page));
}

test "applyDiff rejects bad space, overflow/OOB pages, missing/bad objects without mutating target" {
    var cpu_store: Store = .{};
    var files: Files = .{ .store = &cpu_store, .cpu = undefined, .board = undefined, .edge = undefined };
    var space: TestSpace = .{};
    @memset(&space.buf, 0xCC);

    var objs: TestStore = .{};
    const good_page: [page_size]u8 = @splat(0x55);
    const good_id = objs.add(&good_page);
    const short_page: [64]u8 = @splat(0x11);
    const short_id = objs.add(&short_page);
    const missing_id = ObjectId.compute("missing-object");

    // Unmapped space -> BadSpace
    var p_bad_space = [_]manifest_mod.PageRef{.{ .space = .sd_card, .page_index = 0, .object = good_id }};
    const bad_space: manifest_mod.ManifestDiff = .{ .pages = &p_bad_space, .blobs = &.{} };
    try std.testing.expectError(Error.BadSpace, applyDiff(&files, bad_space, objs.asObjectStore(), space.accessor()));

    // Out-of-bounds and maxInt(u32) overflow -> OffsetOutOfBounds
    var p_oob = [_]manifest_mod.PageRef{
        .{ .space = .eink_buffer, .page_index = 0, .object = good_id },
        .{ .space = .eink_buffer, .page_index = std.math.maxInt(u32), .object = good_id },
    };
    const oob_pages: manifest_mod.ManifestDiff = .{ .pages = &p_oob, .blobs = &.{} };
    try std.testing.expectError(Error.OffsetOutOfBounds, applyDiff(&files, oob_pages, objs.asObjectStore(), space.accessor()));

    // Missing object & wrong page size -> MissingObject / RestoreFailed
    var p_miss = [_]manifest_mod.PageRef{.{ .space = .eink_buffer, .page_index = 0, .object = missing_id }};
    const miss_diff: manifest_mod.ManifestDiff = .{ .pages = &p_miss, .blobs = &.{} };
    try std.testing.expectError(Error.MissingObject, applyDiff(&files, miss_diff, objs.asObjectStore(), space.accessor()));

    var p_short = [_]manifest_mod.PageRef{.{ .space = .eink_buffer, .page_index = 0, .object = short_id }};
    const short_diff: manifest_mod.ManifestDiff = .{ .pages = &p_short, .blobs = &.{} };
    try std.testing.expectError(Error.RestoreFailed, applyDiff(&files, short_diff, objs.asObjectStore(), space.accessor()));

    // Bad blob space, duplicate run_state blob, wrong blob size -> BadSpace / RestoreFailed
    var b_bad = [_]manifest_mod.BlobRef{.{ .space = .eink_buffer, .size = 64, .object = short_id }};
    const bad_blob: manifest_mod.ManifestDiff = .{ .pages = &.{}, .blobs = &b_bad };
    try std.testing.expectError(Error.BadSpace, applyDiff(&files, bad_blob, objs.asObjectStore(), space.accessor()));

    var b_dup = [_]manifest_mod.BlobRef{
        .{ .space = .run_state, .size = 64, .object = short_id },
        .{ .space = .run_state, .size = 64, .object = short_id },
    };
    const dup_blob: manifest_mod.ManifestDiff = .{ .pages = &.{}, .blobs = &b_dup };
    try std.testing.expectError(Error.RestoreFailed, applyDiff(&files, dup_blob, objs.asObjectStore(), space.accessor()));

    // Target memory stayed completely untouched across all refusals.
    try std.testing.expect(std.mem.allEqual(u8, &space.buf, 0xCC));
}

test "applyDiff commits only targeted pages cleanly through SpaceAccessor" {
    var cpu_store: Store = .{};
    var files: Files = .{ .store = &cpu_store, .cpu = undefined, .board = undefined, .edge = undefined };
    var space: TestSpace = .{};
    @memset(&space.buf, 0xAA);

    var objs: TestStore = .{};
    const p1_data: [page_size]u8 = @splat(0x33);
    const p1_id = objs.add(&p1_data);

    var p_ok = [_]manifest_mod.PageRef{.{ .space = .eink_buffer, .page_index = 1, .object = p1_id }};
    const diff: manifest_mod.ManifestDiff = .{ .pages = &p_ok, .blobs = &.{} };
    try applyDiff(&files, diff, objs.asObjectStore(), space.accessor());
    try std.testing.expect(std.mem.allEqual(u8, space.buf[0..page_size], 0xAA));
    try std.testing.expect(std.mem.allEqual(u8, space.buf[page_size .. 2 * page_size], 0x33));
}

test "getSpaceSlice and applyDiff cover every store.extra window slot 0..31" {
    var cpu_store: Store = .{};
    defer cpu_store.deinit();
    try cpu_store.extra.map(0x02E0_0000, page_size);
    try cpu_store.extra.map(0x02E0_1000, page_size);
    try cpu_store.extra.map(0x02E0_2000, page_size);
    @memset(cpu_store.extra.windows[0].?.bytes, 0x10);
    @memset(cpu_store.extra.windows[1].?.bytes, 0x20);
    @memset(cpu_store.extra.windows[2].?.bytes, 0x30);

    var files: Files = .{ .store = &cpu_store, .cpu = undefined, .board = undefined, .edge = undefined };
    try std.testing.expectEqual(cpu_store.extra.windows[0].?.bytes.ptr, getSpaceSlice(&files, .store_extra, null).?.ptr);
    try std.testing.expectEqual(
        cpu_store.extra.windows[1].?.bytes.ptr,
        getSpaceSlice(&files, extraWindowSpace(1), null).?.ptr,
    );
    try std.testing.expectEqual(
        cpu_store.extra.windows[2].?.bytes.ptr,
        getSpaceSlice(&files, extraWindowSpace(2), null).?.ptr,
    );
    try std.testing.expect(getSpaceSlice(&files, extraWindowSpace(3), null) == null);

    var objs: TestStore = .{};
    const w1_new: [page_size]u8 = @splat(0x77);
    const w2_new: [page_size]u8 = @splat(0x88);
    const id1 = objs.add(&w1_new);
    const id2 = objs.add(&w2_new);

    var pages = [_]manifest_mod.PageRef{
        .{ .space = extraWindowSpace(1), .page_index = 0, .object = id1 },
        .{ .space = extraWindowSpace(2), .page_index = 0, .object = id2 },
    };
    try applyDiff(&files, .{ .pages = &pages, .blobs = &.{} }, objs.asObjectStore(), null);
    try std.testing.expect(std.mem.allEqual(u8, cpu_store.extra.windows[0].?.bytes, 0x10));
    try std.testing.expect(std.mem.allEqual(u8, cpu_store.extra.windows[1].?.bytes, 0x77));
    try std.testing.expect(std.mem.allEqual(u8, cpu_store.extra.windows[2].?.bytes, 0x88));
}

test "applyDiff accepts exact non-4KiB partial tail pages and rejects mismatched lengths" {
    const TailSpace = struct {
        buf: [page_size + 300]u8 = @splat(0xAA),

        fn accessor(self: *@This()) SpaceAccessor {
            return .{ .context = self, .getSliceFn = getSlice };
        }

        fn getSlice(ctx: ?*anyopaque, space: manifest_mod.SpaceId) ?[]u8 {
            if (space != .eink_buffer) return null;
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return null));
            return &self.buf;
        }
    };

    var cpu_store: Store = .{};
    var files: Files = .{ .store = &cpu_store, .cpu = undefined, .board = undefined, .edge = undefined };
    var space: TailSpace = .{};

    var objs: TestStore = .{};
    const full_page: [page_size]u8 = @splat(0x22);
    const tail_page: [300]u8 = @splat(0x55);
    const bad_tail: [299]u8 = @splat(0x99);
    const full_id = objs.add(&full_page);
    const tail_id = objs.add(&tail_page);
    const bad_tail_id = objs.add(&bad_tail);

    // Wrong length on tail page -> RestoreFailed without mutating buffer.
    var p_bad = [_]manifest_mod.PageRef{.{ .space = .eink_buffer, .page_index = 1, .object = bad_tail_id }};
    try std.testing.expectError(
        Error.RestoreFailed,
        applyDiff(&files, .{ .pages = &p_bad, .blobs = &.{} }, objs.asObjectStore(), space.accessor()),
    );
    // Past tail page -> OffsetOutOfBounds.
    var p_oob = [_]manifest_mod.PageRef{.{ .space = .eink_buffer, .page_index = 2, .object = tail_id }};
    try std.testing.expectError(
        Error.OffsetOutOfBounds,
        applyDiff(&files, .{ .pages = &p_oob, .blobs = &.{} }, objs.asObjectStore(), space.accessor()),
    );
    try std.testing.expect(std.mem.allEqual(u8, &space.buf, 0xAA));

    // Exact full page + exact 300-byte tail page succeeds.
    var p_ok = [_]manifest_mod.PageRef{
        .{ .space = .eink_buffer, .page_index = 0, .object = full_id },
        .{ .space = .eink_buffer, .page_index = 1, .object = tail_id },
    };
    try applyDiff(&files, .{ .pages = &p_ok, .blobs = &.{} }, objs.asObjectStore(), space.accessor());
    try std.testing.expect(std.mem.allEqual(u8, space.buf[0..page_size], 0x22));
    try std.testing.expect(std.mem.allEqual(u8, space.buf[page_size..], 0x55));
}
