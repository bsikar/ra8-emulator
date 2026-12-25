//! Bounded basic-block and conditional-branch structural coverage recorder.
//!
//! Tracks PC execution counts and conditional branch taken/not-taken edges
//! in fixed-capacity open-addressing tables with zero heap allocation and
//! zero overhead when disabled (`enabled == false`).
const std = @import("std");

const block_capacity: usize = 4096;
const branch_capacity: usize = 2048;

/// One basic-block PC execution count entry returned in a snapshot.
pub const BlockHit = struct {
    pc: u32,
    count: u64,
};

/// One conditional branch edge count entry returned in a snapshot.
pub const BranchHit = struct {
    pc: u32,
    taken: u64,
    not_taken: u64,
};

/// Immutable coverage snapshot copied into caller-owned buffers.
pub const Snapshot = struct {
    enabled: bool,
    blocks_recorded: usize,
    branches_recorded: usize,
    block_overflows: u64,
    branch_overflows: u64,
    total_block_hits: u64,
    total_branch_taken: u64,
    total_branch_not_taken: u64,
    blocks: []const BlockHit,
    branches: []const BranchHit,
};

const BlockSlot = struct {
    pc: u32 = 0,
    count: u64 = 0,
    occupied: bool = false,
};

const BranchSlot = struct {
    pc: u32 = 0,
    taken: u64 = 0,
    not_taken: u64 = 0,
    occupied: bool = false,
};

