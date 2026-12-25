//! The branches.bin wire codec: serialization, deserialization, and CRC-32C
//! verification for the persistent branch graph metadata.
//!
//! Binary wire format:
//!   Header (32 bytes):
//!     magic: [8]u8 = "RA8BRAN1"
//!     version: u32 = 1
//!     branch_count: u32
//!     active_branch: u32
//!     next_branch_id: u32
//!     reserved: [8]u8 = 0
//!   Records (branch_count * 56 bytes):
//!     id: u32
//!     parent: u32
//!     reason: u8
//!     flags: u8 (bit 0 = is_live, bit 1 = kept, bit 2 = pruned_tail)
//!     pins: u16
//!     created_ns: u64
//!     fork_at: Position (18 bytes)
//!     recorded_end: Position (18 bytes)
//!   Trailer (8 bytes):
//!     crc32c: u32 (over header and all records)
//!     end_magic: [4]u8 = "EDBR"
const std = @import("std");

const branch_mod = @import("branch.zig");
const history_format = @import("format.zig");
const history_position = @import("position.zig");
const history_record = @import("record.zig");
const ra8_chip = @import("ra8_chip");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const header_magic = "RA8BRAN1";
const trailer_magic = "EDBR";
pub const version: u32 = 1;

pub const header_len: usize = 32;
const record_len: usize = 56;
const trailer_len: usize = 8;

pub const Error = error{
    Truncated,
    BadMagic,
    BadVersion,
    BadLength,
    BadCrc,
    BadValue,
    OutOfMemory,
};

pub fn encodedSize(branch_count: usize) usize {
    return header_len + branch_count * record_len + trailer_len;
}

fn writePositionBytes(buf: *[18]u8, pos: history_position.Position) void {
    std.mem.writeInt(u32, buf[0..4], pos.branch, .little);
    std.mem.writeInt(u64, buf[4..12], pos.r, .little);
    buf[12] = @backingInt(pos.phase);
    std.mem.writeInt(u32, buf[13..17], pos.o, .little);
    buf[17] = @backingInt(pos.gap);
}

pub fn encode(graph: *const branch_mod.BranchGraph, writer: anytype) !void {
    const count: u32 = @intCast(graph.nodes.count());
    var crc = Crc32c.init();

    var header_buf: [header_len]u8 = undefined;
    @memcpy(header_buf[0..8], header_magic);
    std.mem.writeInt(u32, header_buf[8..12], version, .little);
    std.mem.writeInt(u32, header_buf[12..16], count, .little);
    std.mem.writeInt(u32, header_buf[16..20], graph.active_branch, .little);
    std.mem.writeInt(u32, header_buf[20..24], graph.next_branch_id, .little);
    @memset(header_buf[24..32], 0);

    try writer.writeAll(&header_buf);
    crc.update(&header_buf);

    var it = graph.nodes.valueIterator();
    while (it.next()) |node| {
        var rec_buf: [record_len]u8 = undefined;
        std.mem.writeInt(u32, rec_buf[0..4], node.id, .little);
        std.mem.writeInt(u32, rec_buf[4..8], node.parent, .little);
        rec_buf[8] = @backingInt(node.reason);
        var flags: u8 = 0;
        if (node.is_live) flags |= 1;
        if (node.kept) flags |= 2;
        if (node.pruned_tail) flags |= 4;
        rec_buf[9] = flags;
        std.mem.writeInt(u16, rec_buf[10..12], node.pins, .little);
        std.mem.writeInt(u64, rec_buf[12..20], node.created_ns, .little);

        writePositionBytes(rec_buf[20..38], node.fork_at);
        writePositionBytes(rec_buf[38..56], node.recorded_end);

        try writer.writeAll(&rec_buf);
        crc.update(&rec_buf);
    }

    var trailer_buf: [trailer_len]u8 = undefined;
    std.mem.writeInt(u32, trailer_buf[0..4], crc.final(), .little);
    @memcpy(trailer_buf[4..8], trailer_magic);

    try writer.writeAll(&trailer_buf);
}

