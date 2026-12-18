//! The seek engine's facts, gathered from one committed log (unit 17):
//! every checkpoint the log names and the furthest round its records
//! reach. The live cursor stays the caller's to supply; the log proves
//! the rest. One walk, no index: the per-seek cost is the log's length,
//! which the index contracts (units 22/23) replace when they land.
const std = @import("std");

const ra8_chip = @import("ra8_chip");
const replay_mod = @import("replay.zig");
const seek_engine = @import("seek_engine.zig");
const test_format = @import("format.zig");
const test_record = @import("record.zig");

/// What one committed log proves for a seek.
pub const Facts = struct {
    /// Every checkpoint the log names, in log order.
    checkpoints: []seek_engine.Checkpoint,
    /// The furthest round any record's position names; zero when the
    /// log holds no positioned record.
    head_r: u64,
};

pub const Error = error{OutOfMemory} || replay_mod.Error;

/// Walks the committed bytes once and gathers the facts. The caller
/// frees the returned checkpoint list with the same allocator.
pub fn gather(gpa: std.mem.Allocator, bytes: []const u8) Error!Facts {
    var list: std.ArrayList(seek_engine.Checkpoint) = .empty;
    errdefer list.deinit(gpa);
    var head_r: u64 = 0;
    var ctx = Ctx{ .gpa = gpa, .list = &list, .head_r = &head_r };
    const recovery = replay_mod.replay(bytes, &ctx, visit) catch |err| {
        // The walk's visitor is type-erased, so replay reports anyerror;
        // this file's contract is the walk's own error set. OutOfMemory
        // comes from the visit; anything else is replay's. An error
        // outside the set trips the cast's check instead of vanishing.
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return @errorCast(err);
    };
    _ = recovery;
    return .{ .checkpoints = try list.toOwnedSlice(gpa), .head_r = head_r };
}

const Ctx = struct {
    gpa: std.mem.Allocator,
    list: *std.ArrayList(seek_engine.Checkpoint),
    head_r: *u64,
};

fn visit(ctx: *Ctx, entry: replay_mod.Entry) anyerror!void {
    switch (entry) {
        .root => {},
        .checkpoint => |hit| {
            try ctx.list.append(ctx.gpa, .{
                .position = hit.header.position,
                .id = hit.checkpoint.id,
                .object = hit.checkpoint.object,
            });
            note(ctx, hit.header.position.r);
        },
        .checkpoint_picture => |hit| note(ctx, hit.header.position.r),
        .branch => |hit| note(ctx, hit.header.position.r),
        .intervention => |hit| note(ctx, hit.header.position.r),
        .boundary => |hit| note(ctx, hit.header.position.r),
    }
}

fn note(ctx: *Ctx, r: u64) void {
    if (r > ctx.head_r.*) ctx.head_r.* = r;
}

const test_self = @This();

const format = test_format;
const test_record_2 = test_record;
const seek_facts = test_self;
const scheduler = ra8_chip.core.scheduler;

fn at(r: u64, seq: u32) test_record_2.Header {
    return .{ .position = .{ .branch = 1, .r = r, .phase = .cpu0, .o = 0, .gap = .retired }, .seq = seq };
}

/// One record's payload through its own codec, wrapped in a frame.
fn frame(out: *std.Io.Writer, kind: u16, payload: []const u8) !void {
    try format.encode(out, kind, payload);
}

/// Encodes one checkpoint record into the log and returns the object.
fn test_checkpoint(out: *std.Io.Writer, payload: *std.Io.Writer.Allocating, r: u64, seq: u32, id: u32) ![16]u8 {
    var object: [16]u8 = undefined;
    for (&object, 0..) |*byte, i| {
        byte.* = @truncate(r + i);
    }
    payload.clearRetainingCapacity();
    try test_record_2.encodeCheckpoint(&payload.writer, at(r, seq), .{ .id = id, .object = object });
    try frame(out, @backingInt(test_record_2.Kind.checkpoint), payload.writer.buffered());
    return object;
}

test "one walk gathers the log's checkpoints in order and its furthest round" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var payload: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer payload.deinit();

    try frame(&buf.writer, @backingInt(test_record_2.Kind.root), "root-bytes");
    try test_record_2.encodeBranch(
        &payload.writer,
        at(4, 7),
        .{ .id = 2, .parent = 1, .fork_at = at(4, 7).position, .reason = .writes },
    );
    try frame(&buf.writer, @backingInt(test_record_2.Kind.branch), payload.writer.buffered());
    const first = try test_checkpoint(&buf.writer, &payload, 4, 8, 9);
    payload.clearRetainingCapacity();
    try test_record_2.encodeBoundary(&payload.writer, at(5, 9), .{ .what = .c6_bytes, .body = "hi" });
    try frame(&buf.writer, @backingInt(test_record_2.Kind.boundary), payload.writer.buffered());
    const second = try test_checkpoint(&buf.writer, &payload, 7, 10, 11);

    const facts = try seek_facts.gather(std.testing.allocator, buf.writer.buffered());
    defer std.testing.allocator.free(facts.checkpoints);
    try std.testing.expectEqual(@as(usize, 2), facts.checkpoints.len);
    try std.testing.expectEqual(@as(u32, 9), facts.checkpoints[0].id);
    try std.testing.expectEqual(@as(u64, 4), facts.checkpoints[0].position.r);
    try std.testing.expectEqualSlices(u8, &first, &facts.checkpoints[0].object);
    try std.testing.expectEqual(@as(u32, 11), facts.checkpoints[1].id);
    try std.testing.expectEqual(@as(u64, 7), facts.checkpoints[1].position.r);
    try std.testing.expectEqualSlices(u8, &second, &facts.checkpoints[1].object);
    try std.testing.expectEqual(@as(u64, 7), facts.head_r);
}

test "a log with no checkpoint and no positioned record gathers neither" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try frame(&buf.writer, @backingInt(test_record_2.Kind.root), "root-bytes");

    const facts = try seek_facts.gather(std.testing.allocator, buf.writer.buffered());
    defer std.testing.allocator.free(facts.checkpoints);
    try std.testing.expectEqual(@as(usize, 0), facts.checkpoints.len);
    try std.testing.expectEqual(@as(u64, 0), facts.head_r);
}
