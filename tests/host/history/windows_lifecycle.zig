//! Native Windows subprocess lifecycle proofs: LockFileEx across suspension
//! and hard termination, FILE_FLAG_DELETE_ON_CLOSE crash hygiene, same-FS and
//! stay-pointer Keep protection, NTFS directory junction refusal, and console
//! CTRL cleanup within the bounded window.
const builtin = @import("builtin");
const std = @import("std");
const ra8 = @import("ra8");
const history = ra8.host.history;
const win32 = ra8.host.win32;
const test_paths = @import("test_paths");

const io = std.testing.io;
const allocator = std.testing.allocator;

const Roots = struct {
    tmp: std.testing.TmpDir,
    root_path: [:0]u8,
    cache_path: []u8,
    kept_path: []u8,
    cache: history.base.Base,
    kept: history.base.Base,

    fn init() !Roots {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(root_path);
        const cache_path = try std.fs.path.join(allocator, &.{ root_path, "cache" });
        errdefer allocator.free(cache_path);
        const kept_path = try std.fs.path.join(allocator, &.{ root_path, "kept" });
        errdefer allocator.free(kept_path);
        var cache = try history.base.Base.open(allocator, io, cache_path, .cache);
        errdefer cache.close();
        var kept = try history.base.Base.open(allocator, io, kept_path, .kept);
        errdefer kept.close();
        return .{
            .tmp = tmp,
            .root_path = root_path,
            .cache_path = cache_path,
            .kept_path = kept_path,
            .cache = cache,
            .kept = kept,
        };
    }

    fn deinit(self: *Roots) void {
        self.kept.close();
        self.cache.close();
        self.tmp.cleanup();
        allocator.free(self.kept_path);
        allocator.free(self.cache_path);
        allocator.free(self.root_path);
    }
};

