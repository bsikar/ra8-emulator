//! Bidirectional checkpoint scrub cache: retains a small LRU of unpacked
//! checkpoint bases, decoded manifests, and bounded +/-delta micro-checkpoint
//! deltas (-32..+32 rounds) across rapid scrubs.
const std = @import("std");

const manifest_mod = @import("manifest.zig");
const position_mod = @import("position.zig");

pub const Position = position_mod.Position;
pub const Manifest = manifest_mod.Manifest;

/// Default bidirectional round radius around a cached checkpoint base.
pub const default_delta_radius: u64 = 32;
/// Maximum retained micro-checkpoint deltas per cached checkpoint base.
pub const default_max_deltas: usize = 64;
/// Default LRU entry cap.
pub const default_max_entries: usize = 8;
/// Default byte budget for retained checkpoint bases and deltas.
pub const default_max_bytes: usize = 64 * 1024 * 1024;

pub const WarmSpan = struct {
    branch: u32,
    start_r: u64,
    end_r: u64,
    checkpoint_id: u32,
    delta_count: u16,
};

pub const DeltaSlot = struct {
    position: Position,
    touched_mask: u64,
    bytes: []u8,

    pub fn deinit(self: *DeltaSlot, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.* = undefined;
    }
};

pub const Entry = struct {
    checkpoint_id: u32,
    object: [16]u8,
    position: Position,
    bytes: []u8 = &.{},
    manifest: ?Manifest = null,
    deltas: std.ArrayListUnmanaged(DeltaSlot) = .empty,
    delta_bytes: usize = 0,
    span_lo: u64 = 0,
    span_hi: u64 = 0,
    last_used: u64 = 0,

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        if (self.manifest) |*m| m.deinit(allocator);
        for (self.deltas.items) |*d| {
            d.deinit(allocator);
        }
        self.deltas.deinit(allocator);
        self.* = undefined;
    }

    pub fn heldBytes(self: *const Entry) usize {
        const man_bytes: usize = if (self.manifest) |m|
            m.pages.len * @sizeOf(manifest_mod.PageRef) + m.blobs.len * @sizeOf(manifest_mod.BlobRef)
        else
            0;
        return self.bytes.len + self.delta_bytes + man_bytes;
    }

    pub fn covers(self: *const Entry, pos: Position) bool {
        return pos.branch == self.position.branch and pos.r >= self.span_lo and pos.r <= self.span_hi;
    }
};

