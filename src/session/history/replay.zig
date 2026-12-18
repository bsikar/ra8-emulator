//! The history's read-back: a committed log's records decoded in order,
//! so a replay pass can walk a session's recorded past without the
//! recorder. The twice-replay comparison and the positional filter sit
//! on this walk (RA8EMU-1196).
//!
//! The walk mirrors log.zig's scan on purpose: a whole frame that lies
//! about its length or fails its CRC is a hard error, a torn tail is
//! the only recoverable stop, and a frame whose kind nobody knows is
//! skipped unless the frozen table calls the kind mandatory.
const std = @import("std");

const format = @import("format.zig");
const log_mod = @import("log.zig");
const ra8_chip = @import("ra8_chip");
const record = @import("record.zig");

pub const Error = error{UnknownMandatory} || format.Error || record.Error;

/// One decoded record, borrowing the log's bytes. The root's body is
/// root.zig's codec's to read; the walk hands it over raw.
pub const Entry = union(enum) {
    root: []const u8,
    branch: record.BranchRecord,
    checkpoint: record.CheckpointRecord,
    checkpoint_picture: record.CheckpointRecord,
    intervention: record.InterventionRecord,
    boundary: record.BoundaryRecord,
};

/// Walks a committed segment's frames in order, decoding each record and
/// handing it to `visit`, and stops at the first torn tail, reporting the
/// same recovery facts log.zig's scan reports.
pub fn replay(
    bytes: []const u8,
    context: anytype,
    comptime visit: fn (
        @TypeOf(context),
        Entry,
    ) anyerror!void,
) anyerror!log_mod.Recovery {
    var cursor: usize = 0;
    var frames: usize = 0;
    while (cursor < bytes.len) {
        const hit = format.decode(bytes[cursor..]) catch |err| switch (err) {
            error.Truncated => return .{ .complete_end = cursor, .frames = frames, .torn = true },
            else => return err,
        };
        const kind = hit.frame.kind;
        switch (kind & ~record.mandatory_bit) {
            @backingInt(record.Kind.root) => try visit(context, .{ .root = hit.frame.payload }),
            @backingInt(record.Kind.branch) => try visit(
                context,
                .{ .branch = try record.decodeBranch(hit.frame.payload) },
            ),
            @backingInt(record.Kind.checkpoint) => try visit(
                context,
                .{ .checkpoint = try record.decodeCheckpoint(hit.frame.payload) },
            ),
            @backingInt(record.Kind.checkpoint_picture) => try visit(
                context,
                .{ .checkpoint_picture = try record.decodeCheckpointPicture(hit.frame.payload) },
            ),
            @backingInt(record.Kind.intervention) => try visit(
                context,
                .{ .intervention = try record.decodeIntervention(hit.frame.payload) },
            ),
            @backingInt(record.Kind.boundary) => try visit(
                context,
                .{ .boundary = try record.decodeBoundary(hit.frame.payload) },
            ),
            else => {
                if (record.mandatory(kind)) return Error.UnknownMandatory;
            },
        }
        frames += 1;
        cursor += hit.consumed;
    }
    return .{ .complete_end = bytes.len, .frames = frames, .torn = false };
}

const test_self = @This();

const replay_mod = test_self;
const scheduler = ra8_chip.core.scheduler;

const base: scheduler.Position = .{ .branch = 1, .r = 4, .phase = .cpu0, .o = 0, .gap = .retired };

fn baseHeader(seq: u32) record.Header {
    return .{ .position = base, .seq = seq };
}

/// One visited record, kept as the kind byte so the order assertions
/// stay readable.
const Which = enum(u8) { root, branch, checkpoint, intervention, boundary, checkpoint_picture };

const Collector = struct {
    order: [8]Which = undefined,
    seen: usize = 0,
    frames: usize = 0,
    last_object: [16]u8 = undefined,
    last_id: u32 = 0,
    last_seq: u32 = 0,
    last_reason: record.ForkReason = .base,

    fn see(self: *Collector, entry: replay_mod.Entry) anyerror!void {
        switch (entry) {
            .root => {
                self.push(.root);
            },
            .branch => |hit| {
                self.push(.branch);
                self.last_seq = hit.header.seq;
                self.last_reason = hit.branch.reason;
            },
            .checkpoint => |hit| {
                self.push(.checkpoint);
                self.last_id = hit.checkpoint.id;
                self.last_object = hit.checkpoint.object;
            },
            .checkpoint_picture => {
                self.push(.checkpoint_picture);
            },
            .intervention => {
                self.push(.intervention);
            },
            .boundary => {
                self.push(.boundary);
            },
        }
    }

    fn push(self: *Collector, which: Which) void {
        self.order[self.seen] = which;
        self.seen += 1;
    }
};

