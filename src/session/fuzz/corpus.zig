//! In-memory fuzzing corpus and AFLFast-style energy scheduler (RA8EMU-1438).
//!
//! Stores deduplicated interesting seed inputs, scores them by coverage gain,
//! execution speed, input length, and fuzz count, and picks next inputs plus
//! splice partners. Strictly in-memory (no host file I/O — ADR 0004 D20).
const std = @import("std");

pub const Meta = struct {
    exec_us: u64 = 100,
    edges_found: u32 = 1,
    depth: u32 = 0,
    favored: bool = true,
};

pub const Entry = struct {
    id: u32,
    data: []u8,
    hash: u64,
    exec_us: u64,
    edges_found: u32,
    depth: u32,
    fuzz_count: u32 = 0,
    favored: bool = true,
};

pub const Corpus = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    seen_hashes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    cursor: usize = 0,
    total_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Corpus {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Corpus) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.data);
        }
        self.entries.deinit(self.allocator);
        self.seen_hashes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Add `data` if its content hash is unseen. Returns entry ID or null if duplicate.
    pub fn add(self: *Corpus, data: []const u8, meta: Meta) error{OutOfMemory}!?u32 {
        const hash = std.hash.Wyhash.hash(0x5241_3846, data);
        if (self.seen_hashes.contains(hash)) return null;

        const copy = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(copy);

        const id: u32 = @intCast(self.entries.items.len);
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        try self.seen_hashes.put(self.allocator, hash, {});
        self.entries.appendAssumeCapacity(.{
            .id = id,
            .data = copy,
            .hash = hash,
            .exec_us = @max(meta.exec_us, 1),
            .edges_found = meta.edges_found,
            .depth = meta.depth,
            .favored = meta.favored,
        });
        self.total_bytes += copy.len;
        return id;
    }

    /// Compute AFLFast-style mutation energy for an entry: favors fresher,
    /// faster, shorter, and higher-coverage entries.
    pub fn energyFor(self: *const Corpus, entry: *const Entry) u32 {
        _ = self;
        var energy: u32 = 16;
        if (entry.favored) energy *= 2;
        if (entry.edges_found > 4) energy += 16;
        if (entry.data.len <= 32) energy += 8;
        if (entry.exec_us < 200) energy += 8;

        const shift: u5 = @intCast(@min(entry.fuzz_count, 5));
        energy = @max(energy >> shift, 2);
        return @min(energy, 128);
    }

    /// Select the next corpus entry to fuzz, biasing strongly toward favored
    /// and under-fuzzed entries.
    pub fn selectNext(self: *Corpus, rng: std.Random) ?*Entry {
        const n = self.entries.items.len;
        if (n == 0) return null;

        var best_idx = self.cursor % n;
        var best_score = scoreEntry(&self.entries.items[best_idx]);
        const probes = @min(n, 8);
        var p: usize = 0;
        while (p < probes) : (p += 1) {
            const idx = (self.cursor + p) % n;
            const sc = scoreEntry(&self.entries.items[idx]);
            if (sc > best_score) {
                best_score = sc;
                best_idx = idx;
            }
        }
        // Occasional random exploration prevents local starvation.
        if (n > 1 and rng.intRangeLessThan(u8, 0, 16) == 0) {
            best_idx = rng.intRangeLessThan(usize, 0, n);
        }
        self.cursor = (best_idx + 1) % n;
        const chosen = &self.entries.items[best_idx];
        chosen.fuzz_count +|= 1;
        return chosen;
    }

    /// Pick a distinct corpus item's bytes for splice crossover.
    pub fn pickSplicePartner(self: *const Corpus, rng: std.Random, exclude_id: u32) ?[]const u8 {
        const n = self.entries.items.len;
        if (n < 2) return null;
        var idx = rng.intRangeLessThan(usize, 0, n);
        if (self.entries.items[idx].id == exclude_id) {
            idx = (idx + 1) % n;
        }
        return self.entries.items[idx].data;
    }

    pub fn count(self: *const Corpus) usize {
        return self.entries.items.len;
    }

    pub fn get(self: *const Corpus, idx: usize) *const Entry {
        return &self.entries.items[idx];
    }
};

fn scoreEntry(entry: *const Entry) u64 {
    var score: u64 = if (entry.favored) 1000 else 250;
    score += @as(u64, entry.edges_found) * 40;
    const penalty = (@as(u64, entry.fuzz_count) * 120) + (entry.data.len / 4);
    return if (score > penalty) score - penalty else 1;
}

// --- tests ---

test "Corpus deduplicates inputs and prioritizes fresher favored entries" {
    const allocator = std.testing.allocator;
    var corpus = Corpus.init(allocator);
    defer corpus.deinit();

    const id0 = try corpus.add("seed-a", .{ .edges_found = 2, .favored = true });
    try std.testing.expectEqual(@as(?u32, 0), id0);
    // Duplicate rejected.
    try std.testing.expectEqual(@as(?u32, null), try corpus.add("seed-a", .{}));

    const id1 = try corpus.add("seed-b-high-cov", .{ .edges_found = 12, .favored = true });
    try std.testing.expectEqual(@as(?u32, 1), id1);
    try std.testing.expectEqual(@as(usize, 2), corpus.count());

    var prng = std.Random.DefaultPrng.init(42);
    const first = corpus.selectNext(prng.random()).?;
    try std.testing.expectEqual(@as(u32, 1), first.id);
    try std.testing.expect(corpus.energyFor(first) >= 2);

    const partner = corpus.pickSplicePartner(prng.random(), first.id).?;
    try std.testing.expectEqualStrings("seed-a", partner);
}
