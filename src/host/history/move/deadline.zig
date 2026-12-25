//! Monotonic bounds on a Linux caller's pipe reads and child reaping.
const builtin = @import("builtin");
const std = @import("std");

const name = @import("../name.zig");
const pipe_pair = @import("../../pipe_pair.zig");
const wire = @import("wire.zig");

const linux = std.os.linux;

pub const Deadline = struct {
    end: std.Io.Timestamp,

    pub fn after(io: std.Io, ms: u64) Deadline {
        const max_ms: u64 = @intCast(@divTrunc(std.math.maxInt(i64), std.time.ns_per_ms));
        const clamped: i64 = @intCast(@min(ms, max_ms));
        return .{ .end = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(clamped)) };
    }

    /// Milliseconds left, rounded up; null once the bound has passed.
    pub fn left(self: Deadline, io: std.Io) ?i32 {
        const ns = std.Io.Timestamp.now(io, .awake).durationTo(self.end).nanoseconds;
        if (ns <= 0) return null;
        const ceiled = std.math.add(i96, ns, std.time.ns_per_ms - 1) catch return std.math.maxInt(i32);
        return @intCast(@min(@divTrunc(ceiled, std.time.ns_per_ms), std.math.maxInt(i32)));
    }

    /// Fail once the bound has passed: a publication step may begin only
    /// inside it.
    pub fn live(self: Deadline, io: std.Io) !void {
        if (self.left(io) == null) return error.DeadlineExceeded;
    }

    /// The earlier of the two.
    pub fn min(self: Deadline, other: Deadline) Deadline {
        return if (self.end.durationTo(other.end).nanoseconds < 0) other else self;
    }

    /// Return once `stream` has bytes or its writers are gone.
    pub fn readable(self: Deadline, io: std.Io, stream: std.Io.File) !void {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        return self.poll(io, stream.handle);
    }

    /// Return once the process behind `handle`, a pidfd the caller took
    /// from its own unreaped child, has exited.
    pub fn ended(self: Deadline, io: std.Io, handle: linux.fd_t) !void {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        return self.poll(io, handle);
    }

    fn poll(self: Deadline, io: std.Io, fd: linux.fd_t) !void {
        var fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        while (true) {
            const ms = self.left(io) orelse return error.DeadlineExceeded;
            switch (linux.errno(linux.poll(&fds, 1, ms))) {
                .SUCCESS => if (fds[0].revents != 0) return,
                .INTR => {},
                else => return error.Unexpected,
            }
        }
    }
};

/// One operation's admission. It starts once, before any helper exists, and
/// no phase resets it: every phase deadline is the phase's own ceiling from
/// when the phase begins, and never later than the admission's end.
pub const Admission = struct {
    end: Deadline,

    pub fn begin(io: std.Io, total_ms: u64) Admission {
        return .{ .end = .after(io, total_ms) };
    }

    pub fn phase(self: Admission, io: std.Io, ms: u64) Deadline {
        return Deadline.after(io, ms).min(self.end);
    }

    /// Whether a verdict may still be published under this admission.
    pub fn open(self: Admission, io: std.Io) bool {
        return self.end.left(io) != null;
    }
};

const test_linux = std.os.linux;

fn pipe() ![2]std.Io.File {
    const ends = try pipe_pair.create(.{});
    return .{
        .{
            .handle = ends[0],
            .flags = .{ .nonblocking = false },
        },
        .{
            .handle = ends[1],
            .flags = .{ .nonblocking = false },
        },
    };
}

fn commit(nonce: name.Id) wire.Commit {
    return .{
        .version = wire.version,
        .nonce = nonce,
        .operation = @splat('e'),
        .proof = .{
            .anchor = wire.digest("a"),
            .note = wire.digest("n"),
        },
        .commit = true,
    };
}

test "a passed bound has no time left and a fresh one rounds up" {
    try std.testing.expectEqual(
        @as(?i32, null),
        (Deadline{ .end = std.Io.Timestamp.now(std.testing.io, .awake) }).left(std.testing.io),
    );
    const left = Deadline.after(std.testing.io, 1000).left(std.testing.io) orelse return error.TestUnexpectedResult;
    try std.testing.expect(left > 0 and left <= 1000);
}

test "a silent or half-written frame ends at the bound with its writer still open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_][]const u8{ "", &.{ 9, 0 }, &.{ 9, 0, 0, 0, '{' } }) |sent| {
        const ends = try pipe();
        defer ends[0].close(std.testing.io);
        defer ends[1].close(std.testing.io);
        if (sent.len != 0) try ends[1].writeStreamingAll(std.testing.io, sent);
        const start = std.Io.Timestamp.now(std.testing.io, .awake);
        try std.testing.expectError(
            error.DeadlineExceeded,
            wire.read(
                wire.Commit,
                std.testing.allocator,
                std.testing.io,
                ends[0],
                .after(std.testing.io, 150),
            ),
        );
        const ms = start.untilNow(std.testing.io, .awake).toMilliseconds();
        try std.testing.expect(ms >= 150 and ms < 2000);
    }
}

