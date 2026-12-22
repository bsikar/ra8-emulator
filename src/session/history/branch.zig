//! The history branch graph: branch hierarchy, line ownership, canonical
//! position resolution, and line-aware position ordering.
//!
//! A line is a leaf branch plus its ancestors' prefixes back to root 0.
//! A branch's own segment starts at its fork_at; ancestors' prefixes before
//! that belong to the ancestors. Position.branch names the branch whose own
//! segment owns the point. On a line, canonicalize maps a point to its owning
//! ancestor. Two positions compare by (r, phase, o, gap) only when both lie
//! on one line; otherwise error.OtherLine.
const std = @import("std");

const history_position = @import("position.zig");
const history_record = @import("record.zig");
const ra8_chip = @import("ra8_chip");

pub const Position = history_position.Position;
pub const ForkReason = history_record.ForkReason;
pub const BranchId = u32;
pub const root_branch_id: BranchId = 0;

pub const Error = error{
    OtherLine,
    NoSuchBranch,
    BranchActive,
    BranchPinned,
    BranchKept,
    RootBranchProtected,
    BranchAlreadyExists,
    InvalidForkPosition,
    OutOfMemory,
};

pub const BranchNode = struct {
    id: BranchId,
    parent: BranchId,
    fork_at: Position,
    reason: ForkReason,
    created_ns: u64 = 0,
    recorded_end: Position,
    pins: u16 = 0,
    is_live: bool = false,
    kept: bool = false,
    pruned_tail: bool = false,
};

