//! The event log's records: the frozen kind table, the shape every record
//! shares, and the codecs of the records themselves.
//!
//! Every record but the root opens with the scheduler position it happened
//! at and a source sequence number. The position says where in the run the
//! record sits; the sequence keeps events that share a position in the
//! order they were recorded, monotonic across the whole log. Which kinds
//! exist is this table, frozen on disk: the frame kind's top bit says
//! whether an unknown kind is mandatory, a hard error for a reader that
//! predates it, or optional, kept and skipped. A record body a reader does
//! not know is kept and skipped the same way, never dropped.
//!
//! Records record events, not slots: their count scales with what the
//! host and the boundaries did, never with how many instructions ran.
const std = @import("std");

const history_position = @import("position.zig");
const ra8_chip = @import("ra8_chip");

pub const Position = history_position.Position;

/// The frame kind's top bit. Set, an unknown kind is mandatory: a reader
/// that does not know it fails the log rather than skipping it. Clear, an
/// unknown kind is skipped and counted.
pub const mandatory_bit: u16 = 0x8000;

/// Whether a frame kind carries the mandatory bit.
pub fn mandatory(kind: u16) bool {
    return kind & mandatory_bit != 0;
}

/// Whether this table knows a frame kind, mandatory bit aside.
pub fn known(kind: u16) bool {
    return switch (kind & ~mandatory_bit) {
        @backingInt(Kind.root),
        @backingInt(Kind.branch),
        @backingInt(Kind.checkpoint),
        @backingInt(Kind.intervention),
        @backingInt(Kind.boundary),
        @backingInt(Kind.checkpoint_picture),
        => true,
        else => false,
    };
}

/// The record kinds. The kind value is the frame kind without the
/// mandatory bit; the numbers are frozen.
pub const Kind = enum(u16) {
    /// The history's opening record; its body is root.zig's codec.
    root = 1,
    /// A line forked from another.
    branch = 2,
    /// A checkpoint pinned a saved machine object.
    checkpoint = 3,
    /// A host-originated mutation crossed a dispatching boundary.
    intervention = 4,
    /// An external event landed at its boundary.
    boundary = 5,
    /// A checkpoint's picture pinned an object: the composited last scan at
    /// or before the checkpoint. The body is the checkpoint record's shape.
    checkpoint_picture = 6,
    _,
};

pub const Error = error{ BadValue, Truncated };

/// The shape every record but the root shares: where it happened, and its
/// order among events at the same position.
pub const Header = struct {
    position: Position,
    seq: u32,
};

/// The record header's wire size: the position's bytes plus the sequence.
pub const header_len: usize = history_position.encoded_len + 4;

fn encodeHeader(writer: anytype, header: Header) !void {
    try history_position.encode(writer, header.position);
    try writer.writeInt(u32, header.seq, .little);
}

fn decodeHeader(payload: []const u8, at: *usize) Error!Header {
    const position = history_position.decode(payload, at) catch |err| switch (err) {
        error.BadValue => return Error.BadValue,
        else => return Error.Truncated,
    };
    const seq = readInt(u32, payload, at) orelse return Error.Truncated;
    return .{ .position = position, .seq = seq };
}

fn readInt(comptime T: type, payload: []const u8, at: *usize) ?T {
    const span = @sizeOf(T);
    if (payload.len - at.* < span) return null;
    const raw = payload[at.*..][0..span];
    at.* += span;
    return std.mem.readInt(T, raw, .little);
}

/// Why a line forked, from the design's fork triggers.
pub const ForkReason = enum(u8) {
    /// The history's base line, which has no parent.
    base = 0,
    writes = 1,
    taps = 2,
    buttons = 3,
    keystrokes = 4,
    plug_unplug_fault = 5,
    camera_change = 6,
    skip_bkpt = 7,
    load = 8,
};

pub const Branch = struct {
    id: u32,
    /// The line this one forked from; 0 names the history's base line,
    /// which has no parent.
    parent: u32,
    /// Where the fork left the parent's line; the base line's is zeroed.
    fork_at: Position,
    reason: ForkReason,
};

pub const BranchRecord = struct { header: Header, branch: Branch };