/// Fixed-capacity structural coverage recorder (4096 basic blocks, 2048 branches).
pub const Recorder = struct {
    pub const block_cap: usize = block_capacity;
    pub const branch_cap: usize = branch_capacity;

    enabled: bool = false,
    block_limit: usize = block_capacity,
    branch_limit: usize = branch_capacity,
    blocks: [block_capacity]BlockSlot = @splat(.{}),
    branches: [branch_capacity]BranchSlot = @splat(.{}),
    blocks_used: usize = 0,
    branches_used: usize = 0,
    block_overflows: u64 = 0,
    branch_overflows: u64 = 0,
    total_block_hits: u64 = 0,
    total_branch_taken: u64 = 0,
    total_branch_not_taken: u64 = 0,

    pub fn enable(self: *Recorder) void {
        self.enabled = true;
    }

    pub fn disable(self: *Recorder) void {
        self.enabled = false;
    }

    /// Clear all recorded blocks, branches, and overflow counters, preserving `enabled`.
    pub fn reset(self: *Recorder) void {
        const was_enabled = self.enabled;
        const b_lim = self.block_limit;
        const br_lim = self.branch_limit;
        self.* = .{
            .enabled = was_enabled,
            .block_limit = b_lim,
            .branch_limit = br_lim,
        };
    }

    /// Record one execution of basic-block / instruction address `pc`. Zero overhead when disabled.
    pub inline fn recordBlock(self: *Recorder, pc: u32) void {
        if (!self.enabled) return;
        self.recordBlockSlow(pc);
    }

    /// Record one conditional branch outcome at `pc`. Zero overhead when disabled.
    pub inline fn recordBranch(self: *Recorder, pc: u32, taken: bool) void {
        if (!self.enabled) return;
        self.recordBranchSlow(pc, taken);
    }

    /// Record a retired PC and classify the previous conditional branch edge.
    pub fn recordRetiredPc(
        self: *Recorder,
        pc: u32,
        prev_pc: ?u32,
        prev_width: u8,
        prev_is_cond_branch: bool,
    ) void {
        if (!self.enabled) return;
        const norm = normalizePc(pc);
        if (prev_is_cond_branch) {
            if (prev_pc) |branch_pc| {
                const fallthrough = normalizePc(branch_pc) +% prev_width;
                self.recordBranchSlow(branch_pc, norm != fallthrough);
            }
        }
        self.recordBlockSlow(norm);
    }

    /// Return execution count for `pc`, or 0 if not recorded.
    pub fn blockCount(self: *const Recorder, pc: u32) u64 {
        const idx = self.findBlockSlot(normalizePc(pc)) orelse return 0;
        return self.blocks[idx].count;
    }

    /// Return branch edge counts for `pc`, or null if not recorded.
    pub fn branchCounts(self: *const Recorder, pc: u32) ?BranchHit {
        const idx = self.findBranchSlot(normalizePc(pc)) orelse return null;
        const slot = self.branches[idx];
        return .{ .pc = slot.pc, .taken = slot.taken, .not_taken = slot.not_taken };
    }

    /// Copy all recorded entries sorted by ascending PC into caller buffers.
    pub fn snapshot(self: *const Recorder, block_buf: []BlockHit, branch_buf: []BranchHit) Snapshot {
        return .{
            .enabled = self.enabled,
            .blocks_recorded = self.blocks_used,
            .branches_recorded = self.branches_used,
            .block_overflows = self.block_overflows,
            .branch_overflows = self.branch_overflows,
            .total_block_hits = self.total_block_hits,
            .total_branch_taken = self.total_branch_taken,
            .total_branch_not_taken = self.total_branch_not_taken,
            .blocks = self.collectBlocks(block_buf),
            .branches = self.collectBranches(branch_buf),
        };
    }

    fn recordBlockSlow(self: *Recorder, raw_pc: u32) void {
        const pc = normalizePc(raw_pc);
        self.total_block_hits +|= 1;
        const mask = block_capacity - 1;
        var idx: usize = hashPc(pc) & mask;
        var probes: usize = 0;
        while (probes < block_capacity) : (probes += 1) {
            const slot = &self.blocks[idx];
            if (!slot.occupied) {
                if (self.blocks_used >= @min(self.block_limit, block_capacity)) {
                    self.block_overflows +|= 1;
                    return;
                }
                slot.* = .{ .pc = pc, .count = 1, .occupied = true };
                self.blocks_used += 1;
                return;
            }
            if (slot.pc == pc) {
                slot.count +|= 1;
                return;
            }
            idx = (idx + 1) & mask;
        }
        self.block_overflows +|= 1;
    }

    fn recordBranchSlow(self: *Recorder, raw_pc: u32, taken: bool) void {
        const pc = normalizePc(raw_pc);
        if (taken) {
            self.total_branch_taken +|= 1;
        } else {
            self.total_branch_not_taken +|= 1;
        }
        const mask = branch_capacity - 1;
        var idx: usize = hashPc(pc) & mask;
        var probes: usize = 0;
        while (probes < branch_capacity) : (probes += 1) {
            const slot = &self.branches[idx];
            if (!slot.occupied) {
                if (self.branches_used >= @min(self.branch_limit, branch_capacity)) {
                    self.branch_overflows +|= 1;
                    return;
                }
                slot.* = .{
                    .pc = pc,
                    .taken = if (taken) 1 else 0,
                    .not_taken = if (taken) 0 else 1,
                    .occupied = true,
                };
                self.branches_used += 1;
                return;
            }
            if (slot.pc == pc) {
                incrementBranchSlot(slot, taken);
                return;
            }
            idx = (idx + 1) & mask;
        }
        self.branch_overflows +|= 1;
    }

    fn findBlockSlot(self: *const Recorder, pc: u32) ?usize {
        const mask = block_capacity - 1;
        var idx: usize = hashPc(pc) & mask;
        var probes: usize = 0;
        while (probes < block_capacity) : (probes += 1) {
            const slot = self.blocks[idx];
            if (!slot.occupied) return null;
            if (slot.pc == pc) return idx;
            idx = (idx + 1) & mask;
        }
        return null;
    }

    fn findBranchSlot(self: *const Recorder, pc: u32) ?usize {
        const mask = branch_capacity - 1;
        var idx: usize = hashPc(pc) & mask;
        var probes: usize = 0;
        while (probes < branch_capacity) : (probes += 1) {
            const slot = self.branches[idx];
            if (!slot.occupied) return null;
            if (slot.pc == pc) return idx;
            idx = (idx + 1) & mask;
        }
        return null;
    }

    fn collectBlocks(self: *const Recorder, buf: []BlockHit) []const BlockHit {
        var count: usize = 0;
        for (self.blocks) |slot| {
            if (!slot.occupied) continue;
            if (count >= buf.len) break;
            buf[count] = .{ .pc = slot.pc, .count = slot.count };
            count += 1;
        }
        std.mem.sort(BlockHit, buf[0..count], {}, blockLessThan);
        return buf[0..count];
    }

    fn collectBranches(self: *const Recorder, buf: []BranchHit) []const BranchHit {
        var count: usize = 0;
        for (self.branches) |slot| {
            if (!slot.occupied) continue;
            if (count >= buf.len) break;
            buf[count] = .{ .pc = slot.pc, .taken = slot.taken, .not_taken = slot.not_taken };
            count += 1;
        }
        std.mem.sort(BranchHit, buf[0..count], {}, branchLessThan);
        return buf[0..count];
    }
};

fn incrementBranchSlot(slot: *BranchSlot, taken: bool) void {
    if (taken) {
        slot.taken +|= 1;
    } else {
        slot.not_taken +|= 1;
    }
}

fn normalizePc(pc: u32) u32 {
    return pc & ~@as(u32, 1);
}

fn hashPc(pc: u32) usize {
    var x: u32 = pc >> 1;
    x ^= x >> 16;
    x *%= 0x45d9f3b;
    x ^= x >> 16;
    return @intCast(x);
}

fn blockLessThan(_: void, lhs: BlockHit, rhs: BlockHit) bool {
    return lhs.pc < rhs.pc;
}

fn branchLessThan(_: void, lhs: BranchHit, rhs: BranchHit) bool {
    return lhs.pc < rhs.pc;
}

test "disabled recorder has zero side effects" {
    var rec: Recorder = .{};
    rec.recordBlock(0x0200_0010);
    rec.recordBranch(0x0200_0014, true);
    rec.recordBranch(0x0200_0014, false);
    try std.testing.expectEqual(@as(u64, 0), rec.blockCount(0x0200_0010));
    try std.testing.expectEqual(@as(?BranchHit, null), rec.branchCounts(0x0200_0014));
    try std.testing.expectEqual(@as(usize, 0), rec.blocks_used);
    try std.testing.expectEqual(@as(usize, 0), rec.branches_used);
}