pub const BranchGraph = struct {
    allocator: std.mem.Allocator,
    nodes: std.AutoHashMap(BranchId, BranchNode),
    active_branch: BranchId = root_branch_id,
    next_branch_id: BranchId = 1,

    /// Initializes a new branch graph containing the default base line root branch 0.
    pub fn init(allocator: std.mem.Allocator) !BranchGraph {
        var graph = BranchGraph{
            .allocator = allocator,
            .nodes = std.AutoHashMap(BranchId, BranchNode).init(allocator),
        };
        const root_pos = Position{
            .branch = root_branch_id,
            .r = 0,
            .phase = .cpu0,
            .o = 0,
            .gap = .retired,
        };
        try graph.nodes.put(root_branch_id, .{
            .id = root_branch_id,
            .parent = root_branch_id,
            .fork_at = root_pos,
            .reason = .base,
            .created_ns = 0,
            .recorded_end = root_pos,
            .is_live = true,
        });
        return graph;
    }

    /// Releases all resources allocated by the branch graph.
    pub fn deinit(self: *BranchGraph) void {
        self.nodes.deinit();
    }

    /// Looks up a branch node by its identifier.
    pub fn get(self: *const BranchGraph, id: BranchId) ?BranchNode {
        return self.nodes.get(id);
    }

    /// Refuses a graph a reader could not walk: a node whose parent is
    /// missing, ancestry that never reaches the root, an active branch
    /// that does not exist, or a next id some node already holds.
    pub fn validate(self: *const BranchGraph) Error!void {
        const root = self.nodes.get(root_branch_id) orelse return Error.NoSuchBranch;
        if (root.parent != root_branch_id) return Error.InvalidForkPosition;
        if (!self.nodes.contains(self.active_branch)) return Error.NoSuchBranch;
        var it = self.nodes.valueIterator();
        while (it.next()) |node| {
            if (node.id >= self.next_branch_id) return Error.BranchAlreadyExists;
            var curr = node.id;
            var hops: usize = 0;
            while (curr != root_branch_id) : (hops += 1) {
                if (hops > self.nodes.count()) return Error.InvalidForkPosition;
                curr = (self.nodes.get(curr) orelse return Error.NoSuchBranch).parent;
            }
        }
    }

    /// Makes `id` the active branch: its node is the one live node.
    pub fn setActive(self: *BranchGraph, id: BranchId) void {
        self.active_branch = id;
        var it = self.nodes.valueIterator();
        while (it.next()) |node| {
            node.is_live = (node.id == id);
        }
    }

    /// Inserts or updates an existing branch node, adjusting next_branch_id accordingly.
    pub fn insertNode(self: *BranchGraph, node: BranchNode) !void {
        try self.nodes.put(node.id, node);
        if (node.id >= self.next_branch_id) {
            self.next_branch_id = node.id + 1;
        }
    }

    /// Allocates and appends a new child branch forked from parent_id at fork_at.
    pub fn addBranch(
        self: *BranchGraph,
        parent_id: BranchId,
        fork_at: Position,
        reason: ForkReason,
        created_ns: u64,
    ) !BranchId {
        const parent_node = self.nodes.get(parent_id) orelse return Error.NoSuchBranch;
        if (parent_id != root_branch_id) {
            if (scalarOrder(fork_at, parent_node.fork_at) == .lt) {
                return Error.InvalidForkPosition;
            }
        }
        const id = self.next_branch_id;
        self.next_branch_id += 1;
        var end_pos = fork_at;
        end_pos.branch = id;
        var fork_pos = fork_at;
        fork_pos.branch = id;
        const node: BranchNode = .{
            .id = id,
            .parent = parent_id,
            .fork_at = fork_pos,
            .reason = reason,
            .created_ns = created_ns,
            .recorded_end = end_pos,
            .is_live = false,
        };
        try self.nodes.put(id, node);
        return id;
    }

    /// Returns true if ancestor is equal to desc or an ancestor along desc's lineage.
    pub fn isAncestorOrSelf(self: *const BranchGraph, ancestor: BranchId, desc: BranchId) bool {
        if (ancestor == desc) return true;
        var curr = desc;
        while (curr != root_branch_id) {
            const node = self.nodes.get(curr) orelse return false;
            curr = node.parent;
            if (curr == ancestor) return true;
        }
        return ancestor == root_branch_id;
    }

    /// Finds the immediate child of ancestor on the path leading to desc.
    pub fn childLeadingTo(self: *const BranchGraph, ancestor: BranchId, desc: BranchId) ?BranchId {
        if (ancestor == desc) return null;
        var prev = desc;
        var curr = desc;
        while (curr != root_branch_id) {
            const node = self.nodes.get(curr) orelse return null;
            if (node.parent == ancestor) return prev;
            prev = node.parent;
            curr = node.parent;
        }
        return null;
    }

    /// Maps a position to its owning segment ancestor along the line ending at line_leaf.
    pub fn canonicalize(self: *const BranchGraph, line_leaf: BranchId, p: Position) Error!Position {
        if (!self.nodes.contains(line_leaf)) return Error.NoSuchBranch;
        try self.validateOnLine(line_leaf, p);
        var curr = line_leaf;
        var hops: usize = 0;
        while (curr != root_branch_id) : (hops += 1) {
            if (hops > self.nodes.count()) return Error.NoSuchBranch;
            const node = self.nodes.get(curr) orelse return Error.NoSuchBranch;
            if (scalarOrder(p, node.fork_at) != .lt) {
                return .{
                    .branch = curr,
                    .r = p.r,
                    .phase = p.phase,
                    .o = p.o,
                    .gap = p.gap,
                };
            }
            curr = node.parent;
        }
        return .{
            .branch = root_branch_id,
            .r = p.r,
            .phase = p.phase,
            .o = p.o,
            .gap = p.gap,
        };
    }

    fn validateOnLine(self: *const BranchGraph, line_leaf: BranchId, p: Position) Error!void {
        if (p.branch == line_leaf) return;
        if (p.branch != root_branch_id and !self.isAncestorOrSelf(p.branch, line_leaf)) {
            return Error.OtherLine;
        }
        const child_id = self.childLeadingTo(p.branch, line_leaf) orelse return;
        const child_node = self.nodes.get(child_id) orelse return Error.NoSuchBranch;
        if (scalarOrder(p, child_node.fork_at) != .lt) return Error.OtherLine;
    }

    /// Orders two positions along the execution line identified by line_leaf.
    pub fn compareOnLine(
        self: *const BranchGraph,
        line_leaf: BranchId,
        a: Position,
        b: Position,
    ) Error!std.math.Order {
        const ca = try self.canonicalize(line_leaf, a);
        const cb = try self.canonicalize(line_leaf, b);
        return scalarOrder(ca, cb);
    }

    /// Compares two positions, resolving line ancestry and refusing cross-line points.
    pub fn compare(self: *const BranchGraph, a: Position, b: Position) Error!std.math.Order {
        if (a.branch == b.branch) {
            if (a.branch == root_branch_id) return scalarOrder(a, b);
            const node = self.nodes.get(a.branch) orelse return Error.NoSuchBranch;
            if (scalarOrder(a, node.fork_at) == .lt or scalarOrder(b, node.fork_at) == .lt) {
                return self.compareOnLine(a.branch, a, b);
            }
            return scalarOrder(a, b);
        }
        if (self.isAncestorOrSelf(a.branch, b.branch)) {
            return self.compareOnLine(b.branch, a, b);
        }
        if (self.isAncestorOrSelf(b.branch, a.branch)) {
            return self.compareOnLine(a.branch, a, b);
        }
        return Error.OtherLine;
    }
};

