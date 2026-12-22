//! The spawned WSL proxy child: who owns it, who reaps it, and when it may
//! be signalled. Every signal and every wait for its exit goes through a
//! pidfd taken from the caller's own spawn while the child was unreaped.
//! Nothing a peer reports, its PID, birth, paths or digests, ever names a
//! process to signal, so a correct copy of another instance's fields
//! cannot end that instance.
const builtin = @import("builtin");
const std = @import("std");

const test_deadline = @import("deadline.zig");
const test_provider = @import("provider.zig");
const test_wire = @import("wire.zig");

const linux = std.os.linux;
const Collector = @import("collector.zig").Collector;
const Context = @import("context.zig").Context;
const deadline = @import("deadline.zig");
const provider = @import("provider.zig");
const wire = @import("wire.zig");

pub const Stage = enum { open, committed, reaped, abandoned };

pub const Proxy = struct {
    io: std.Io,
    child: std.process.Child,
    /// The child's pidfd, held until the child is reaped or handed over.
    handle: linux.fd_t,
    collector: Collector,
    reap_ms: u32,
    /// Null only in fixtures that own a bare child; a bridge always has one.
    admission: ?deadline.Admission,
    /// The one reap phase, fixed by the first wait and never restarted, so
    /// a kill after it times out gets only what is left.
    reaping: ?deadline.Deadline = null,
    stage: Stage = .open,

    pub fn spawn(context: Context, executable: []const u8, reap_ms: u32, admission: deadline.Admission) !Proxy {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        try reapable();
        const base = context.source;
        const child = try std.process.spawn(
            base.io,
            .{
                .argv = &.{ executable, "--internal-host-move" },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .inherit_files = context.authorities,
                .inherit_dirs = &.{ base.dir, context.target.dir },
            },
        );
        return own(base.io, child, reap_ms, admission);
    }

    /// Take a child this caller has just spawned and not reaped, before it
    /// has been sent anything. Without a pidfd and a collector the child is
    /// killed and reaped here, and the move is refused.
    pub fn own(io: std.Io, spawned: std.process.Child, reap_ms: u32, admission: ?deadline.Admission) !Proxy {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        var child = spawned;
        const opened = linux.pidfd_open(child.id orelse return error.ProcessHandleUnavailable, 0);
        if (linux.errno(opened) != .SUCCESS) {
            // Without a pidfd this child can never be signalled safely, so
            // it is reaped unsignalled once its stdin closes and the move
            // is refused.
            if (child.stdin) |pipe| pipe.close(io);
            child.stdin = null;
            if (child.wait(io)) |_| {} else |err| {
                std.log.warn("history move: failed to reap proxy without pidfd: {t}", .{err});
            }
            return error.ProcessHandleUnavailable;
        }
        const handle: linux.fd_t = @intCast(opened);
        errdefer {
            // The pidfd names the process itself, so this kill cannot
            // reach a recycled PID; an already-dead child answers ESRCH,
            // which the reap below absorbs.
            _ = linux.pidfd_send_signal(handle, .KILL, null, 0);
            if (child.wait(io)) |_| {} else |err| {
                std.log.warn("history move: failed to reap proxy during init cleanup: {t}", .{err});
            }
            _ = linux.close(handle);
        }
        const collector = try Collector.start(io);
        return .{
            .io = io,
            .child = child,
            .handle = handle,
            .collector = collector,
            .reap_ms = reap_ms,
            .admission = admission,
        };
    }

    /// The request and COMMIT together fit an empty pipe, so neither write
    /// can wait on a stalled reader.
    pub fn fits(self: *const Proxy) !void {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        const size = linux.fcntl(self.child.stdin.?.handle, linux.F.GETPIPE_SZ, 0);
        if (linux.errno(size) != .SUCCESS or size < wire.pipe_bytes) return error.PipeTooSmall;
    }

    /// From here a COMMIT may reach the peer, so the child is never killed.
    pub fn commit(self: *Proxy, allocator: std.mem.Allocator, value: wire.Commit) !void {
        self.stage = .committed;
        try wire.write(allocator, self.io, self.child.stdin.?, value);
        self.shut();
    }

    /// Wait out the reap bound, inside the admission. Null leaves the child
    /// running and unreaped, still this caller's own.
    pub fn reap(self: *Proxy) ?std.process.Child.Term {
        if (builtin.os.tag != .linux) return null;
        if (self.stage == .reaped or self.stage == .abandoned) return null;
        self.shut();
        if (self.child.id == null) {
            self.drop(.abandoned);
            return null;
        }
        const bound = self.reaping orelse if (self.admission) |whole|
            whole.phase(self.io, self.reap_ms)
        else
            deadline.Deadline.after(self.io, self.reap_ms);
        self.reaping = bound;
        bound.ended(self.io, self.handle) catch return null;
        const term = self.child.wait(self.io) catch {
            // wait cleans up id and pipes on failure too. That identity
            // is no longer owned and must never be polled or signalled.
            if (self.child.id == null) self.drop(.abandoned);
            return null;
        };
        self.drop(.reaped);
        return term;
    }

    /// Settle whatever is still owned. Before COMMIT the closed input means
    /// no COMMIT can arrive, so the child never outlives the caller: half
    /// the reap phase to end on its own, then the kill through its pidfd
    /// and the rest of the phase to reap it. After COMMIT it is never
    /// killed: it keeps its inherited gates and leases for as long as its
    /// peer can still rename. It is continued first, so a child that was
    /// only stopped can end inside the bound. Either child still running
    /// then goes to the collector, which reaps it whenever it ends, so
    /// neither outlives this caller as a zombie.
    pub fn close(self: *Proxy) void {
        if (builtin.os.tag != .linux) return;
        if (self.stage == .reaped or self.stage == .abandoned) return;
        self.shut();
        if (self.stage != .open) {
            self.signal(.CONT);
            if (self.reap() != null or self.stage == .abandoned) return;
            return self.abandon();
        }
        if (self.wait(self.reap_ms / 2)) return;
        self.signal(.KILL);
        if (self.wait(self.reap_ms - self.reap_ms / 2)) return;
        self.abandon();
    }

    /// The child's running executable must still be the binary the caller
    /// verified: /proc/<pid>/exe resolves to the inode the process actually
    /// runs from, so a swap on disk between the disk check and the spawn
    /// cannot pass for the peer. This is what makes the digest a
    /// capability, not a claim about a path. A Windows PE binary is only
    /// checked for what it is on disk: driven through WSL interop its
    /// /proc entry resolves to the interop launcher, never to the exe, so
    /// there the digest degrades honestly to the disk check.
    pub fn verifyExecutable(self: *const Proxy, executable: []const u8, expected: [32]u8) !void {
        if (builtin.os.tag != .linux) return error.OperationUnsupported;
        if (try provider.pe(self.io, executable)) return;
        const pid = self.child.id orelse return error.ProcessHandleUnavailable;
        var path_buffer: [32]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "/proc/{d}/exe",
            .{
                pid,
            },
        ) catch return error.ProcessHandleUnavailable;
        const file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        var bytes: [8192]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const count = try file.readPositionalAll(self.io, &bytes, offset);
            if (count == 0) break;
            hash.update(bytes[0..count]);
            offset += count;
        }
        if (!std.mem.eql(u8, &hash.finalResult(), &expected)) return error.PeerDigestMismatch;
    }

    /// One bounded wait for the child to end, then reap it. False leaves it
    /// owned with the bound only spent, never restarted.
    fn wait(self: *Proxy, ms: u32) bool {
        if (self.child.id == null) {
            self.drop(.abandoned);
            return true;
        }
        const bound = if (self.admission) |whole| whole.phase(self.io, ms) else deadline.Deadline.after(self.io, ms);
        bound.ended(self.io, self.handle) catch return false;
        _ = self.child.wait(self.io) catch {
            // wait cleans up id and pipes on failure too. That identity
            // is no longer owned and must never be polled or signalled.
            if (self.child.id == null) self.drop(.abandoned);
            return false;
        };
        self.drop(.reaped);
        return true;
    }

    fn abandon(self: *Proxy) void {
        if (self.child.stdout) |pipe| pipe.close(self.io);
        self.child.stdout = null;
        self.child.id = null;
        self.collector.adopt(self.handle);
        self.handle = -1;
        self.stage = .abandoned;
    }

    fn signal(self: *const Proxy, sig: linux.SIG) void {
        _ = linux.pidfd_send_signal(self.handle, sig, null, 0);
    }

    fn drop(self: *Proxy, stage: Stage) void {
        _ = linux.close(self.handle);
        self.handle = -1;
        self.collector.release();
        self.stage = stage;
    }

    fn shut(self: *Proxy) void {
        if (self.child.stdin) |pipe| pipe.close(self.io);
        self.child.stdin = null;
    }
};