const WinPeer = if (builtin.os.tag == .windows) struct {
    child: std.process.Child,
    id: history.name.Id = @splat('0'),
    reaped: bool = false,

    fn formatCommand(cache_path: []const u8, scenario: []const u8, id_char: u8, kept_path: ?[]const u8) ![:0]u16 {
        const id_slice: [1]u8 = .{id_char};
        const command = if (kept_path) |kept|
            try std.fmt.allocPrint(
                allocator,
                "\"{s}\" \"{s}\" \"{s}\" \"{s}\" \"{s}\"",
                .{ test_paths.host_lifecycle_peer, cache_path, scenario, &id_slice, kept },
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "\"{s}\" \"{s}\" \"{s}\" \"{s}\"",
                .{ test_paths.host_lifecycle_peer, cache_path, scenario, &id_slice },
            );
        defer allocator.free(command);
        return std.unicode.utf8ToUtf16LeAllocZ(allocator, command);
    }

    fn spawn(
        cache_path: []const u8,
        scenario: []const u8,
        id_char: u8,
        kept_path: ?[]const u8,
        new_console: bool,
    ) !WinPeer {
        const wide = try formatCommand(cache_path, scenario, id_char, kept_path);
        defer allocator.free(wide);

        const in_pipe = try ra8.host.pipe_pair.create(.{});
        var in_r_open = true;
        defer if (in_r_open) ra8.host.read.close(in_pipe[0]);
        var in_w_owned = true;
        errdefer if (in_w_owned) ra8.host.read.close(in_pipe[1]);

        const out_pipe = try ra8.host.pipe_pair.create(.{});
        var out_r_owned = true;
        errdefer if (out_r_owned) ra8.host.read.close(out_pipe[0]);
        var out_w_open = true;
        defer if (out_w_open) ra8.host.read.close(out_pipe[1]);

        try std.testing.expect(win32.SetHandleInformation(in_pipe[0], 1, 1).toBool());
        try std.testing.expect(win32.SetHandleInformation(out_pipe[1], 1, 1).toBool());

        var startup: std.os.windows.STARTUPINFOW = std.mem.zeroes(std.os.windows.STARTUPINFOW);
        startup.cb = @sizeOf(@TypeOf(startup));
        startup.dwFlags = std.os.windows.STARTF_USESTDHANDLES | std.os.windows.STARTF_USESHOWWINDOW;
        startup.wShowWindow = 0;
        startup.hStdInput = in_pipe[0];
        startup.hStdOutput = out_pipe[1];
        startup.hStdError = out_pipe[1];

        const flags: std.os.windows.CreateProcessFlags = if (new_console)
            .{ .create_new_console = true, .create_new_process_group = true }
        else
            .{};
        var info: win32.ProcessInfo = undefined;
        const ok = win32.CreateProcessW(
            null,
            wide,
            null,
            null,
            .TRUE,
            @bitCast(flags),
            null,
            null,
            &startup,
            &info,
        );
        try std.testing.expect(ok.toBool());

        ra8.host.read.close(in_pipe[0]);
        in_r_open = false;
        ra8.host.read.close(out_pipe[1]);
        out_w_open = false;

        const child: std.process.Child = .{
            .id = info.process,
            .thread_handle = info.thread,
            .stdin = .{ .handle = in_pipe[1], .flags = .{ .nonblocking = false } },
            .stdout = .{ .handle = out_pipe[0], .flags = .{ .nonblocking = false } },
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        in_w_owned = false;
        out_r_owned = false;
        return .{ .child = child };
    }

    fn takeId(self: *WinPeer) !void {
        var line: [history.name.id_len + 1]u8 = undefined;
        try readExact(self.child.stdout.?, &line);
        try std.testing.expectEqual(@as(u8, '\n'), line[line.len - 1]);
        self.id = line[0..history.name.id_len].*;
    }

    fn takeOutcome(self: *WinPeer) !history.session.Outcome {
        var line: [16]u8 = undefined;
        var got: usize = 0;
        while (got < line.len) {
            var one: [1]u8 = undefined;
            var slices = [_][]u8{&one};
            const n = try self.child.stdout.?.readStreaming(io, &slices);
            if (n == 0) break;
            line[got] = one[0];
            got += 1;
            if (one[0] == '\n') break;
        }
        try std.testing.expect(got > 0 and line[got - 1] == '\n');
        const trimmed = std.mem.trim(u8, line[0 .. got - 1], "\r ");
        return std.meta.stringToEnum(history.session.Outcome, trimmed) orelse error.BadOutcomeLine;
    }

    fn suspendMain(self: *WinPeer) !void {
        try std.testing.expect(win32.SuspendThread(self.child.thread_handle) != std.math.maxInt(u32));
    }

    fn resumeMain(self: *WinPeer) !void {
        try std.testing.expect(win32.ResumeThread(self.child.thread_handle) != std.math.maxInt(u32));
    }

    fn terminate(self: *WinPeer, code: u32) !void {
        try std.testing.expect(win32.TerminateProcess(self.child.id.?, code).toBool());
    }

    fn sendCtrlBreak(self: *WinPeer) !void {
        const pid = win32.GetProcessId(self.child.id.?);
        try std.testing.expect(pid != 0);
        _ = win32.FreeConsole();
        try std.testing.expect(win32.AttachConsole(pid).toBool());
        defer {
            _ = win32.FreeConsole();
            _ = win32.AttachConsole(std.math.maxInt(u32));
        }
        try std.testing.expect(win32.GenerateConsoleCtrlEvent(1, pid).toBool());
    }

    fn waitExit(self: *WinPeer) !std.process.Child.Term {
        if (self.child.stdin) |stdin| {
            stdin.close(io);
            self.child.stdin = null;
        }
        self.reaped = true;
        return self.child.wait(io);
    }

    fn deinit(self: *WinPeer) void {
        if (!self.reaped) {
            if (self.child.id) |handle| {
                _ = win32.TerminateProcess(handle, 1);
                _ = self.child.wait(io) catch {};
            }
        }
    }
} else struct {};

fn readExact(file: std.Io.File, out: []u8) !void {
    var got: usize = 0;
    while (got < out.len) {
        var slices = [_][]u8{out[got..]};
        const n = try file.readStreaming(io, &slices);
        if (n == 0) return error.PeerEnded;
        got += n;
    }
}

fn cacheEntryCount(dir: std.Io.Dir) !usize {
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, history.layout.root.marker)) continue;
        if (std.mem.eql(u8, entry.name, history.layout.root.gate)) continue;
        if (std.mem.eql(u8, entry.name, history.layout.root.tag)) continue;
        count += 1;
    }
    return count;
}

test "Windows subprocess LockFileEx survives suspension and crash sweep leaves zero ephemeral bytes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var roots = try Roots.init();
    defer roots.deinit();

    var peer = try WinPeer.spawn(roots.cache_path, "scratch", 'a', null, false);
    defer peer.deinit();
    try peer.takeId();

    try std.testing.expectEqual(history.lock.State.held, history.lock.probe(io, roots.cache.dir, &peer.id));
    var session_dir = try roots.cache.dir.openDir(io, &peer.id, .{ .iterate = true });
    try session_dir.access(io, "scratch/temp-0", .{});
    try session_dir.access(io, "frames/frame-0", .{});
    session_dir.close(io);

    try peer.suspendMain();
    try std.testing.expectEqual(history.lock.State.held, history.lock.probe(io, roots.cache.dir, &peer.id));
    const while_suspended = try history.sweep.run(&roots.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), while_suspended.removed);
    try std.testing.expectEqual(@as(u64, 1), while_suspended.protected);
    try roots.cache.owns(&peer.id);

    try peer.resumeMain();
    try peer.terminate(9);
    const term = try peer.waitExit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 9 }, term);

    var after_crash = try roots.cache.dir.openDir(io, &peer.id, .{ .iterate = true });
    try std.testing.expectError(error.FileNotFound, after_crash.access(io, "scratch/temp-0", .{}));
    try std.testing.expectError(error.FileNotFound, after_crash.access(io, "frames/frame-0", .{}));
    after_crash.close(io);

    try std.testing.expectEqual(history.lock.State.free, history.lock.probe(io, roots.cache.dir, &peer.id));
    const swept = try history.sweep.run(&roots.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 1), swept.removed);
    try std.testing.expectEqual(@as(u64, 0), swept.protected);
    try std.testing.expectEqual(@as(usize, 0), try cacheEntryCount(roots.cache.dir));
}

