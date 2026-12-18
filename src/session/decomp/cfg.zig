//! Per-function static control-flow graph representation (RA8EMU-1353).
const std = @import("std");

const block = @import("ra8_chip").core.cpu.decode.block;
const decode = @import("ra8_chip").core.cpu.decode;
const Instr = @import("ra8_chip").core.cpu.instr.Instr;
const test_decomp = @import("decomp.zig");

pub const BlockId = u32;

/// Recorded computed or indirect edge whose static destination requires later analysis.
pub const UnresolvedEdge = struct {
    from_block: BlockId,
    at_address: u32,
    reason: block.flow.UnresolvedReason,
};

/// Classification of an outgoing CFG edge from a basic block.
pub const EdgeKind = enum {
    fallthrough,
    branch_taken,
    branch_not_taken,
    call,
    tail_call,
    indirect_call,
    indirect_jump,
    svc,
};

/// Static edge leaving a basic block (either intra-procedural via `target_block` or external/unresolved).
pub const Edge = struct {
    kind: EdgeKind,
    target_block: ?BlockId = null,
    target_address: ?u32 = null,
    target_name: ?[]const u8 = null,
    unresolved: ?block.flow.UnresolvedReason = null,
};

/// Decoded instruction paired with its decoded metadata inside a basic block.
pub const Insn = struct {
    instr: Instr,
    hit: decode.Hit,
};

/// Non-overlapping basic block owned by a reconstructed function `Cfg`.
pub const BasicBlock = struct {
    id: BlockId,
    start: u32,
    end: u32,
    summary: block.flow.EdgeSummary,
    insns: []const Insn,
    succs: []const Edge,
    preds: []const BlockId,
};

/// Arena-backed static control-flow graph for one function entry.
pub const Cfg = struct {
    arena: std.heap.ArenaAllocator,
    entry: u32,
    extent_size: u32,
    name: ?[]const u8,
    blocks: []const BasicBlock,
    unresolved: []const UnresolvedEdge,
    truncated: bool = false,

    pub fn deinit(self: *Cfg) void {
        self.arena.deinit();
    }

    pub fn blockById(self: *const Cfg, id: BlockId) ?*const BasicBlock {
        if (id >= self.blocks.len) return null;
        return &self.blocks[id];
    }

    /// Binary-search for a block whose entry equals normalized `address`.
    pub fn blockAt(self: *const Cfg, address: u32) ?BlockId {
        const norm = address & ~@as(u32, 1);
        var low: usize = 0;
        var high: usize = self.blocks.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.blocks[mid].start < norm) {
                low = mid + 1;
            } else if (self.blocks[mid].start > norm) {
                high = mid;
            } else {
                return @intCast(mid);
            }
        }
        return null;
    }

    /// Find the basic block whose byte span `[start, end)` covers normalized `address`.
    pub fn blockContaining(self: *const Cfg, address: u32) ?BlockId {
        const norm = address & ~@as(u32, 1);
        var low: usize = 0;
        var high: usize = self.blocks.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.blocks[mid].start <= norm) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        if (low == 0) return null;
        const candidate = &self.blocks[low - 1];
        if (norm >= candidate.start and norm < candidate.end) return candidate.id;
        return null;
    }

    pub fn instructionCount(self: *const Cfg) usize {
        var total: usize = 0;
        for (self.blocks) |blk| {
            total += blk.insns.len;
        }
        return total;
    }
};

const decomp = test_decomp;

test "Cfg queries blockAt, blockContaining, blockById, and deinit cleanly" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    const aa = arena.allocator();

    const blocks = try aa.alloc(decomp.cfg.BasicBlock, 2);
    blocks[0] = .{
        .id = 0,
        .start = 0x1000,
        .end = 0x1008,
        .summary = .{ .kind = .fallthrough, .fallthrough = 0x1008 },
        .insns = &.{},
        .succs = &.{},
        .preds = &.{},
    };
    blocks[1] = .{
        .id = 1,
        .start = 0x1008,
        .end = 0x1010,
        .summary = .{ .kind = .ret },
        .insns = &.{},
        .succs = &.{},
        .preds = &.{0},
    };

    var cfg: decomp.cfg.Cfg = .{
        .arena = arena,
        .entry = 0x1000,
        .extent_size = 0x10,
        .name = try aa.dupe(u8, "sample_fn"),
        .blocks = blocks,
        .unresolved = &.{},
    };
    defer cfg.deinit();

    try std.testing.expectEqual(@as(?decomp.cfg.BlockId, 0), cfg.blockAt(0x1001));
    try std.testing.expectEqual(@as(?decomp.cfg.BlockId, 1), cfg.blockAt(0x1008));
    try std.testing.expectEqual(@as(?decomp.cfg.BlockId, null), cfg.blockAt(0x1004));
    try std.testing.expectEqual(@as(?decomp.cfg.BlockId, 0), cfg.blockContaining(0x1004));
    try std.testing.expectEqual(@as(?decomp.cfg.BlockId, 1), cfg.blockContaining(0x100A));
    try std.testing.expectEqual(@as(?decomp.cfg.BlockId, null), cfg.blockContaining(0x1010));
    try std.testing.expect(cfg.blockById(1) != null);
    try std.testing.expect(cfg.blockById(99) == null);
    try std.testing.expectEqual(@as(usize, 0), cfg.instructionCount());
}
