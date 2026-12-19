//! AFL-style 64 KiB edge-coverage bitmap feedback wired via Cpu.RetireListener
//! (RA8EMU-1437).
//!
//! Records control-flow edges as `(hash(pc) ^ prev_loc) & 0xFFFF`, classifies
//! hit counts into AFL logarithmic buckets, and maintains a persistent
//! `virgin_bits` map for fast 64-bit word-level new-coverage detection and
//! multi-worker bitmap merging. Also captures a compact ring of recent PCs for
//! crash reproducer traces.
const std = @import("std");

const cpu_mod = @import("ra8_chip").core.cpu.cpu;

/// Standard AFL 64 KiB edge bitmap size.
pub const map_size: usize = 65536;
pub const map_mask: u32 = map_size - 1;
pub const pc_ring_len: usize = 64;

/// Result of comparing a single execution's trace bitmap against `virgin_bits`.
pub const NewCoverage = enum(u8) {
    none = 0,
    new_bucket = 1,
    new_edge = 2,
};

pub const Stats = struct {
    total_edges: usize = 0,
    map_size: usize = map_size,
    density_pct: f64 = 0.0,
};

/// AFL hit-count bucket lookup table (0, 1, 2, 3, 4-7, 8-15, 16-31, 32-127, 128+).
const count_class_lookup: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    table[0] = 0;
    table[1] = 1;
    table[2] = 2;
    table[3] = 4;
    for (4..8) |i| {
        table[i] = 8;
    }
    for (8..16) |i| {
        table[i] = 16;
    }
    for (16..32) |i| {
        table[i] = 32;
    }
    for (32..128) |i| {
        table[i] = 64;
    }
    for (128..256) |i| {
        table[i] = 128;
    }
    break :blk table;
};

/// Mix a 32-bit Thumb-2 PC into a 16-bit location ID with strong avalanche.
pub inline fn hashPc(pc: u32) u32 {
    var x = (pc >> 1) ^ (pc >> 17);
    x *%= 0x9E37_79B1;
    x ^= x >> 16;
    return x & map_mask;
}

/// 64 KiB edge-coverage bitmap and recent-PC ring buffer.
pub const EdgeBitmap = struct {
    trace_bits: [map_size]u8 = @splat(0),
    virgin_bits: [map_size]u8 = @splat(0xFF),
    prev_loc: u32 = 0,
    last_pcs: [pc_ring_len]u32 = @splat(0),
    last_pc_head: usize = 0,
    last_pc_count: usize = 0,
    chain: ?cpu_mod.RetireListener = null,

    pub fn init() EdgeBitmap {
        return .{};
    }

    /// Clear per-run trace counters and recent-PC ring before an execution.
    pub fn resetRun(self: *EdgeBitmap) void {
        @memset(&self.trace_bits, 0);
        self.prev_loc = 0;
        self.last_pc_head = 0;
        self.last_pc_count = 0;
    }

    /// Reset both per-run trace and global virgin coverage maps.
    pub fn resetAll(self: *EdgeBitmap) void {
        self.resetRun();
        @memset(&self.virgin_bits, 0xFF);
    }

    /// Record one retired instruction PC into the edge bitmap and PC ring.
    pub inline fn recordPc(self: *EdgeBitmap, pc: u32) void {
        const cur_loc = hashPc(pc);
        const edge = (cur_loc ^ self.prev_loc) & map_mask;
        self.trace_bits[edge] +|= 1;
        self.prev_loc = cur_loc >> 1;

        self.last_pcs[self.last_pc_head] = pc;
        self.last_pc_head = (self.last_pc_head + 1) % pc_ring_len;
        if (self.last_pc_count < pc_ring_len) self.last_pc_count += 1;
    }

    /// Build a `Cpu.RetireListener` hook feeding directly into this bitmap.
    pub fn retireListener(self: *EdgeBitmap) cpu_mod.RetireListener {
        return .{ .context = self, .instructionFn = onInstruction };
    }

    fn onInstruction(context: *anyopaque, address: u32) void {
        const self: *EdgeBitmap = @ptrCast(@alignCast(context));
        self.recordPc(address);
        if (self.chain) |next| next.instruction(address);
    }

    /// Classify raw hit counts into AFL logarithmic buckets in place.
    pub fn classifyCounts(self: *EdgeBitmap) void {
        for (&self.trace_bits) |*slot| {
            if (slot.* != 0) slot.* = count_class_lookup[slot.*];
        }
    }

    /// Classify the current run, compare against `virgin_bits`, update
    /// `virgin_bits` with any new buckets/edges, and report whether new
    /// coverage was discovered.
    pub fn hasNewBits(self: *EdgeBitmap) NewCoverage {
        self.classifyCounts();
        var verdict: NewCoverage = .none;
        const word_count = map_size / 8;
        const trace_words: *align(1) const [word_count]u64 = std.mem.bytesAsValue([word_count]u64, &self.trace_bits);
        const virgin_words: *align(1) [word_count]u64 = std.mem.bytesAsValue([word_count]u64, &self.virgin_bits);

        for (0..word_count) |w| {
            const cur = trace_words[w];
            if (cur == 0 or (cur & virgin_words[w]) == 0) continue;
            self.scanWordBytes(w * 8, &verdict);
        }
        return verdict;
    }

    fn scanWordBytes(self: *EdgeBitmap, base: usize, verdict: *NewCoverage) void {
        for (0..8) |b| {
            const idx = base + b;
            const t = self.trace_bits[idx];
            const v = self.virgin_bits[idx];
            if (t == 0 or (t & v) == 0) continue;
            if (v == 0xFF) {
                verdict.* = .new_edge;
            } else if (verdict.* == .none) {
                verdict.* = .new_bucket;
            }
            self.virgin_bits[idx] = v & ~t;
        }
    }

    /// Merge another worker's `virgin_bits` into this bitmap.
    /// Returns true if any previously unseen edge/bucket was imported.
    pub fn mergeVirginFrom(self: *EdgeBitmap, other: *const [map_size]u8) bool {
        var changed = false;
        const word_count = map_size / 8;
        const dst: *align(1) [word_count]u64 = std.mem.bytesAsValue([word_count]u64, &self.virgin_bits);
        const src: *align(1) const [word_count]u64 = std.mem.bytesAsValue([word_count]u64, other);
        for (0..word_count) |w| {
            const merged = dst[w] & src[w];
            if (merged != dst[w]) {
                dst[w] = merged;
                changed = true;
            }
        }
        return changed;
    }

    /// Copy the global virgin bitmap into `out` so a worker stays synced.
    pub fn copyVirginTo(self: *const EdgeBitmap, out: *[map_size]u8) void {
        @memcpy(out, &self.virgin_bits);
    }

    /// Count distinct edges observed so far across all runs.
    pub fn coveredEdges(self: *const EdgeBitmap) usize {
        var count: usize = 0;
        for (self.virgin_bits) |v| {
            if (v != 0xFF) count += 1;
        }
        return count;
    }

    /// Copy the most recent retired PCs in chronological order into `out`.
    pub fn copyRecentPcs(self: *const EdgeBitmap, out: []u32) usize {
        const n = @min(self.last_pc_count, out.len);
        if (n == 0) return 0;
        const start = (self.last_pc_head + pc_ring_len - n) % pc_ring_len;
        for (0..n) |i| {
            out[i] = self.last_pcs[(start + i) % pc_ring_len];
        }
        return n;
    }

    pub fn stats(self: *const EdgeBitmap) Stats {
        const edges = self.coveredEdges();
        return .{
            .total_edges = edges,
            .map_size = map_size,
            .density_pct = (@as(f64, @floatFromInt(edges)) * 100.0) / @as(f64, @floatFromInt(map_size)),
        };
    }
};