/// A child the kernel reaps by itself frees its PID while the caller still
/// means it, before its pidfd can be taken. A caller that ignores SIGCHLD,
/// or asks not to wait for children, is refused.
fn reapable() !void {
    var old: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.CHLD, null, &old)) != .SUCCESS) return error.Unexpected;
    if (old.handler.handler == linux.SIG.IGN or old.flags & linux.SA.NOCLDWAIT != 0) return error.ChildReapingDisabled;
}

const proxy = @This();

const test_linux = std.os.linux;

fn spawn(argv: []const []const u8) !std.process.Child {
    return std.process.spawn(std.testing.io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
}

fn start(argv: []const []const u8) !Proxy {
    return Proxy.own(std.testing.io, try spawn(argv), 300, null);
}

fn commit() test_wire.Commit {
    return .{
        .version = test_wire.version,
        .nonce = @splat('c'),
        .operation = @splat('d'),
        .proof = .{
            .anchor = test_wire.digest("a"),
            .note = test_wire.digest("n"),
        },
        .commit = true,
    };
}

fn alive(pid: i32) bool {
    var info: test_linux.siginfo_t = undefined;
    info.fields.common.first.piduid.pid = 0;
    return test_linux.errno(test_linux.waitid(
        .PID,
        pid,
        &info,
        test_linux.W.EXITED | test_linux.W.NOHANG | test_linux.W.NOWAIT,
        null,
    )) == .SUCCESS and info.fields.common.first.piduid.pid == 0;
}

/// True once `pid` is no longer this process's child: its owner reaped it.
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

/// The process state letter from /proc, or null once `pid` is gone.
fn state(pid: i32) ?u8 {
    var path: [32]u8 = undefined;
    var bytes: [512]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(
        std.testing.io,
        std.fmt.bufPrint(
            &path,
            "/proc/{d}/stat",
            .{pid},
        ) catch return null,
        &bytes,
    ) catch return null;
    const end = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    return if (end + 2 < text.len) text[end + 2] else null;
}

fn becomes(pid: i32, letter: u8) bool {
    for (0..300) |_| {
        if (state(pid) == letter) return true;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch return false;
    }
    return false;
}

test "the running child's executable digest is a capability, not a path claim" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // System cat may be a symlink or share its inode with other applets.
    // The test_provider requires a regular, single-link executable capability.
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = buffer[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, "/bin/cat", &buffer)];
    try std.Io.Dir.cwd().copyFile(source, temp.dir, "cat", std.testing.io, .{ .replace = false });
    const executable = buffer[0..try temp.dir.realPathFile(std.testing.io, "cat", &buffer)];
    var child = try Proxy.own(std.testing.io, try std.process.spawn(std.testing.io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = executable } },
        // Preserve applet dispatch when cat names a multicall executable.
        .argv = &.{"cat"},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }), 300, null);
    defer child.close();
    try child.fits();
    const expected = try test_provider.digest(std.testing.io, executable);
    try child.verifyExecutable(executable, expected);
    var wrong: [32]u8 = expected;
    wrong[0] ^= 0xff;
    try std.testing.expectError(error.PeerDigestMismatch, child.verifyExecutable(executable, wrong));
    try std.testing.expect(child.reap().?.success());
}