pub fn encodeAlloc(graph: *const branch_mod.BranchGraph, allocator: std.mem.Allocator) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    try encode(graph, &buf.writer);
    return try allocator.dupe(u8, buf.written());
}

pub fn validate(bytes: []const u8) bool {
    if (bytes.len < header_len + trailer_len) return false;
    if (!std.mem.eql(u8, bytes[0..8], header_magic)) return false;
    const ver = std.mem.readInt(u32, bytes[8..12], .little);
    if (ver != version) return false;
    const count = std.mem.readInt(u32, bytes[12..16], .little);
    const rec_bytes = std.math.mul(usize, @as(usize, count), record_len) catch return false;
    if (bytes.len - header_len - trailer_len != rec_bytes) return false;
    if (!std.mem.eql(u8, bytes[bytes.len - 4 ..], trailer_magic)) return false;

    var crc = Crc32c.init();
    crc.update(bytes[0 .. bytes.len - trailer_len]);
    const stored_crc = std.mem.readInt(u32, bytes[bytes.len - 8 ..][0..4], .little);
    return crc.final() == stored_crc;
}

fn decodeRecord(rec: *const [record_len]u8) Error!branch_mod.BranchNode {
    const id = std.mem.readInt(u32, rec[0..4], .little);
    const parent = std.mem.readInt(u32, rec[4..8], .little);
    const reason_raw = rec[8];
    if (reason_raw > @backingInt(history_record.ForkReason.load)) {
        return Error.BadValue;
    }
    const reason: history_record.ForkReason = @fromBackingInt(@intCast(reason_raw));
    const flags = rec[9];
    const pins = std.mem.readInt(u16, rec[10..12], .little);
    const created_ns = std.mem.readInt(u64, rec[12..20], .little);

    var fork_at_pos: usize = 0;
    const fork_at = history_position.decode(rec[20..38], &fork_at_pos) catch return Error.BadValue;

    var end_pos: usize = 0;
    const recorded_end = history_position.decode(rec[38..56], &end_pos) catch return Error.BadValue;

    return .{
        .id = id,
        .parent = parent,
        .fork_at = fork_at,
        .reason = reason,
        .created_ns = created_ns,
        .recorded_end = recorded_end,
        .pins = pins,
        .is_live = (flags & 1) != 0,
        .kept = (flags & 2) != 0,
        .pruned_tail = (flags & 4) != 0,
    };
}