test "Windows subprocess Keep moves same-FS, points stay, and sweep protects kept and foreign sessions" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var roots = try Roots.init();
    defer roots.deinit();

    var moved_peer = try WinPeer.spawn(roots.cache_path, "keep", 'b', roots.kept_path, false);
    defer moved_peer.deinit();
    try moved_peer.takeId();
    try std.testing.expectEqual(history.session.Outcome.moved, try moved_peer.takeOutcome());
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try moved_peer.waitExit());
    try std.testing.expectError(error.NotFound, roots.cache.owns(&moved_peer.id));
    try roots.kept.owns(&moved_peer.id);
    var reopened = try history.session.Session.reopen(&roots.kept, moved_peer.id);
    try std.testing.expect(reopened.kept);
    try std.testing.expectEqual(history.session.Outcome.left, try reopened.close(null, .stay));

    var stay_peer = try WinPeer.spawn(roots.cache_path, "keep_stay", 'c', roots.kept_path, false);
    defer stay_peer.deinit();
    try stay_peer.takeId();
    try std.testing.expectEqual(history.session.Outcome.pointed, try stay_peer.takeOutcome());
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try stay_peer.waitExit());
    try roots.cache.owns(&stay_peer.id);

    const expected_ptr = try roots.cache.pathOf(allocator, &stay_peer.id);
    defer allocator.free(expected_ptr);
    var ptr_name: history.name.Buffer = undefined;
    var ptr_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ptr_text = try roots.kept.dir.readFile(io, history.name.pointer(&ptr_name, &stay_peer.id), &ptr_buf);
    try std.testing.expectEqualStrings(expected_ptr, ptr_text);

    var remote = try history.session.Session.create(&roots.cache, .{ .id = @splat('d') });
    try remote.dir.deleteFile(io, history.layout.files.owner);
    try history.owner.write(io, remote.dir, .{ .host = "foreign-windows-host", .pid = 0 });
    remote.dir.close(io);
    remote.lock.close(io);

    const report = try history.sweep.run(&roots.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), report.removed);
    try std.testing.expectEqual(@as(u64, 1), report.protected);
    try std.testing.expectEqual(@as(u64, 1), report.other_hosts);
    try roots.cache.owns(&stay_peer.id);
    try roots.cache.owns(&remote.id);
}

test "Windows NTFS directory junction reparse point is refused by owns and untouched by sweep" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var roots = try Roots.init();
    defer roots.deinit();

    try roots.tmp.dir.createDir(io, "outside", history.layout.directory_permissions);
    var outside_dir = try roots.tmp.dir.openDir(io, "outside", .{ .iterate = true });
    defer outside_dir.close(io);
    try outside_dir.writeFile(io, .{ .sub_path = "sentinel", .data = "preserved-outside" });
    const outside_path = try std.fs.path.join(allocator, &.{ roots.root_path, "outside" });
    defer allocator.free(outside_path);

    const junction_id: history.name.Id = @splat('e');
    const junction_path = try std.fs.path.join(allocator, &.{ roots.cache_path, &junction_id });
    defer allocator.free(junction_path);

    const mk = try std.process.run(allocator, io, .{
        .argv = &.{ "cmd.exe", "/c", "mklink", "/J", junction_path, outside_path },
    });
    defer allocator.free(mk.stdout);
    defer allocator.free(mk.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, mk.term);
    defer roots.cache.dir.deleteDir(io, &junction_id) catch {};

    try std.testing.expectError(error.OutsideRoot, roots.cache.owns(&junction_id));
    const report = try history.sweep.run(&roots.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), report.removed);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("preserved-outside", try outside_dir.readFile(io, "sentinel", &buf));
}

test "Windows subprocess console CTRL event cleans up ephemeral session within 4s" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var roots = try Roots.init();
    defer roots.deinit();

    var peer = try WinPeer.spawn(roots.cache_path, "hangup", 'f', null, true);
    defer peer.deinit();
    try peer.takeId();
    try std.testing.expectEqual(history.lock.State.held, history.lock.probe(io, roots.cache.dir, &peer.id));

    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try peer.sendCtrlBreak();
    try std.testing.expectEqual(history.session.Outcome.deleted, try peer.takeOutcome());
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try peer.waitExit());
    const elapsed = std.Io.Timestamp.now(io, .awake).toMilliseconds() - start;

    try std.testing.expect(elapsed <= 4000);
    const swept = try history.sweep.run(&roots.cache, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), swept.removed);
    try std.testing.expectEqual(@as(usize, 0), try cacheEntryCount(roots.cache.dir));
}