test "a child that ends with its input is reaped inside the bound unsignalled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{"/bin/cat"});
    try child.fits();
    try std.testing.expect(child.reap().?.success());
    child.close();
    try std.testing.expectEqual(Stage.reaped, child.stage);
    try std.testing.expectEqual(@as(test_linux.fd_t, -1), child.handle);
}

test "before COMMIT a child that outlives the bound is killed inside it and leaves no zombie" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{ "/bin/sleep", "600" });
    const pid = child.child.id.?;
    const begun = std.Io.Timestamp.now(std.testing.io, .awake);
    child.close();
    // Half the reap phase, then the kill and the rest of it to reap.
    try std.testing.expect(begun.untilNow(std.testing.io, .awake).toMilliseconds() < 1000);
    try std.testing.expectEqual(Stage.reaped, child.stage);
    try std.testing.expect(collected(pid));
}

test "a child that ends while the one reap bound still runs is reaped by the caller" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try Proxy.own(std.testing.io, try spawn(&.{ "/bin/sleep", "0.1" }), 2_000, null);
    child.close();
    try std.testing.expectEqual(Stage.reaped, child.stage);
}

test "before COMMIT a stopped child is killed through its handle and leaves no zombie" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{ "/bin/sleep", "600" });
    const pid = child.child.id.?;
    // The fixture is this test's own unreaped child.
    _ = test_linux.kill(pid, .STOP);
    try std.testing.expect(becomes(pid, 'T'));
    child.close();
    try std.testing.expectEqual(Stage.reaped, child.stage);
    try std.testing.expect(collected(pid));
}