fn validateHierarchy(graph: *const branch_mod.BranchGraph, count: usize) Error!void {
    const root_node = graph.nodes.get(branch_mod.root_branch_id) orelse return Error.BadValue;
    if (root_node.parent != branch_mod.root_branch_id) return Error.BadValue;

    var it_check = graph.nodes.valueIterator();
    while (it_check.next()) |node| {
        if (node.id == branch_mod.root_branch_id) continue;
        if (!graph.nodes.contains(node.parent)) return Error.BadValue;
        if (node.parent == node.id) return Error.BadValue;

        var curr = node.parent;
        var steps: usize = 0;
        while (curr != branch_mod.root_branch_id) : (steps += 1) {
            if (curr == node.id or steps > count) return Error.BadValue;
            const p_node = graph.nodes.get(curr) orelse return Error.BadValue;
            curr = p_node.parent;
        }
    }
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!branch_mod.BranchGraph {
    if (bytes.len < header_len + trailer_len) return Error.Truncated;
    if (!std.mem.eql(u8, bytes[0..8], header_magic)) return Error.BadMagic;
    const ver = std.mem.readInt(u32, bytes[8..12], .little);
    if (ver != version) return Error.BadVersion;
    const count = std.mem.readInt(u32, bytes[12..16], .little);
    const active_branch = std.mem.readInt(u32, bytes[16..20], .little);
    const next_branch_id = std.mem.readInt(u32, bytes[20..24], .little);

    const rec_bytes = std.math.mul(usize, @as(usize, count), record_len) catch return Error.BadLength;
    const avail = bytes.len - header_len - trailer_len;
    if (avail < rec_bytes) return Error.Truncated;
    if (avail != rec_bytes) return Error.BadLength;

    if (!std.mem.eql(u8, bytes[bytes.len - 4 ..], trailer_magic)) return Error.BadMagic;
    var crc = Crc32c.init();
    crc.update(bytes[0 .. bytes.len - trailer_len]);
    const stored_crc = std.mem.readInt(u32, bytes[bytes.len - 8 ..][0..4], .little);
    if (crc.final() != stored_crc) return Error.BadCrc;

    var graph = branch_mod.BranchGraph{
        .allocator = allocator,
        .nodes = std.AutoHashMap(branch_mod.BranchId, branch_mod.BranchNode).init(allocator),
        .active_branch = active_branch,
        .next_branch_id = next_branch_id,
    };
    errdefer graph.deinit();

    var offset: usize = header_len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const node = try decodeRecord(bytes[offset..][0..record_len]);
        const slot = try graph.nodes.getOrPut(node.id);
        if (slot.found_existing) return Error.BadValue;
        slot.value_ptr.* = node;
        offset += record_len;
    }

    try validateHierarchy(&graph, count);
    // The CRC guards torn bytes only: a graph whose active branch is
    // missing or whose next id is already taken is refused here.
    graph.validate() catch return Error.BadValue;
    return graph;
}

pub fn rebuildFromLogFrames(
    allocator: std.mem.Allocator,
    frames: []const history_format.Frame,
) !branch_mod.BranchGraph {
    var graph = try branch_mod.BranchGraph.init(allocator);
    errdefer graph.deinit();

    for (frames) |frame| {
        const raw_kind = frame.kind & ~history_record.mandatory_bit;
        if (raw_kind == @backingInt(history_record.Kind.branch)) {
            const branch_rec = history_record.decodeBranch(frame.payload) catch continue;
            const b = branch_rec.branch;
            if (graph.nodes.getPtr(b.id)) |existing| {
                existing.parent = b.parent;
                existing.fork_at = b.fork_at;
                existing.reason = b.reason;
            } else {
                try graph.insertNode(.{
                    .id = b.id,
                    .parent = b.parent,
                    .fork_at = b.fork_at,
                    .reason = b.reason,
                    .created_ns = 0,
                    .recorded_end = b.fork_at,
                });
            }
        }
    }
    // Branch records name their own parents; a log whose records do not
    // form a tree (a parent never recorded) is not a graph to adopt.
    graph.validate() catch return Error.BadValue;
    return graph;
}

const test_self = @This();

const test_codec = test_self;
const test_record = history_record;
const test_format = history_format;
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