pub fn encodeBranch(writer: anytype, header: Header, branch: Branch) !void {
    try encodeHeader(writer, header);
    try writer.writeInt(u32, branch.id, .little);
    try writer.writeInt(u32, branch.parent, .little);
    try history_position.encode(writer, branch.fork_at);
    try writer.writeByte(@backingInt(branch.reason));
}

pub fn decodeBranch(payload: []const u8) Error!BranchRecord {
    var at: usize = 0;
    const header = try decodeHeader(payload, &at);
    const id = readInt(u32, payload, &at) orelse return Error.Truncated;
    const parent = readInt(u32, payload, &at) orelse return Error.Truncated;
    const fork_at = try decodePosition(payload, &at);
    const reason = readInt(u8, payload, &at) orelse return Error.Truncated;
    if (reason > @backingInt(ForkReason.load)) return Error.BadValue;
    return .{
        .header = header,
        .branch = .{ .id = id, .parent = parent, .fork_at = fork_at, .reason = @fromBackingInt(@intCast(reason)) },
    };
}

fn decodePosition(payload: []const u8, at: *usize) Error!Position {
    return history_position.decode(payload, at) catch |err| switch (err) {
        error.BadValue => return Error.BadValue,
        else => return Error.Truncated,
    };
}

/// One checkpoint's record: which checkpoint, and which object holds the
/// saved machine. The object identity is a 128-bit truncated hash. The
/// object must exist and hash-match before this record is visible; that
/// ordering is the storage layer's rule to prove, not this codec's.
pub const Checkpoint = struct {
    id: u32,
    object: [16]u8,
};

pub const CheckpointRecord = struct { header: Header, checkpoint: Checkpoint };

pub fn encodeCheckpoint(writer: anytype, header: Header, checkpoint: Checkpoint) !void {
    try encodeHeader(writer, header);
    try writer.writeInt(u32, checkpoint.id, .little);
    try writer.writeAll(&checkpoint.object);
}

pub fn decodeCheckpoint(payload: []const u8) Error!CheckpointRecord {
    var at: usize = 0;
    const header = try decodeHeader(payload, &at);
    const id = readInt(u32, payload, &at) orelse return Error.Truncated;
    if (payload.len - at < 16) return Error.Truncated;
    var object: [16]u8 = undefined;
    @memcpy(&object, payload[at..][0..16]);
    at += 16;
    return .{ .header = header, .checkpoint = .{ .id = id, .object = object } };
}

/// A checkpoint picture's record: the checkpoint it belongs to and the
/// object holding the picture. It shares the checkpoint record's shape, and
/// being a committed record is what keeps the orphan sweep off the object.
pub fn encodeCheckpointPicture(writer: anytype, header: Header, picture: Checkpoint) !void {
    try encodeCheckpoint(writer, header, picture);
}

pub fn decodeCheckpointPicture(payload: []const u8) Error!CheckpointRecord {
    return decodeCheckpoint(payload);
}

/// A host-originated mutation through the UI or RPC, logged at the
/// dispatching boundary it crossed. The body is the mutation's own
/// detail; its codec belongs to the subsystem that emits it.
pub const Intervention = struct {
    pub const What = enum(u16) {
        tap = 1,
        button = 2,
        keystroke = 3,
        rpc_mutation = 4,
        register_write = 5,
        memory_write = 6,
        plug = 7,
        unplug = 8,
        fault = 9,
        camera_change = 10,
        skip_bkpt = 11,
        load = 12,
        state_restore = 13,
        _,
    };
    what: What,
    /// The mutation's own bytes, borrowed from the payload they were read
    /// from. An unknown `what` still decodes: the record is kept, and a
    /// reader that cannot interpret it skips it.
    body: []const u8,
};

pub const InterventionRecord = struct { header: Header, intervention: Intervention };

pub fn encodeIntervention(writer: anytype, header: Header, intervention: Intervention) !void {
    try encodeBodied(writer, header, @backingInt(intervention.what), intervention.body);
}

pub fn decodeIntervention(payload: []const u8) Error!InterventionRecord {
    const hit = try decodeBodied(Intervention.What, payload);
    return .{ .header = hit.header, .intervention = .{ .what = hit.what, .body = hit.body } };
}

