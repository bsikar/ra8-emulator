//! Retryable append and durable flush of one complete staged batch.
const std = @import("std");

const Storage = @import("recorder.zig").Storage;

pub const Batch = struct {
    rollback_needed: bool = false,
    last_rollback_error: ?anyerror = null,

    fn rollback(self: *Batch, storage: Storage, committed: u64) !void {
        try storage.truncate(storage.context, committed);
        self.rollback_needed = false;
        self.last_rollback_error = null;
    }

    pub fn write(self: *Batch, storage: Storage, committed: u64, bytes: []const u8) !void {
        if (self.rollback_needed) try self.rollback(storage, committed);
        self.rollback_needed = true;
        storage.append(storage.context, bytes) catch |err| {
            self.rollback(storage, committed) catch |rb_err| {
                self.last_rollback_error = rb_err;
                std.log.warn("history: batch rollback after append failed: {s}", .{@errorName(rb_err)});
            };
            return err;
        };
        storage.flush(storage.context) catch |err| {
            self.rollback(storage, committed) catch |rb_err| {
                self.last_rollback_error = rb_err;
                std.log.warn("history: batch rollback after flush failed: {s}", .{@errorName(rb_err)});
            };
            return err;
        };
        self.rollback_needed = false;
        self.last_rollback_error = null;
    }
};

const TestSink = struct {
    fail_append: bool = false,
    fail_flush: bool = false,
    fail_truncate: bool = false,
    appends: usize = 0,
    flushes: usize = 0,
    truncates: usize = 0,
    last_truncated_to: u64 = 0,

    fn append(ctx: *anyopaque, _: []const u8) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.appends += 1;
        if (self.fail_append) return error.AppendFailed;
    }

    fn flush(ctx: *anyopaque) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.flushes += 1;
        if (self.fail_flush) return error.FlushFailed;
    }

    fn truncate(ctx: *anyopaque, to: u64) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.truncates += 1;
        self.last_truncated_to = to;
        if (self.fail_truncate) return error.TruncateFailed;
    }

    fn storage(self: *TestSink) Storage {
        return .{ .context = self, .append = append, .flush = flush, .truncate = truncate };
    }
};

test "rollback failure after append or flush is recorded and cleared on retry" {
    var sink: TestSink = .{ .fail_append = true, .fail_truncate = true };
    var batch: Batch = .{};
    try std.testing.expectError(error.AppendFailed, batch.write(sink.storage(), 0, "abc"));
    try std.testing.expect(batch.rollback_needed);
    try std.testing.expectEqual(@as(?anyerror, error.TruncateFailed), batch.last_rollback_error);
    try std.testing.expectError(error.TruncateFailed, batch.write(sink.storage(), 0, "abc"));
    try std.testing.expectEqual(@as(usize, 1), sink.appends);

    sink.fail_append = false;
    sink.fail_flush = true;
    sink.fail_truncate = false;
    try std.testing.expectError(error.FlushFailed, batch.write(sink.storage(), 0, "abc"));
    try std.testing.expect(!batch.rollback_needed);
    try std.testing.expectEqual(@as(?anyerror, null), batch.last_rollback_error);

    sink.fail_truncate = true;
    try std.testing.expectError(error.FlushFailed, batch.write(sink.storage(), 0, "abc"));
    try std.testing.expect(batch.rollback_needed);
    try std.testing.expectEqual(@as(?anyerror, error.TruncateFailed), batch.last_rollback_error);

    sink.fail_flush = false;
    sink.fail_truncate = false;
    try batch.write(sink.storage(), 0, "abc");
    try std.testing.expect(!batch.rollback_needed);
    try std.testing.expectEqual(@as(?anyerror, null), batch.last_rollback_error);
}

test "clean write skips truncate and failed append rolls back to exact committed offset" {
    var sink: TestSink = .{};
    var batch: Batch = .{};
    try batch.write(sink.storage(), 128, "payload");
    try std.testing.expectEqual(@as(usize, 1), sink.appends);
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);
    try std.testing.expectEqual(@as(usize, 0), sink.truncates);
    try std.testing.expect(!batch.rollback_needed);

    sink.fail_append = true;
    try std.testing.expectError(error.AppendFailed, batch.write(sink.storage(), 256, "bad"));
    try std.testing.expectEqual(@as(usize, 1), sink.truncates);
    try std.testing.expectEqual(@as(u64, 256), sink.last_truncated_to);
    try std.testing.expect(!batch.rollback_needed);
    try std.testing.expectEqual(@as(?anyerror, null), batch.last_rollback_error);
}
