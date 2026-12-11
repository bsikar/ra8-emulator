//! Recording one reverse-window slot, and re-executing a recorded complex
//! slot against its digest (section 2.5).
//!
//! A slot is one replayed step on one core. Its guest-memory writes land
//! in the joined trail (trail.zig) and move into the window trail's slot;
//! the state beside guest memory is saved after the step and kept as an
//! XOR delta against the state before it. A slot that touched the board or
//! a part is complex, and its digest covers the side image after the step
//! and every write the step made, with the bytes each store write left.
//!
//! A structural barrier in a slot means the byte list no longer describes
//! the storage, so the window cannot reach back across it: every slot
//! before it is dropped and the hot checkpoint is planted again after it.
const window_trail = @import("window_trail.zig");

const std = @import("std");

const delta_mod = @import("window_delta.zig");
const digest_mod = @import("window_digest.zig");
const engine = @import("window_engine.zig");
const micro_sections = @import("micro_sections.zig");
const port_mod = @import("window_port.zig");
const slot_mod = @import("window_slot.zig");
const trail_mod = @import("trail.zig");

const ReverseWindow = engine.ReverseWindow;
const Core = engine.Core;
const Digest = engine.Digest;

/// Runs and records one slot at the window's end.
pub fn recordSlot(w: *ReverseWindow, core: engine.Core) !void {
    return recordSlotWith(w, core, false);
}

/// Records the slot the live run executes at the window's end, on `core`'s
/// turn. A run that stopped before any slot leaves the window as it was
/// (StepError.NoSlot); any other failure drops it, since the machine has
/// moved on.
pub fn extendLive(w: *ReverseWindow, core: engine.Core) !void {
    if (w.rebuild != null) return engine.Error.Rebuilding;
    try w.checkLine();
    if (w.cursor() != w.count()) return engine.Error.NoWindow;
    recordSlotWith(w, core, true) catch |err| {
        if (err != port_mod.StepError.NoSlot) w.drop();
        return err;
    };
}

/// What a slot did to the state beside guest memory: its delta, and the
/// whole post image when the slot was saved whole (`whole`).
const Side = struct {
    delta: delta_mod.Delta,
    post: std.ArrayList(u8) = .empty,
    whole: bool = true,
};

/// Whether the slot only ran inside one core's stretch and touched no
/// peripheral, system control or part: its board state is as it was, so
/// only the core sections need saving.
fn quiet(
    w: *ReverseWindow,
    pre: engine.Position,
    post: engine.Position,
    touches: ?u64,
    records: []const trail_mod.Record,
) bool {
    const before = touches orelse return false;
    if ((w.port.touchCount() orelse return false) != before) return false;
    if (pre.r != post.r or pre.phase != post.phase) return false;
    if (pre.phase != .cpu0 and pre.phase != .cpu1) return false;
    return !touchesPart(records);
}

/// The delta the slot made: from the core sections alone for a quiet one
/// whose sections kept their layout, else from the whole side save.
fn sideOf(w: *ReverseWindow, is_quiet: bool) !Side {
    if (is_quiet) if (try coreDelta(w)) |delta| return .{ .delta = delta, .whole = false };
    var post: std.ArrayList(u8) = .empty;
    errdefer post.deinit(w.allocator);
    try w.port.sideInto(w.allocator, &post);
    return .{ .delta = try delta_mod.encode(w.allocator, w.image.items, post.items), .post = post };
}

fn coreDelta(w: *ReverseWindow) !?delta_mod.Delta {
    var core: std.ArrayList(u8) = .empty;
    defer core.deinit(w.allocator);
    try w.port.coreInto(w.allocator, &core);
    const span = (try delta_mod.coreSpan(w.image.items)) orelse return null;
    if (span.hi - span.lo != core.items.len) return null;
    return try delta_mod.encodeRuns(w.allocator, w.image.items[span.lo..span.hi], core.items, span.lo);
}