/// Orders two positions lexicographically by (r, phase, o, gap), ignoring branch.
pub fn scalarOrder(a: Position, b: Position) std.math.Order {
    inline for (.{ "r", "phase", "o", "gap" }) |field_name| {
        const left = @field(a, field_name);
        const right = @field(b, field_name);
        const result = if (@typeInfo(@TypeOf(left)) == .@"enum")
            std.math.order(@backingInt(left), @backingInt(right))
        else
            std.math.order(left, right);
        if (result != .eq) return result;
    }
    return .eq;
}

const test_self = @This();

const branch_mod = test_self;
const scheduler = ra8_chip.core.scheduler;

const test_Position = scheduler.Position;
const test_BranchGraph = branch_mod.BranchGraph;

fn makePos(branch: u32, r: u64, o: u32) test_Position {
    return .{
        .branch = branch,
        .r = r,
        .phase = .cpu0,
        .o = o,
        .gap = .retired,
    };
}

test "branch graph initial state has root branch" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    const root = graph.get(0).?;
    try std.testing.expectEqual(@as(u32, 0), root.id);
    try std.testing.expectEqual(@as(u32, 0), root.parent);
    try std.testing.expectEqual(true, root.is_live);
    try std.testing.expectEqual(@as(u32, 1), graph.next_branch_id);
}

test "canonical position mapping on line and fork boundary" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Branch 1 forks from 0 at r=50
    const fork1 = makePos(0, 50, 0);
    const b1 = try graph.addBranch(0, fork1, .writes, 1000);
    try std.testing.expectEqual(@as(u32, 1), b1);

    // Branch 2 forks from 1 at r=80
    const fork2 = makePos(1, 80, 0);
    const b2 = try graph.addBranch(b1, fork2, .taps, 2000);
    try std.testing.expectEqual(@as(u32, 2), b2);

    // Points on Line 2:
    // r=30 (< 50) maps to root 0
    const p30 = try graph.canonicalize(b2, makePos(b2, 30, 0));
    try std.testing.expectEqual(@as(u32, 0), p30.branch);
    try std.testing.expectEqual(@as(u64, 30), p30.r);

    // Exact fork position boundary: r=50 belongs to child branch 1
    const p50 = try graph.canonicalize(b2, makePos(b2, 50, 0));
    try std.testing.expectEqual(@as(u32, 1), p50.branch);
    try std.testing.expectEqual(@as(u64, 50), p50.r);

    // r=70 (between 50 and 80) belongs to branch 1
    const p70 = try graph.canonicalize(b2, makePos(b2, 70, 0));
    try std.testing.expectEqual(@as(u32, 1), p70.branch);
    try std.testing.expectEqual(@as(u64, 70), p70.r);

    // Exact fork position boundary: r=80 belongs to child branch 2
    const p80 = try graph.canonicalize(b2, makePos(b2, 80, 0));
    try std.testing.expectEqual(@as(u32, 2), p80.branch);
    try std.testing.expectEqual(@as(u64, 80), p80.r);

    // r=90 belongs to branch 2
    const p90 = try graph.canonicalize(b2, makePos(b2, 90, 0));
    try std.testing.expectEqual(@as(u32, 2), p90.branch);
    try std.testing.expectEqual(@as(u64, 90), p90.r);
}

test "canonicalize refuses points outside line prefix" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    const fork1 = makePos(0, 50, 0);
    const b1 = try graph.addBranch(0, fork1, .writes, 1000);

    // A point claiming branch 0 with r=60 is after fork1, so not on line 1
    const p_invalid = makePos(0, 60, 0);
    try std.testing.expectError(error.OtherLine, graph.canonicalize(b1, p_invalid));

    // A point claiming non-existent or unrelated branch
    const p_unrelated = makePos(99, 30, 0);
    try std.testing.expectError(error.OtherLine, graph.canonicalize(b1, p_unrelated));
}