pub const ScrubCache = struct {
    allocator: std.mem.Allocator,
    max_entries: usize = default_max_entries,
    max_bytes: usize = default_max_bytes,
    delta_radius: u64 = default_delta_radius,
    max_deltas: usize = default_max_deltas,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    used_bytes: usize = 0,
    tick: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, max_entries: usize, max_bytes: usize) ScrubCache {
        return .{
            .allocator = allocator,
            .max_entries = @max(max_entries, 1),
            .max_bytes = max_bytes,
        };
    }

    pub fn deinit(self: *ScrubCache) void {
        for (self.entries.items) |*entry| {
            entry.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
        self.used_bytes = 0;
    }

    pub fn entryCount(self: *const ScrubCache) usize {
        return self.entries.items.len;
    }

    pub fn usedBytes(self: *const ScrubCache) usize {
        return self.used_bytes;
    }

    /// Lookup by checkpoint object digest and refresh LRU recency.
    pub fn get(self: *ScrubCache, object: [16]u8) ?*Entry {
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, &entry.object, &object)) continue;
            self.tick += 1;
            entry.last_used = self.tick;
            return entry;
        }
        return null;
    }

    /// Read-only lookup without mutating LRU order.
    pub fn peek(self: *const ScrubCache, object: [16]u8) ?*const Entry {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, &entry.object, &object)) return entry;
        }
        return null;
    }

    /// Insert or update an unpacked checkpoint base in the LRU cache.
    pub fn putBase(
        self: *ScrubCache,
        checkpoint_id: u32,
        object: [16]u8,
        position: Position,
        bytes: []const u8,
    ) !*Entry {
        if (self.get(object)) |existing| {
            if (bytes.len > 0 and existing.bytes.len == 0) {
                const copy = try self.allocator.dupe(u8, bytes);
                existing.bytes = copy;
                self.used_bytes += copy.len;
                self.enforceBudget(object);
            }
            return self.get(object).?;
        }
        const owned = if (bytes.len > 0) try self.allocator.dupe(u8, bytes) else @constCast(&[_]u8{});
        errdefer if (owned.len > 0) self.allocator.free(owned);
        self.tick += 1;
        const entry = Entry{
            .checkpoint_id = checkpoint_id,
            .object = object,
            .position = position,
            .bytes = owned,
            .span_lo = position.r -| self.delta_radius,
            .span_hi = position.r +| self.delta_radius,
            .last_used = self.tick,
        };
        try self.entries.append(self.allocator, entry);
        self.used_bytes += owned.len;
        self.enforceBudget(object);
        return self.get(object).?;
    }

    /// Attach or replace the decoded manifest on a cached checkpoint entry.
    pub fn attachManifest(
        self: *ScrubCache,
        checkpoint_id: u32,
        object: [16]u8,
        position: Position,
        manifest: Manifest,
    ) !*Entry {
        const entry = try self.putBase(checkpoint_id, object, position, &.{});
        const old_bytes = entry.heldBytes();
        if (entry.manifest) |*prev| prev.deinit(self.allocator);
        entry.manifest = manifest;
        const new_bytes = entry.heldBytes();
        self.used_bytes = self.used_bytes -| old_bytes + new_bytes;
        self.enforceBudget(object);
        return self.get(object).?;
    }

    /// Record a compact +/-delta micro-checkpoint anchored to `object`.
    pub fn recordDelta(
        self: *ScrubCache,
        object: [16]u8,
        pos: Position,
        touched_mask: u64,
        micro_bytes: []const u8,
    ) !bool {
        const entry = self.get(object) orelse return false;
        if (pos.branch != entry.position.branch) return false;
        const dist = if (pos.r >= entry.position.r) pos.r - entry.position.r else entry.position.r - pos.r;
        if (dist > self.delta_radius) return false;

        for (entry.deltas.items) |*existing| {
            if (std.meta.eql(existing.position, pos)) return true;
        }
        const copy = if (micro_bytes.len > 0) try self.allocator.dupe(u8, micro_bytes) else @constCast(&[_]u8{});
        errdefer if (copy.len > 0) self.allocator.free(copy);
        if (entry.deltas.items.len >= self.max_deltas) {
            var dropped = entry.deltas.orderedRemove(0);
            entry.delta_bytes -|= dropped.bytes.len;
            self.used_bytes -|= dropped.bytes.len;
            dropped.deinit(self.allocator);
        }
        try entry.deltas.append(self.allocator, .{
            .position = pos,
            .touched_mask = touched_mask,
            .bytes = copy,
        });
        entry.delta_bytes += copy.len;
        self.used_bytes += copy.len;
        self.enforceBudget(object);
        return true;
    }

    /// Find an exact micro-checkpoint delta for `pos` under `object`.
    pub fn findDelta(self: *const ScrubCache, object: [16]u8, pos: Position) ?*const DeltaSlot {
        const entry = self.peek(object) orelse return null;
        for (entry.deltas.items) |*slot| {
            if (std.meta.eql(slot.position, pos)) return slot;
        }
        return null;
    }

    /// Whether `pos` sits within any retained checkpoint's +/-delta warm radius.
    pub fn isWarm(self: *const ScrubCache, pos: Position) bool {
        for (self.entries.items) |*entry| {
            if (entry.covers(pos)) return true;
        }
        return false;
    }

    /// Copy warm +/-delta spans on `branch` into `out`.
    pub fn warmSpans(self: *const ScrubCache, branch: u32, out: []WarmSpan) usize {
        var written: usize = 0;
        for (self.entries.items) |*entry| {
            if (entry.position.branch != branch) continue;
            if (written >= out.len) break;
            out[written] = .{
                .branch = entry.position.branch,
                .start_r = entry.span_lo,
                .end_r = entry.span_hi,
                .checkpoint_id = entry.checkpoint_id,
                .delta_count = @intCast(@min(entry.deltas.items.len, std.math.maxInt(u16))),
            };
            written += 1;
        }
        return written;
    }

    fn enforceBudget(self: *ScrubCache, keep_object: [16]u8) void {
        while (self.entries.items.len > self.max_entries or
            (self.max_bytes > 0 and self.used_bytes > self.max_bytes and self.entries.items.len > 1))
        {
            const victim = self.oldestVictim(keep_object) orelse break;
            self.evictAt(victim);
        }
    }

    fn oldestVictim(self: *const ScrubCache, keep_object: [16]u8) ?usize {
        var best: ?usize = null;
        for (self.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, &entry.object, &keep_object) and self.entries.items.len > 1) continue;
            if (best == null or entry.last_used < self.entries.items[best.?].last_used) best = i;
        }
        return best;
    }

    fn evictAt(self: *ScrubCache, index: usize) void {
        var removed = self.entries.orderedRemove(index);
        self.used_bytes -|= removed.heldBytes();
        removed.deinit(self.allocator);
    }
};