/// An external event at the boundary where it landed. The body is the
/// event's own detail, owned by the subsystem that emitted it.
pub const Boundary = struct {
    pub const What = enum(u16) {
        c6_bytes = 1,
        c6_answer = 2,
        camera_change = 3,
        plug = 4,
        unplug = 5,
        fault = 6,
        skip_bkpt = 7,
        load = 8,
        /// A scripted tap, swipe or long press reached the panel. The
        /// intervention that scheduled it is what replay re-applies; the
        /// landing is the observation of where it took effect.
        tap_landed = 9,
        button_landed = 10,
        /// One frame the CEU captured from the camera source, at the
        /// position the capture armed. Unlike a landing it is an input
        /// replay re-feeds: the body is camera_frame.zig's record.
        camera_frame = 11,
        /// One piece of the host's USB/IP traffic at the boundary it
        /// landed: an import, a URB, an unlink or a hang-up. An input
        /// replay re-feeds; the body is usbip_traffic.zig's record.
        usbip_traffic = 12,
        _,
    };
    what: What,
    body: []const u8,
};

pub const BoundaryRecord = struct { header: Header, boundary: Boundary };

pub fn encodeBoundary(writer: anytype, header: Header, boundary: Boundary) !void {
    try encodeBodied(writer, header, @backingInt(boundary.what), boundary.body);
}

pub fn decodeBoundary(payload: []const u8) Error!BoundaryRecord {
    const hit = try decodeBodied(Boundary.What, payload);
    return .{ .header = hit.header, .boundary = .{ .what = hit.what, .body = hit.body } };
}

// The body every record but the root shares, public for the recorder which
// stages the same payload shape into its frames.
pub fn encodeBodied(writer: anytype, header: Header, what: u16, body: []const u8) !void {
    try encodeHeader(writer, header);
    try writer.writeInt(u16, what, .little);
    try writer.writeInt(u32, @intCast(body.len), .little);
    try writer.writeAll(body);
}

fn Bodied(comptime What: type) type {
    return struct { header: Header, what: What, body: []const u8 };
}

fn decodeBodied(comptime What: type, payload: []const u8) Error!Bodied(What) {
    var at: usize = 0;
    const header = try decodeHeader(payload, &at);
    const what = readInt(u16, payload, &at) orelse return Error.Truncated;
    const body_len = readInt(u32, payload, &at) orelse return Error.Truncated;
    if (payload.len - at < body_len) return Error.Truncated;
    const body = payload[at..][0..body_len];
    at += body_len;
    return .{ .header = header, .what = @fromBackingInt(@intCast(what)), .body = body };
}

const test_self = @This();

const test_record = test_self;
const test_scheduler = ra8_chip.core.scheduler;

const test_base: test_scheduler.Position = .{ .branch = 1, .r = 4, .phase = .cpu0, .o = 0, .gap = .retired };

fn baseHeader(seq: u32) test_record.Header {
    return .{ .position = test_base, .seq = seq };
}

test "the kind table's numbers and the mandatory bit are frozen" {
    try std.testing.expectEqual(@as(u16, 1), @backingInt(test_record.Kind.root));
    try std.testing.expectEqual(@as(u16, 2), @backingInt(test_record.Kind.branch));
    try std.testing.expectEqual(@as(u16, 3), @backingInt(test_record.Kind.checkpoint));
    try std.testing.expectEqual(@as(u16, 4), @backingInt(test_record.Kind.intervention));
    try std.testing.expectEqual(@as(u16, 5), @backingInt(test_record.Kind.boundary));
    try std.testing.expectEqual(@as(u16, 0x8000), test_record.mandatory_bit);
    try std.testing.expect(test_record.known(3));
    try std.testing.expect(!test_record.known(0));
    try std.testing.expectEqual(@as(u16, 6), @backingInt(test_record.Kind.checkpoint_picture));
    try std.testing.expect(test_record.known(6));
    try std.testing.expect(!test_record.known(7));
    try std.testing.expect(test_record.mandatory(test_record.mandatory_bit | 99));
    try std.testing.expect(!test_record.mandatory(99));
    try std.testing.expect(!test_record.mandatory(@backingInt(test_record.Kind.root)));
}