/// Encodes one record's payload through its own codec, then wraps it in
/// a frame of `kind`.
fn test_frame(out: *std.Io.Writer, kind: u16, payload: []const u8) !void {
    try format.encode(out, kind, payload);
}

test "the read-back walk decodes a committed log's records in order" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();

    try test_frame(&buf.writer, @backingInt(record.Kind.root), "root-bytes");

    var payload: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer payload.deinit();
    try record.encodeBranch(
        &payload.writer,
        baseHeader(7),
        .{ .id = 2, .parent = 1, .fork_at = base, .reason = .writes },
    );
    try test_frame(&buf.writer, @backingInt(record.Kind.branch), payload.writer.buffered());

    var object: [16]u8 = undefined;
    for (&object, 0..) |*byte, i| {
        byte.* = @intCast(i);
    }
    payload.clearRetainingCapacity();
    try record.encodeCheckpoint(&payload.writer, baseHeader(8), .{ .id = 9, .object = object });
    try test_frame(&buf.writer, @backingInt(record.Kind.checkpoint), payload.writer.buffered());

    payload.clearRetainingCapacity();
    try record.encodeBoundary(&payload.writer, baseHeader(9), .{ .what = .c6_bytes, .body = "hi" });
    try test_frame(&buf.writer, @backingInt(record.Kind.boundary), payload.writer.buffered());

    var got: Collector = .{};
    const recovery = try replay_mod.replay(buf.writer.buffered(), &got, Collector.see);
    try std.testing.expectEqual(@as(usize, 4), got.seen);
    try std.testing.expectEqual(Which.root, got.order[0]);
    try std.testing.expectEqual(Which.branch, got.order[1]);
    try std.testing.expectEqual(Which.checkpoint, got.order[2]);
    try std.testing.expectEqual(Which.boundary, got.order[3]);
    try std.testing.expectEqual(@as(u32, 7), got.last_seq);
    try std.testing.expectEqual(record.ForkReason.writes, got.last_reason);
    try std.testing.expectEqual(@as(u32, 9), got.last_id);
    try std.testing.expectEqualSlices(u8, &object, &got.last_object);
    try std.testing.expectEqual(@as(usize, 4), recovery.frames);
    try std.testing.expectEqual(buf.writer.buffered().len, recovery.complete_end);
    try std.testing.expect(!recovery.torn);
}

test "an unknown kind nobody requires is skipped and still counted" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var payload: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer payload.deinit();
    try record.encodeIntervention(&payload.writer, baseHeader(11), .{ .what = .tap, .body = "x" });
    try test_frame(&buf.writer, @backingInt(record.Kind.intervention), payload.writer.buffered());
    try test_frame(&buf.writer, 0x1234, "future");
    var got: Collector = .{};
    const recovery = try replay_mod.replay(buf.writer.buffered(), &got, Collector.see);
    try std.testing.expectEqual(@as(usize, 1), got.seen);
    try std.testing.expectEqual(Which.intervention, got.order[0]);
    try std.testing.expectEqual(@as(usize, 2), recovery.frames);
    try std.testing.expect(!recovery.torn);
}

test "an unknown mandatory kind is refused" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try test_frame(&buf.writer, record.mandatory_bit | 0x1234, "required");
    var got: Collector = .{};
    try std.testing.expectError(error.UnknownMandatory, replay_mod.replay(buf.writer.buffered(), &got, Collector.see));
}

test "a torn tail stops the walk at the recovery point" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try test_frame(&buf.writer, @backingInt(record.Kind.root), "root-bytes");
    try test_frame(&buf.writer, @backingInt(record.Kind.boundary), "");
    const whole = buf.writer.buffered();
    const torn = whole[0 .. whole.len - 3];

    var got: Collector = .{};
    const recovery = try replay_mod.replay(torn, &got, Collector.see);
    try std.testing.expectEqual(@as(usize, 1), got.seen);
    try std.testing.expectEqual(@as(usize, 1), recovery.frames);
    try std.testing.expectEqual(@as(usize, format.header_len + "root-bytes".len), recovery.complete_end);
    try std.testing.expect(recovery.torn);
}