test "records basic-block counts and normalizes Thumb bit" {
    var rec: Recorder = .{};
    rec.enable();
    rec.recordBlock(0x0200_0100);
    rec.recordBlock(0x0200_0101);
    rec.recordBlock(0x0200_0104);
    try std.testing.expectEqual(@as(u64, 2), rec.blockCount(0x0200_0100));
    try std.testing.expectEqual(@as(u64, 1), rec.blockCount(0x0200_0104));
    try std.testing.expectEqual(@as(usize, 2), rec.blocks_used);
    try std.testing.expectEqual(@as(u64, 3), rec.total_block_hits);
}

test "records conditional branch taken and not-taken edges" {
    var rec: Recorder = .{};
    rec.enable();
    rec.recordBranch(0x0200_0200, true);
    rec.recordBranch(0x0200_0201, true);
    rec.recordBranch(0x0200_0200, false);
    const hit = rec.branchCounts(0x0200_0200) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x0200_0200), hit.pc);
    try std.testing.expectEqual(@as(u64, 2), hit.taken);
    try std.testing.expectEqual(@as(u64, 1), hit.not_taken);
}

test "recordRetiredPc classifies fallthrough vs taken conditional branch" {
    var rec: Recorder = .{};
    rec.enable();
    rec.recordRetiredPc(0x0200_0302, 0x0200_0300, 2, true);
    rec.recordRetiredPc(0x0200_0320, 0x0200_0300, 2, true);
    const branch = rec.branchCounts(0x0200_0300) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), branch.not_taken);
    try std.testing.expectEqual(@as(u64, 1), branch.taken);
    try std.testing.expectEqual(@as(u64, 1), rec.blockCount(0x0200_0302));
    try std.testing.expectEqual(@as(u64, 1), rec.blockCount(0x0200_0320));
}

test "snapshot sorts entries deterministically and reset preserves enabled" {
    var rec: Recorder = .{};
    rec.enable();
    rec.recordBlock(0x0200_0040);
    rec.recordBlock(0x0200_0010);
    rec.recordBranch(0x0200_0050, false);
    rec.recordBranch(0x0200_0020, true);

    var b_buf: [8]BlockHit = undefined;
    var br_buf: [8]BranchHit = undefined;
    const snap = rec.snapshot(&b_buf, &br_buf);
    try std.testing.expect(snap.enabled);
    try std.testing.expectEqual(@as(usize, 2), snap.blocks.len);
    try std.testing.expectEqual(@as(u32, 0x0200_0010), snap.blocks[0].pc);
    try std.testing.expectEqual(@as(u32, 0x0200_0040), snap.blocks[1].pc);
    try std.testing.expectEqual(@as(usize, 2), snap.branches.len);
    try std.testing.expectEqual(@as(u32, 0x0200_0020), snap.branches[0].pc);
    try std.testing.expectEqual(@as(u32, 0x0200_0050), snap.branches[1].pc);

    rec.reset();
    try std.testing.expect(rec.enabled);
    try std.testing.expectEqual(@as(usize, 0), rec.blocks_used);
    try std.testing.expectEqual(@as(usize, 0), rec.branches_used);
    try std.testing.expectEqual(@as(u64, 0), rec.total_block_hits);
}

test "bounded recorder tracks overflows cleanly when limit reached" {
    var rec: Recorder = .{ .block_limit = 4, .branch_limit = 4 };
    rec.enable();
    var i: u32 = 0;
    while (i < 6) : (i += 1) {
        rec.recordBlock(0x0200_0000 + i * 4);
        rec.recordBranch(0x0200_1000 + i * 4, (i & 1) == 0);
    }
    try std.testing.expectEqual(@as(usize, 4), rec.blocks_used);
    try std.testing.expectEqual(@as(usize, 4), rec.branches_used);
    try std.testing.expectEqual(@as(u64, 2), rec.block_overflows);
    try std.testing.expectEqual(@as(u64, 2), rec.branch_overflows);
}

test "coverage recorder clamps oversized block_limit and branch_limit to table capacity" {
    const rec = try std.testing.allocator.create(Recorder);
    defer std.testing.allocator.destroy(rec);
    rec.* = .{
        .enabled = true,
        .block_limit = Recorder.block_cap + 8,
        .branch_limit = Recorder.branch_cap + 8,
    };
    for (0..Recorder.block_cap + 3) |i| {
        rec.recordBlock(@intCast(i * 2));
    }
    for (0..Recorder.branch_cap + 2) |i| {
        rec.recordBranch(@intCast(i * 2), (i & 1) == 0);
    }
    try std.testing.expectEqual(Recorder.block_cap, rec.blocks_used);
    try std.testing.expectEqual(@as(u64, 3), rec.block_overflows);
    try std.testing.expectEqual(Recorder.branch_cap, rec.branches_used);
    try std.testing.expectEqual(@as(u64, 2), rec.branch_overflows);
}