test "a branch record round trips through its hand-encoded bytes" {
    const header = baseHeader(7);
    const branch: test_record.Branch = .{ .id = 2, .parent = 1, .fork_at = test_base, .reason = .writes };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try test_record.encodeBranch(&buf.writer, header, branch);

    // Hand-built: header (position 18 + seq 4), then id, parent, the fork
    // position, the reason.
    var vector: [test_record.header_len + 4 + 4 + history_position.encoded_len + 1]u8 = undefined;
    std.mem.writeInt(u32, vector[0..4], test_base.branch, .little);
    std.mem.writeInt(u64, vector[4..12], test_base.r, .little);
    vector[12] = 0; // phase cpu0
    std.mem.writeInt(u32, vector[13..17], test_base.o, .little);
    vector[17] = 0; // gap retired
    std.mem.writeInt(u32, vector[18..22], 7, .little); // seq
    std.mem.writeInt(u32, vector[22..26], 2, .little); // id
    std.mem.writeInt(u32, vector[26..30], 1, .little); // parent
    std.mem.writeInt(u32, vector[30..34], test_base.branch, .little); // fork_at.branch
    std.mem.writeInt(u64, vector[34..42], test_base.r, .little); // fork_at.r
    vector[42] = 0; // fork_at phase
    std.mem.writeInt(u32, vector[43..47], test_base.o, .little); // fork_at o
    vector[47] = 0; // fork_at gap
    vector[48] = 1; // reason writes
    try std.testing.expectEqualSlices(u8, &vector, buf.written());
    const decoded = try test_record.decodeBranch(&vector);
    try std.testing.expectEqual(header, decoded.header);
    try std.testing.expectEqual(@as(u32, 2), decoded.branch.id);
    try std.testing.expectEqual(@as(u32, 1), decoded.branch.parent);
    try std.testing.expectEqual(test_base, decoded.branch.fork_at);
    try std.testing.expectEqual(test_record.ForkReason.writes, decoded.branch.reason);
    // A reason byte this table does not know is a hard refusal.
    var bad_reason = vector;
    bad_reason[48] = 9;
    try std.testing.expectError(error.BadValue, test_record.decodeBranch(&bad_reason));
}

test "events at one position keep the order their sequence numbers say" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try test_record.encodeIntervention(&buf.writer, baseHeader(7), .{ .what = .tap, .body = "x" });
    try test_record.encodeIntervention(&buf.writer, baseHeader(8), .{ .what = .button, .body = "yy" });
    const first = try test_record.decodeIntervention(buf.written()[0..29]);
    const second = try test_record.decodeIntervention(buf.written()[29..]);
    try std.testing.expectEqual(test_base, first.header.position);
    try std.testing.expectEqual(@as(u32, 7), first.header.seq);
    try std.testing.expectEqual(@as(u32, 8), second.header.seq);
    try std.testing.expectEqualSlices(u8, "x", first.intervention.body);
    try std.testing.expectEqualSlices(u8, "yy", second.intervention.body);
}

test "a body an older reader does not know is kept, not dropped" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try test_record.encodeBoundary(&buf.writer, baseHeader(3), .{ .what = .fault, .body = "why" });
    const decoded = try test_record.decodeBoundary(buf.written());
    try std.testing.expectEqual(test_record.Boundary.What.fault, decoded.boundary.what);
    try std.testing.expectEqualSlices(u8, "why", decoded.boundary.body);

    // A what this table does not know decodes to an unnamed value with
    // its body intact; the record stays and a reader that cannot
    // interpret it skips it.
    var unknown = buf.written();
    std.mem.writeInt(u16, unknown[22..24], 0xFFFF, .little);
    const kept = try test_record.decodeBoundary(unknown);
    try std.testing.expectEqual(@as(u16, 0xFFFF), @backingInt(kept.boundary.what));
    try std.testing.expectEqualSlices(u8, "why", kept.boundary.body);
}

test "a checkpoint record names its object, and a short one is torn" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var object: [16]u8 = undefined;
    for (&object, 0..) |*byte, i| {
        byte.* = @intCast(i);
    }
    try test_record.encodeCheckpoint(&buf.writer, baseHeader(1), .{ .id = 9, .object = object });
    const decoded = try test_record.decodeCheckpoint(buf.written());
    try std.testing.expectEqual(@as(u32, 9), decoded.checkpoint.id);
    try std.testing.expectEqualSlices(u8, &object, &decoded.checkpoint.object);
    try std.testing.expectError(
        error.Truncated,
        test_record.decodeCheckpoint(buf.written()[0 .. test_record.header_len + 4]),
    );
}