test "a bounded read still reports a closed writer and a whole frame at once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const closed = try pipe();
    defer closed[0].close(std.testing.io);
    closed[1].close(std.testing.io);
    try std.testing.expectError(
        error.EndOfStream,
        wire.read(
            wire.Commit,
            std.testing.allocator,
            std.testing.io,
            closed[0],
            .after(std.testing.io, 5000),
        ),
    );
    const ends = try pipe();
    defer ends[0].close(std.testing.io);
    defer ends[1].close(std.testing.io);
    try wire.write(std.testing.allocator, std.testing.io, ends[1], commit(@splat('b')));
    const parsed = try wire.read(
        wire.Commit,
        std.testing.allocator,
        std.testing.io,
        ends[0],
        .after(std.testing.io, 5000),
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.value.commit and parsed.value.version == wire.version);
}

test "a phase never ends after its admission and a later phase does not reset it" {
    const admission: Admission = .begin(std.testing.io, 200);
    const long = admission.phase(std.testing.io, 60_000);
    const long_left = long.left(std.testing.io) orelse return error.TestUnexpectedResult;
    try std.testing.expect(long_left <= 200);
    const short = admission.phase(std.testing.io, 50);
    const short_left = short.left(std.testing.io) orelse return error.TestUnexpectedResult;
    try std.testing.expect(short_left <= 50);
    try std.testing.expect(admission.open(std.testing.io));
    std.Io.sleep(std.testing.io, .fromMilliseconds(250), .awake) catch |err| {
        std.log.debug("deadline test sleep: {s}", .{@errorName(err)});
    };
    try std.testing.expect(!admission.open(std.testing.io));
    // A phase begun after the admission ended has no time at all.
    try std.testing.expectEqual(@as(?i32, null), admission.phase(std.testing.io, 10_000).left(std.testing.io));
    try std.testing.expectEqual(@as(?i32, null), long.left(std.testing.io));
}

test "an exhausted admission bounds a read that its own phase would still allow" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const ends = try pipe();
    defer ends[0].close(std.testing.io);
    defer ends[1].close(std.testing.io);
    const admission: Admission = .begin(std.testing.io, 100);
    const start = std.Io.Timestamp.now(std.testing.io, .awake);
    try std.testing.expectError(
        error.DeadlineExceeded,
        wire.read(
            wire.Commit,
            std.testing.allocator,
            std.testing.io,
            ends[0],
            admission.phase(std.testing.io, 10_000),
        ),
    );
    const ms = start.untilNow(std.testing.io, .awake).toMilliseconds();
    try std.testing.expect(ms >= 100 and ms < 2000);
}

test "the earlier of two bounds wins either way round" {
    const near = Deadline.after(std.testing.io, 100);
    const far = Deadline.after(std.testing.io, 10_000);
    const nf = near.min(far).left(std.testing.io) orelse return error.TestUnexpectedResult;
    const fn_left = far.min(near).left(std.testing.io) orelse return error.TestUnexpectedResult;
    try std.testing.expect(nf <= 100);
    try std.testing.expect(fn_left <= 100);
}

test "a retained handle reports its own child's exit and times out while it runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try std.process.spawn(
        std.testing.io,
        .{
            .argv = &.{"/bin/cat"},
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        },
    );
    const child_id = child.id orelse return error.TestUnexpectedResult;
    const opened = test_linux.pidfd_open(child_id, 0);
    try std.testing.expectEqual(test_linux.E.SUCCESS, test_linux.errno(opened));
    const handle: test_linux.fd_t = @intCast(opened);
    defer _ = test_linux.close(handle);
    try std.testing.expectError(
        error.DeadlineExceeded,
        Deadline.after(std.testing.io, 100).ended(std.testing.io, handle),
    );
    const stdin = child.stdin orelse return error.TestUnexpectedResult;
    stdin.close(std.testing.io);
    child.stdin = null;
    try Deadline.after(std.testing.io, 5000).ended(std.testing.io, handle);
    try std.testing.expect((try child.wait(std.testing.io)).success());
}

test "huge deadline duration saturates cleanly without integer overflow" {
    const huge = Deadline.after(std.testing.io, std.math.maxInt(u64));
    const remaining = huge.left(std.testing.io) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.math.maxInt(i32), remaining);
    try huge.live(std.testing.io);
    const expired: Deadline = .{ .end = std.Io.Timestamp.now(std.testing.io, .awake) };
    try std.testing.expectError(error.DeadlineExceeded, expired.live(std.testing.io));
    const max_end: Deadline = .{ .end = .{ .nanoseconds = std.math.maxInt(i96) } };
    const max_left = max_end.left(std.testing.io) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.math.maxInt(i32), max_left);
}