fn recordSlotWith(w: *ReverseWindow, core: engine.Core, live: bool) !void {
    if (!w.recording.attached) return engine.Error.TrailDisarmed;
    const cpu = w.port.cpu(core) orelse return engine.Error.CoreMissing;
    const pre_pos = w.port.position();
    const pre_slots0 = if (w.port.cpu(.cpu0)) |c| c.slots else 0;
    const pre_slots1 = if (w.port.cpu(.cpu1)) |c| c.slots else 0;
    const pre_arch = slot_mod.ArchState.capture(cpu);
    w.trail.startSlot(core, pre_pos, &pre_arch);
    const mark = w.trail.recording_mark;
    errdefer {
        w.trail.active_slot = false;
        discardFrom(w.recording, mark);
    }
    const touches = w.port.touchCount();
    w.port.beginMicro();
    if (live) try w.port.stepLive(core) else try w.port.step(core);
    const micro_mask = w.port.touchedMask();
    const post_pos = w.port.position();
    if ((engine.Position.order(
        post_pos,
        pre_pos,
    ) orelse return engine.Error.OtherLine) != .gt) return engine.Error.NoProgress;
    const retired = retiredChanged(w, pre_slots0, pre_slots1);

    const records = w.recording.records[mark..w.recording.record_count];
    var side = try sideOf(w, quiet(w, pre_pos, post_pos, touches, records));
    defer side.post.deinit(w.allocator);
    errdefer side.delta.deinit(w.allocator);
    const kind: engine.Kind = if (side.delta.board or touchesPart(records)) .complex else .ram_cpu;
    const digest: Digest = if (kind == .complex) try slotDigest(w, side.post.items, records) else @splat(0);
    var micro = try captureSlotMicro(w, kind, side.post.items, micro_mask);
    defer micro.deinit(w.allocator);
    try w.slots.ensureUnusedCapacity(w.allocator, 1);
    const post_arch = slot_mod.ArchState.capture(cpu);
    const trail_kind: window_trail.SlotKind = if (kind == .complex) .complex else .ram_cpu;
    try w.trail.endSlotWithMicro(&post_arch, trail_kind, micro.bytes);
    if (w.trail.slotAt(w.trail.count - 1).slot.kind == .barrier) {
        return resetAfterBarrier(w, &side.delta);
    }
    if (side.whole) {
        std.mem.swap(std.ArrayList(u8), &w.image, &side.post);
    } else {
        try side.delta.flip(w.allocator, &w.image, true);
    }
    w.slots.appendAssumeCapacity(
        .{
            .pre = pre_pos,
            .post = post_pos,
            .core = core,
            .kind = kind,
            .retired = retired,
            .delta = side.delta,
            .digest = digest,
        },
    );
    w.slot_bytes += w.slotAt(w.count() - 1).bytes();
    w.enforceBudget();
}

fn retiredChanged(w: *ReverseWindow, pre0: u64, pre1: u64) bool {
    const post0 = if (w.port.cpu(.cpu0)) |c| c.slots else 0;
    const post1 = if (w.port.cpu(.cpu1)) |c| c.slots else 0;
    return post0 != pre0 or post1 != pre1;
}

fn captureSlotMicro(
    w: *ReverseWindow,
    kind: engine.Kind,
    post_side: []const u8,
    touched_mask: u64,
) !micro_sections.CompactCapture {
    if (kind != .complex) return .{};
    return micro_sections.captureCompact(w.allocator, w.image.items, post_side, touched_mask);
}

fn resetAfterBarrier(w: *ReverseWindow, delta: *delta_mod.Delta) !void {
    delta.deinit(w.allocator);
    delta.* = .{};
    while (w.count() > 0) {
        w.evictOldest();
    }
    while (w.trail.count > 0) {
        w.trail.evictOldest();
    }
    errdefer w.drop();
    try w.plant();
}

/// Finds the exact slot boundary index matching `position` inside `w`, or null.
pub fn findPosition(w: *ReverseWindow, position: engine.Position) ?usize {
    if (!w.ready()) return null;
    if (w.end()) |end_pos| {
        if (std.meta.eql(end_pos, position)) return w.count();
    }
    var i: usize = 0;
    while (i < w.count()) : (i += 1) {
        if (std.meta.eql(w.slotAt(i).pre, position)) return i;
    }
    return null;
}

/// Walks `w` to `position` without dropping reusable slots if an exact match exists.
pub fn walkToPosition(w: *ReverseWindow, position: engine.Position) !bool {
    const idx = findPosition(w, position) orelse return false;
    try w.walkTo(idx);
    return true;
}

