//! The owner of a proxy child its caller has to let go. It starts with the
//! proxy, before the child is sent anything, so no operation is admitted
//! without an owner for the child and a failure to start one refuses the
//! exchange before it begins. It parks until the caller either reaps the
//! child itself or hands it over.
const builtin = @import("builtin");
const std = @import("std");

const linux = std.os.linux;

const Shared = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    /// Written once before `event` is set; -1 means released.
    handle: linux.fd_t = -1,
};

pub const Collector = struct {
    shared: *Shared,

    pub fn start(io: std.Io) !Collector {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        const shared = try std.heap.page_allocator.create(Shared);
        errdefer std.heap.page_allocator.destroy(shared);
        shared.* = .{ .io = io };
        const thread = try std.Thread.spawn(.{}, run, .{shared});
        thread.detach();
        return .{ .shared = shared };
    }

    /// The caller reaped its child itself, or never had one: the collector
    /// ends without acting. Neither this nor `adopt` may follow the other.
    pub fn release(self: Collector) void {
        self.shared.handle = -1;
        self.shared.event.set(self.shared.io);
    }

    /// From here the collector owns `handle`, the caller's pidfd of its own
    /// unreaped child, and the child behind it.
    pub fn adopt(self: Collector, handle: linux.fd_t) void {
        self.shared.handle = handle;
        self.shared.event.set(self.shared.io);
    }
};

fn run(shared: *Shared) void {
    shared.event.waitUncancelable(shared.io);
    const handle = shared.handle;
    std.heap.page_allocator.destroy(shared);
    if (handle >= 0) collect(handle);
}

/// Continue the child whenever it stops and reap it the moment it ends, so
/// no zombie holds its place. Continuing releases nothing: the child can
/// only relay what its caller already wrote and then end with its peer. It
/// is never killed. Every signal and wait goes through the pidfd, which
/// names this one process even after its PID is reused.
pub fn collect(handle: linux.fd_t) void {
    defer _ = linux.close(handle);
    while (true) {
        _ = linux.pidfd_send_signal(handle, .CONT, null, 0);
        var info: linux.siginfo_t = undefined;
        switch (linux.errno(linux.waitid(.PIDFD, handle, &info, linux.W.EXITED | linux.W.STOPPED, null))) {
            .SUCCESS => if (info.code != @backingInt(linux.CLD.STOPPED)) return,
            .INTR => {},
            else => return,
        }
    }
}

const test_linux = std.os.linux;

fn test_handle(child: std.process.Child) !test_linux.fd_t {
    const opened = test_linux.pidfd_open(child.id.?, 0);
    try std.testing.expectEqual(test_linux.E.SUCCESS, test_linux.errno(opened));
    return @intCast(opened);
}

fn collected(pid: i32) bool {
    var info: test_linux.siginfo_t = undefined;
    for (0..300) |_| {
        if (test_linux.errno(test_linux.waitid(
            .PID,
            pid,
            &info,
            test_linux.W.EXITED | test_linux.W.NOHANG | test_linux.W.NOWAIT,
            null,
        )) == .CHILD) return true;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch return false;
    }
    return false;
}

test "a released collector ends without touching the caller's child" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try std.process.spawn(
        std.testing.io,
        .{
            .argv = &.{"/bin/true"},
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        },
    );
    const collector = try Collector.start(std.testing.io);
    collector.release();
    try std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake);
    // Still the caller's to reap: the collector never waited on it.
    try std.testing.expect((try child.wait(std.testing.io)).success());
}

test "an adopted child is continued while stopped and reaped once it ends" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const child = try std.process.spawn(
        std.testing.io,
        .{
            .argv = &.{ "/bin/sleep", "0.2" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        },
    );
    const pid = child.id.?;
    // The fixture is this test's own unreaped child.
    _ = test_linux.kill(pid, .STOP);
    const collector = try Collector.start(std.testing.io);
    collector.adopt(try test_handle(child));
    try std.testing.expect(collected(pid));
}