test "branches.bin round trip serialization with CRC-32C" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Add branch 1 and branch 2
    const b1 = try graph.addBranch(0, makePos(0, 50, 0), .writes, 12345);
    var n1 = graph.get(b1).?;
    n1.pins = 3;
    n1.kept = true;
    n1.recorded_end = makePos(b1, 95, 2);
    try graph.insertNode(n1);

    const b2 = try graph.addBranch(b1, makePos(b1, 80, 0), .camera_change, 67890);
    var n2 = graph.get(b2).?;
    n2.pruned_tail = true;
    n2.recorded_end = makePos(b2, 120, 1);
    try graph.insertNode(n2);

    graph.active_branch = b2;

    const encoded = try test_codec.encodeAlloc(&graph, gpa);
    defer gpa.free(encoded);

    try std.testing.expect(test_codec.validate(encoded));

    var decoded = try test_codec.decode(gpa, encoded);
    defer decoded.deinit();

    try std.testing.expectEqual(graph.active_branch, decoded.active_branch);
    try std.testing.expectEqual(graph.next_branch_id, decoded.next_branch_id);
    try std.testing.expectEqual(@as(usize, 3), decoded.nodes.count());

    const dec_n1 = decoded.get(b1).?;
    try std.testing.expectEqual(n1.id, dec_n1.id);
    try std.testing.expectEqual(n1.parent, dec_n1.parent);
    try std.testing.expectEqual(n1.reason, dec_n1.reason);
    try std.testing.expectEqual(n1.pins, dec_n1.pins);
    try std.testing.expectEqual(n1.kept, dec_n1.kept);
    try std.testing.expectEqual(n1.recorded_end.r, dec_n1.recorded_end.r);

    const dec_n2 = decoded.get(b2).?;
    try std.testing.expectEqual(n2.id, dec_n2.id);
    try std.testing.expectEqual(n2.reason, dec_n2.reason);
    try std.testing.expectEqual(n2.pruned_tail, dec_n2.pruned_tail);
    try std.testing.expectEqual(n2.recorded_end.r, dec_n2.recorded_end.r);
}

test "corrupt CRC-32C and bad magic are rejected" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    _ = try graph.addBranch(0, makePos(0, 10, 0), .writes, 100);

    const encoded = try test_codec.encodeAlloc(&graph, gpa);
    defer gpa.free(encoded);

    // Bit-flip inside payload
    var flipped = try gpa.dupe(u8, encoded);
    defer gpa.free(flipped);
    flipped[25] ^= 0x55;

    try std.testing.expect(!test_codec.validate(flipped));
    try std.testing.expectError(error.BadCrc, test_codec.decode(gpa, flipped));

    // Bad magic in header
    var bad_magic = try gpa.dupe(u8, encoded);
    defer gpa.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.BadMagic, test_codec.decode(gpa, bad_magic));

    // Bad magic in trailer
    var bad_trailer = try gpa.dupe(u8, encoded);
    defer gpa.free(bad_trailer);
    bad_trailer[bad_trailer.len - 1] = 'X';
    try std.testing.expectError(error.BadMagic, test_codec.decode(gpa, bad_trailer));
}

test "truncated buffer is rejected" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    const encoded = try test_codec.encodeAlloc(&graph, gpa);
    defer gpa.free(encoded);

    const truncated = encoded[0 .. encoded.len - 5];
    try std.testing.expect(!test_codec.validate(truncated));
    try std.testing.expectError(error.Truncated, test_codec.decode(gpa, truncated));
}

test "decode refuses missing parent or cycles in branch hierarchy" {
    const gpa = std.testing.allocator;

    // 1. Missing parent: node 1 claims parent 99 which does not exist
    {
        var graph = try test_BranchGraph.init(gpa);
        defer graph.deinit();
        try graph.nodes.put(1, .{
            .id = 1,
            .parent = 99,
            .fork_at = makePos(99, 10, 0),
            .reason = .writes,
            .created_ns = 0,
            .recorded_end = makePos(1, 10, 0),
        });
        const encoded = try test_codec.encodeAlloc(&graph, gpa);
        defer gpa.free(encoded);
        try std.testing.expectError(error.BadValue, test_codec.decode(gpa, encoded));
    }

    // 2. Self-referencing node: node 1 has parent 1
    {
        var graph = try test_BranchGraph.init(gpa);
        defer graph.deinit();
        try graph.nodes.put(1, .{
            .id = 1,
            .parent = 1,
            .fork_at = makePos(1, 10, 0),
            .reason = .writes,
            .created_ns = 0,
            .recorded_end = makePos(1, 10, 0),
        });
        const encoded = try test_codec.encodeAlloc(&graph, gpa);
        defer gpa.free(encoded);
        try std.testing.expectError(error.BadValue, test_codec.decode(gpa, encoded));
    }

    // 3. Cyclic parent references: node 1's parent is 2, and node 2's parent is 1
    {
        var graph = try test_BranchGraph.init(gpa);
        defer graph.deinit();
        try graph.nodes.put(1, .{
            .id = 1,
            .parent = 2,
            .fork_at = makePos(2, 10, 0),
            .reason = .writes,
            .created_ns = 0,
            .recorded_end = makePos(1, 10, 0),
        });
        try graph.nodes.put(2, .{
            .id = 2,
            .parent = 1,
            .fork_at = makePos(1, 10, 0),
            .reason = .taps,
            .created_ns = 0,
            .recorded_end = makePos(2, 10, 0),
        });
        const encoded = try test_codec.encodeAlloc(&graph, gpa);
        defer gpa.free(encoded);
        try std.testing.expectError(error.BadValue, test_codec.decode(gpa, encoded));
    }
}