test "positions compare along line in both directions" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    const fork1 = makePos(0, 50, 0);
    const b1 = try graph.addBranch(0, fork1, .writes, 1000);

    const p_anc = makePos(0, 30, 0);
    const p_desc = makePos(b1, 60, 0);

    // Forward direction: ancestor < descendant
    try std.testing.expectEqual(std.math.Order.lt, try graph.compare(p_anc, p_desc));
    // Reverse direction: descendant > ancestor
    try std.testing.expectEqual(std.math.Order.gt, try graph.compare(p_desc, p_anc));

    // Ancestor point past fork is OtherLine in both directions
    const p_anc_late = makePos(0, 70, 0);
    try std.testing.expectError(error.OtherLine, graph.compare(p_anc_late, p_desc));
    try std.testing.expectError(error.OtherLine, graph.compare(p_desc, p_anc_late));
}

test "fork boundary comparison between parent and child" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    const fork1 = makePos(0, 50, 0);
    const b1 = try graph.addBranch(0, fork1, .writes, 1000);

    // Point on parent strictly before fork compares validly with child
    const p_before = makePos(0, 49, 10);
    const p_at_child = makePos(b1, 50, 0);
    try std.testing.expectEqual(std.math.Order.lt, try graph.compare(p_before, p_at_child));
    try std.testing.expectEqual(std.math.Order.gt, try graph.compare(p_at_child, p_before));

    // Point on parent at exact fork position: belongs to parent's alternate continuation,
    // so it does NOT lie within child's prefix -> OtherLine
    const p_at_parent = makePos(0, 50, 0);
    try std.testing.expectError(error.OtherLine, graph.compare(p_at_parent, p_at_child));
    try std.testing.expectError(error.OtherLine, graph.compare(p_at_child, p_at_parent));
}

test "siblings and cousins produce OtherLine" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Sibling branches 1 and 2 both fork from 0
    const b1 = try graph.addBranch(0, makePos(0, 50, 0), .writes, 1000);
    const b2 = try graph.addBranch(0, makePos(0, 60, 0), .taps, 2000);

    // Cousin branches 3 (child of 1) and 4 (child of 2)
    const b3 = try graph.addBranch(b1, makePos(b1, 70, 0), .buttons, 3000);
    const b4 = try graph.addBranch(b2, makePos(b2, 75, 0), .keystrokes, 4000);

    // Siblings comparison -> OtherLine in both directions
    const p_b1 = makePos(b1, 55, 0);
    const p_b2 = makePos(b2, 65, 0);
    try std.testing.expectError(error.OtherLine, graph.compare(p_b1, p_b2));
    try std.testing.expectError(error.OtherLine, graph.compare(p_b2, p_b1));

    // Cousins comparison -> OtherLine in both directions
    const p_b3 = makePos(b3, 72, 0);
    const p_b4 = makePos(b4, 78, 0);
    try std.testing.expectError(error.OtherLine, graph.compare(p_b3, p_b4));
    try std.testing.expectError(error.OtherLine, graph.compare(p_b4, p_b3));
}

test "addBranch validates fork position against parent fork position" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Branch 1 forks from 0 at r=50
    const b1 = try graph.addBranch(0, makePos(0, 50, 0), .writes, 1000);

    // Attempting to fork a child from Branch 1 at r=20 (< 50) is refused with InvalidForkPosition
    try std.testing.expectError(error.InvalidForkPosition, graph.addBranch(b1, makePos(b1, 20, 0), .taps, 2000));

    // Valid fork at r=60 (>= 50) succeeds
    const b2 = try graph.addBranch(b1, makePos(b1, 60, 0), .taps, 2000);
    try std.testing.expectEqual(b1, graph.get(b2).?.parent);
}

test "making a branch active moves the live flag with it" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();
    const b1 = try graph.addBranch(0, makePos(0, 50, 0), .writes, 1);
    try std.testing.expect(graph.get(0).?.is_live);

    graph.setActive(b1);
    try std.testing.expect(!graph.get(0).?.is_live);
    try std.testing.expect(graph.get(b1).?.is_live);
    try std.testing.expectEqual(b1, graph.active_branch);
}

test "a node whose parent is missing is an error to canonicalize through, not a crash" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();
    try graph.insertNode(
        .{ .id = 3, .parent = 8, .fork_at = makePos(8, 10, 0), .reason = .writes, .recorded_end = makePos(3, 20, 0) },
    );
    try std.testing.expectError(error.NoSuchBranch, graph.canonicalize(3, makePos(3, 5, 0)));
    try std.testing.expectError(error.NoSuchBranch, graph.validate());
}