/// Redoes a complex slot: the machine stands at its pre-state, so the slot
/// runs again and its fresh writes and side image must hash to the stored
/// digest. On a match the fresh pre-images replace the trail slot's bytes;
/// on a mismatch the fresh writes are rolled back, the pre-state sections
/// reloaded, and the refusal kept with the slot's position.
pub fn reexecute(w: *ReverseWindow, slot: *engine.Slot) !void {
    const payload = w.trail.slotAt(w.cursor());
    const mark = w.recording.record_count;
    errdefer rollback(w, mark) catch w.drop();
    try w.port.step(slot.core);
    var post_image: std.ArrayList(u8) = .empty;
    defer post_image.deinit(w.allocator);
    try w.port.sideInto(w.allocator, &post_image);
    const fresh = w.recording.records[mark..w.recording.record_count];
    const actual = try slotDigest(w, post_image.items, fresh);
    if (!std.mem.eql(u8, &actual, &slot.digest) or !sameShape(payload.byte_records, fresh)) {
        w.refusal = .{
            .position = slot.pre,
            .expected_digest = slot.digest,
            .actual_digest = actual,
            .core = slot.core,
        };
        return digest_mod.RedoError.HistoryDivergence;
    }
    for (payload.byte_records, fresh) |*kept, one| {
        w.recording.allocator.free(kept.data);
        kept.data = one.bytes.pre;
    }
    w.recording.record_count = mark;
    w.trail.cursor += 1;
    std.mem.swap(std.ArrayList(u8), &w.image, &post_image);
}

/// The post digest of one slot: the side image, then every write's place
/// and, for a store write, the bytes it left.
pub fn slotDigest(w: *ReverseWindow, image: []const u8, records: []const trail_mod.Record) !Digest {
    const wtrail_mod = window_trail;
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update(image);
    var buffer: [256]u8 = undefined;
    for (records) |one| {
        switch (one) {
            .barrier => hasher.update("barrier"),
            .bytes => |b| {
                var head: [17]u8 = undefined;
                std.mem.writeInt(u32, head[0..4], b.base, .little);
                std.mem.writeInt(u64, head[4..12], b.offset, .little);
                std.mem.writeInt(u16, head[12..14], b.part orelse std.math.maxInt(u16), .little);
                std.mem.writeInt(u16, head[14..16], @intCast(@min(b.pre.len, std.math.maxInt(u16))), .little);
                head[16] = @backingInt(b.initiator);
                hasher.update(&head);
                if (b.part != null) continue;
                const s = w.trail.storeFor(b.initiator);
                const address: u32 = @intCast(b.base + b.offset);
                var done: usize = 0;
                while (done < b.pre.len) {
                    const n = @min(buffer.len, b.pre.len - done);
                    try wtrail_mod.WindowTrail.pureReadFrom(s, address + @as(u32, @intCast(done)), buffer[0..n]);
                    hasher.update(buffer[0..n]);
                    done += n;
                }
            },
        }
    }
    var full: [32]u8 = undefined;
    hasher.final(&full);
    return full[0..16].*;
}

fn touchesPart(records: []const trail_mod.Record) bool {
    for (records) |one| {
        switch (one) {
            .barrier => return true,
            .bytes => |b| if (b.part != null) return true,
        }
    }
    return false;
}

fn sameShape(kept: []const window_trail.ByteSwapRecord, fresh: []const trail_mod.Record) bool {
    if (kept.len != fresh.len) return false;
    for (kept, fresh) |a, one| {
        switch (one) {
            .barrier => return false,
            .bytes => |b| if (a.base != b.base or
                a.offset != b.offset or
                a.part != b.part or
                a.initiator != b.initiator or
                a.data.len != b.pre.len) return false,
        }
    }
    return true;
}

/// Puts back what the records from `mark` overwrote, newest first, frees
/// them, and reloads the side image the cursor stands on.
fn rollback(w: *ReverseWindow, mark: usize) !void {
    var i = w.recording.record_count;
    while (i > mark) {
        i -= 1;
        switch (w.recording.records[i]) {
            .barrier => {},
            .bytes => |b| if (b.part) |part| {
                if (part < w.recording.part_count) {
                    const restore = w.recording.parts[part];
                    restore.raw(restore.ctx, @truncate(b.offset), b.pre);
                }
            } else {
                const s = w.trail.storeFor(b.initiator);
                const address: u32 = @intCast(b.base + b.offset);
                try s.rawWrite(address, b.pre);
                s.fan().notify(address, b.pre.len);
            },
        }
    }
    discardFrom(w.recording, mark);
    try w.port.loadSide(w.image.items, true);
}

/// Frees the records from `mark` on: they belong to no slot.
pub fn discardFrom(recording: *trail_mod.Recording, mark: usize) void {
    for (recording.records[mark..recording.record_count]) |*one| {
        switch (one.*) {
            .bytes => |*b| b.deinit(recording.allocator),
            .barrier => {},
        }
    }
    recording.record_count = mark;
}