test "after COMMIT a child that outlives the bound is left running, never killed, and reaped once it ends" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{ "/bin/sleep", "600" });
    const pid = child.child.id.?;
    try child.commit(std.testing.allocator, commit());
    const begun = std.Io.Timestamp.now(std.testing.io, .awake);
    try std.testing.expectEqual(@as(?std.process.Child.Term, null), child.reap());
    child.close();
    try std.testing.expect(begun.untilNow(std.testing.io, .awake).toMilliseconds() < 3000);
    try std.testing.expectEqual(Stage.abandoned, child.stage);
    try std.testing.expectEqual(@as(?std.process.Child.Id, null), child.child.id);
    try std.testing.expectEqual(@as(test_linux.fd_t, -1), child.handle);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(200), .awake);
    try std.testing.expect(alive(pid));
    // The fixture is this test's own child; its collector, not the test, reaps it.
    _ = test_linux.kill(pid, .KILL);
    try std.testing.expect(collected(pid));
}

test "after COMMIT a stopped child is continued and reaped inside the bound without a kill" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{"/bin/cat"});
    const pid = child.child.id.?;
    // The fixture is this test's own unreaped child.
    _ = test_linux.kill(pid, .STOP);
    try std.testing.expect(becomes(pid, 'T'));
    try child.commit(std.testing.allocator, commit());
    try std.testing.expectEqual(@as(?u8, 'T'), state(pid));
    // Continued, cat reads the end of its input and exits by itself.
    child.close();
    try std.testing.expectEqual(Stage.reaped, child.stage);
    try std.testing.expect(collected(pid));
}

test "after COMMIT a child stopped through the whole reap bound is continued by its collector" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{"/bin/cat"});
    const pid = child.child.id.?;
    // The fixture is this test's own unreaped child.
    _ = test_linux.kill(pid, .STOP);
    try std.testing.expect(becomes(pid, 'T'));
    try child.commit(std.testing.allocator, commit());
    try std.testing.expectEqual(@as(?std.process.Child.Term, null), child.reap());
    try std.testing.expectEqual(@as(?u8, 'T'), state(pid));
    // The bound is spent: close continues it and hands it over unkilled.
    child.close();
    try std.testing.expectEqual(Stage.abandoned, child.stage);
    try std.testing.expect(collected(pid));
}

test "an abandoned child stopped later is continued by its collector and never killed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{ "/bin/sleep", "600" });
    const pid = child.child.id.?;
    try child.commit(std.testing.allocator, commit());
    child.close();
    try std.testing.expectEqual(Stage.abandoned, child.stage);
    // The fixture is this test's own child.
    _ = test_linux.kill(pid, .STOP);
    try std.testing.expect(becomes(pid, 'S'));
    _ = test_linux.kill(pid, .KILL);
    try std.testing.expect(collected(pid));
}

