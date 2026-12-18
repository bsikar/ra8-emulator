//! A reopened segment's recovery: every whole frame stays, a torn final
//! tail is truncated away through the storage, and a whole frame that
//! fails its length or CRC refuses the reopen.
const std = @import("std");

const format = @import("format.zig");
const log_mod = @import("log.zig");
const Storage = @import("recorder.zig").Storage;
const test_recorder = @import("recorder.zig");

/// What a recovered segment answered.
pub const Recovery = struct {
    /// Where the whole frames end; a torn tail was truncated here.
    complete_end: u64,
    frames: usize,
    torn: bool,
};

fn countVisit(context: *usize, boundary: log_mod.Boundary) void {
    _ = boundary;
    context.* += 1;
}

/// Scans a segment's bytes the way a reopen does: every whole frame is
/// kept, a torn final tail is truncated away through the storage, and a
/// whole frame that fails its length or CRC refuses the reopen. The
/// caller owns reading the bytes; the recorder only ever asks the
/// storage to shorten them.
pub fn recoverSegment(bytes: []const u8, storage: Storage) (format.Error || anyerror)!Recovery {
    var frames: usize = 0;
    const hit = try log_mod.scan(bytes, &frames, countVisit);
    if (hit.torn) {
        try storage.truncate(storage.context, hit.complete_end);
        return .{ .complete_end = hit.complete_end, .frames = hit.frames, .torn = true };
    }
    return .{ .complete_end = hit.complete_end, .frames = hit.frames, .torn = false };
}

const test_self = @This();

const recover = test_self;
const test_Storage = test_recorder.Storage;

const Trim = struct {
    cut: ?u64 = null,

    fn append(_: *anyopaque, _: []const u8) anyerror!void {}
    fn flush(_: *anyopaque) anyerror!void {}
    fn truncate(context: *anyopaque, len: u64) anyerror!void {
        const self: *Trim = @ptrCast(@alignCast(context));
        self.cut = len;
    }
    fn storage(self: *Trim) test_Storage {
        return .{ .context = self, .append = append, .flush = flush, .truncate = truncate };
    }
};

test "an empty segment recovers with no frames and nothing cut" {
    var trim: Trim = .{};
    const got = try recover.recoverSegment(&.{}, trim.storage());
    try std.testing.expectEqual(@as(usize, 0), got.frames);
    try std.testing.expect(!got.torn);
    try std.testing.expect(trim.cut == null);
}

test "a segment that ends partway through a frame is cut back to its whole frames" {
    var trim: Trim = .{};
    const got = try recover.recoverSegment(&.{ 0x01, 0x02, 0x03 }, trim.storage());
    try std.testing.expect(got.torn);
    try std.testing.expectEqual(@as(u64, 0), got.complete_end);
    try std.testing.expectEqual(@as(?u64, 0), trim.cut);
}