test "rebuilding branch graph from log frames" {
    const gpa = std.testing.allocator;

    // 1. Empty frames returns base line
    var empty_graph = try test_codec.rebuildFromLogFrames(gpa, &.{});
    defer empty_graph.deinit();
    try std.testing.expectEqual(@as(usize, 1), empty_graph.nodes.count());
    try std.testing.expect(empty_graph.get(0) != null);

    // 2. Synthesize branch records encoded into frames using Allocating writer
    var buf1: std.Io.Writer.Allocating = .init(gpa);
    defer buf1.deinit();
    try test_record.encodeBranch(&buf1.writer, .{ .position = makePos(0, 50, 0), .seq = 1 }, .{
        .id = 1,
        .parent = 0,
        .fork_at = makePos(0, 50, 0),
        .reason = .writes,
    });
    const f1_bytes = try gpa.dupe(u8, buf1.written());
    defer gpa.free(f1_bytes);

    var buf2: std.Io.Writer.Allocating = .init(gpa);
    defer buf2.deinit();
    try test_record.encodeBranch(&buf2.writer, .{ .position = makePos(1, 80, 0), .seq = 2 }, .{
        .id = 2,
        .parent = 1,
        .fork_at = makePos(1, 80, 0),
        .reason = .camera_change,
    });
    const f2_bytes = try gpa.dupe(u8, buf2.written());
    defer gpa.free(f2_bytes);

    const frames = [_]test_format.Frame{
        .{ .kind = @backingInt(test_record.Kind.branch), .payload = f1_bytes },
        .{ .kind = @backingInt(test_record.Kind.branch), .payload = f2_bytes },
    };

    var rebuilt = try test_codec.rebuildFromLogFrames(gpa, &frames);
    defer rebuilt.deinit();

    try std.testing.expectEqual(@as(usize, 3), rebuilt.nodes.count());
    const r1 = rebuilt.get(1).?;
    try std.testing.expectEqual(@as(u32, 0), r1.parent);
    try std.testing.expectEqual(test_record.ForkReason.writes, r1.reason);
    try std.testing.expectEqual(@as(u64, 50), r1.fork_at.r);

    const r2 = rebuilt.get(2).?;
    try std.testing.expectEqual(@as(u32, 1), r2.parent);
    try std.testing.expectEqual(test_record.ForkReason.camera_change, r2.reason);
    try std.testing.expectEqual(@as(u64, 80), r2.fork_at.r);
}

test "a graph whose active branch or next id the nodes contradict is refused" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();
    const b1 = try graph.addBranch(0, makePos(0, 50, 0), .writes, 1);

    graph.active_branch = 9;
    const lost_active = try test_codec.encodeAlloc(&graph, gpa);
    defer gpa.free(lost_active);
    try std.testing.expectError(error.BadValue, test_codec.decode(gpa, lost_active));

    graph.active_branch = 0;
    graph.next_branch_id = b1;
    const reused_id = try test_codec.encodeAlloc(&graph, gpa);
    defer gpa.free(reused_id);
    try std.testing.expectError(error.BadValue, test_codec.decode(gpa, reused_id));
}