test "an exhausted admission leaves no reap time and still leaves no zombie" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const spent: test_deadline.Admission = .begin(std.testing.io, 0);
    var killed = try Proxy.own(std.testing.io, try spawn(&.{ "/bin/sleep", "600" }), 2_000, spent);
    const killed_pid = killed.child.id.?;
    const begun = std.Io.Timestamp.now(std.testing.io, .awake);
    killed.close();
    try std.testing.expect(begun.untilNow(std.testing.io, .awake).toMilliseconds() < 1000);
    try std.testing.expectEqual(Stage.abandoned, killed.stage);
    try std.testing.expect(collected(killed_pid));
    var committed = try Proxy.own(std.testing.io, try spawn(&.{ "/bin/sleep", "600" }), 2_000, spent);
    const committed_pid = committed.child.id.?;
    try committed.commit(std.testing.allocator, commit());
    committed.close();
    try std.testing.expectEqual(Stage.abandoned, committed.stage);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(200), .awake);
    try std.testing.expect(alive(committed_pid));
    _ = test_linux.kill(committed_pid, .KILL);
    try std.testing.expect(collected(committed_pid));
}

test "closing a proxy signals only its own child, never a bystander" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var bystander = try spawn(&.{ "/bin/sleep", "600" });
    const other = bystander.id.?;
    var child = try start(&.{ "/bin/sleep", "600" });
    const pid = child.child.id.?;
    child.close();
    try std.testing.expect(collected(pid));
    try std.testing.expect(alive(other));
    // The bystander is this test's own unreaped child.
    _ = test_linux.kill(other, .KILL);
    _ = try bystander.wait(std.testing.io);
}

fn failedWait(userdata: ?*anyopaque, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    // Exercise the real wait cleanup, then inject its documented error.
    _ = try std.testing.io.vtable.childWait(userdata, child);
    return error.Canceled;
}

test "failed wait drops child ownership before close or another reap" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{"/bin/true"});
    defer child.close();
    var vtable = std.testing.io.vtable.*;
    vtable.childWait = failedWait;
    child.io.vtable = &vtable;
    try std.testing.expectEqual(@as(?std.process.Child.Term, null), child.reap());
    try std.testing.expectEqual(@as(?std.process.Child.Id, null), child.child.id);
    child.close();
    try std.testing.expectEqual(Stage.abandoned, child.stage);
    try std.testing.expectEqual(@as(?std.process.Child.Term, null), child.reap());
    try std.testing.expect(child.child.stdin == null and child.child.stdout == null);
}

test "insufficient request pipe capacity is rejected before use" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var child = try start(&.{"/bin/cat"});
    defer child.close();
    const size = test_linux.fcntl(child.child.stdin.?.handle, test_linux.F.SETPIPE_SZ, 4096);
    try std.testing.expectEqual(test_linux.E.SUCCESS, test_linux.errno(size));
    try std.testing.expectError(error.PipeTooSmall, child.fits());
    try std.testing.expectEqual(Stage.open, child.stage);
}

test "a caller whose children the kernel reaps by itself is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try proxy.reapable();
    var saved: test_linux.Sigaction = undefined;
    try std.testing.expectEqual(test_linux.E.SUCCESS, test_linux.errno(test_linux.sigaction(.CHLD, null, &saved)));
    defer _ = test_linux.sigaction(.CHLD, &saved, null);
    var ignored = saved;
    ignored.handler.handler = test_linux.SIG.IGN;
    _ = test_linux.sigaction(.CHLD, &ignored, null);
    try std.testing.expectError(error.ChildReapingDisabled, proxy.reapable());
    var unwaited = saved;
    unwaited.flags |= test_linux.SA.NOCLDWAIT;
    _ = test_linux.sigaction(.CHLD, &unwaited, null);
    try std.testing.expectError(error.ChildReapingDisabled, proxy.reapable());
    _ = test_linux.sigaction(.CHLD, &saved, null);
    try proxy.reapable();
}