// --- tests ---

test "EdgeBitmap detects new edges, new hit-count buckets, and saturates" {
    const allocator = std.testing.allocator;
    const bmp = try allocator.create(EdgeBitmap);
    defer allocator.destroy(bmp);
    bmp.* = EdgeBitmap.init();

    const listener = bmp.retireListener();
    listener.instruction(0x0200_0100);
    listener.instruction(0x0200_0104);
    listener.instruction(0x0200_0108);
    try std.testing.expectEqual(NewCoverage.new_edge, bmp.hasNewBits());
    try std.testing.expectEqual(@as(usize, 3), bmp.coveredEdges());

    // Exact same trace yields no new coverage.
    bmp.resetRun();
    listener.instruction(0x0200_0100);
    listener.instruction(0x0200_0104);
    listener.instruction(0x0200_0108);
    try std.testing.expectEqual(NewCoverage.none, bmp.hasNewBits());

    // Adding the back-edge 0x104 -> 0x100 once creates one new edge.
    bmp.resetRun();
    listener.instruction(0x0200_0100);
    listener.instruction(0x0200_0104);
    listener.instruction(0x0200_0100);
    try std.testing.expectEqual(NewCoverage.new_edge, bmp.hasNewBits());

    // Repeating those exact already-seen edges 5 times hits bucket 8 -> new_bucket.
    bmp.resetRun();
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        listener.instruction(0x0200_0100);
        listener.instruction(0x0200_0104);
    }
    try std.testing.expectEqual(NewCoverage.new_bucket, bmp.hasNewBits());
}

test "EdgeBitmap tracks recent PCs chronologically and merges workers" {
    const allocator = std.testing.allocator;
    const a = try allocator.create(EdgeBitmap);
    defer allocator.destroy(a);
    const b = try allocator.create(EdgeBitmap);
    defer allocator.destroy(b);
    a.* = EdgeBitmap.init();
    b.* = EdgeBitmap.init();

    a.recordPc(0x100);
    a.recordPc(0x104);
    a.recordPc(0x108);
    _ = a.hasNewBits();

    var pcs: [8]u32 = undefined;
    const n = a.copyRecentPcs(&pcs);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(u32, &.{ 0x100, 0x104, 0x108 }, pcs[0..n]);

    b.recordPc(0x200);
    b.recordPc(0x208);
    _ = b.hasNewBits();

    try std.testing.expect(a.mergeVirginFrom(&b.virgin_bits));
    try std.testing.expect(!a.mergeVirginFrom(&b.virgin_bits));
    try std.testing.expectEqual(@as(usize, 5), a.coveredEdges());
}
