const builtin = @import("builtin");
const std = @import("std");
const ra8 = @import("ra8");
const history = ra8.host.history;
const win32 = ra8.host.win32;
const test_paths = @import("test_paths");

const io = std.testing.io;
const gpa = std.testing.allocator;

test "Windows write-through publication preserves an existing winner and exposes complete bytes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "source", .data = "complete object" });
    var source = try temp.dir.openFile(io, "source", .{ .mode = .read_write });
    try source.sync(io);
    defer source.close(io);
    try history.move.windows.publish(gpa, io, temp.dir, "source", "target");
    try std.testing.expectError(error.FileNotFound, temp.dir.statFile(io, "source", .{}));
    const final = try temp.dir.openFile(io, "target", .{ .mode = .read_write });
    defer final.close(io);
    var bytes: [15]u8 = undefined;
    try std.testing.expectEqual(bytes.len, try final.readPositionalAll(io, &bytes, 0));
    try std.testing.expectEqualStrings("complete object", &bytes);
    try final.sync(io);
    try temp.dir.writeFile(io, .{ .sub_path = "loser", .data = "different" });
    try std.testing.expectError(error.PathAlreadyExists, history.move.windows.publish(gpa, io, temp.dir, "loser", "target"));
    try std.testing.expectEqual(bytes.len, try final.readPositionalAll(io, &bytes, 0));
    try std.testing.expectEqualStrings("complete object", &bytes);
    try std.testing.expectEqual(@as(u64, 9), (try temp.dir.statFile(io, "loser", .{})).size);
}

const MovePeer = if (builtin.os.tag == .windows) struct {
    child: std.process.Child,
    reaped: bool = false,

    fn spawn() !MovePeer {
        const cmd = try std.fmt.allocPrint(gpa, "\"{s}\" --internal-host-move", .{test_paths.host_move_peer});
        defer gpa.free(cmd);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, cmd);
        defer gpa.free(wide);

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

        var info: win32.ProcessInfo = undefined;
        try std.testing.expect(win32.CreateProcessW(null, wide, null, null, .TRUE, 0, null, null, &startup, &info).toBool());
        ra8.host.read.close(in_pipe[0]);
        in_r_open = false;
        ra8.host.read.close(out_pipe[1]);
        out_w_open = false;

        in_w_owned = false;
        out_r_owned = false;
        return .{ .child = .{
            .id = info.process,
            .thread_handle = info.thread,
            .stdin = .{ .handle = in_pipe[1], .flags = .{ .nonblocking = false } },
            .stdout = .{ .handle = out_pipe[0], .flags = .{ .nonblocking = false } },
            .stderr = null,
            .request_resource_usage_statistics = false,
        } };
    }

    fn waitExit(self: *MovePeer) !std.process.Child.Term {
        if (self.child.stdin) |stdin| {
            stdin.close(io);
            self.child.stdin = null;
        }
        self.reaped = true;
        return self.child.wait(io);
    }

    fn deinit(self: *MovePeer) void {
        if (!self.reaped) {
            if (self.child.id) |handle| {
                _ = win32.TerminateProcess(handle, 1);
                _ = self.child.wait(io) catch {};
            }
        }
    }
} else struct {};

fn toMntPath(win_path: []const u8) ![]u8 {
    try std.testing.expect(win_path.len >= 3 and win_path[1] == ':' and win_path[2] == '\\');
    const out = try gpa.alloc(u8, win_path.len + 4);
    @memcpy(out[0..5], "/mnt/");
    out[5] = std.ascii.toLower(win_path[0]);
    for (win_path[2..], 6..) |c, i| {
        out[i] = if (c == '\\') '/' else c;
    }
    return out;
}

const IntentFixture = struct {
    tmp: std.testing.TmpDir,
    root_path: [:0]u8,
    cache_path: []u8,
    cache: history.base.Base,
    id: history.name.Id,
    nonce: history.name.Id,
    operation: history.name.Id,
    target: []u8,
    proof: history.move.wire.Proof,

    fn init(id_char: u8, op_char: u8) !IntentFixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root_path);
        const cache_path = try std.fs.path.join(gpa, &.{ root_path, "cache" });
        errdefer gpa.free(cache_path);
        var cache = try history.base.Base.open(gpa, io, cache_path, .cache);
        errdefer cache.close();

        const id: history.name.Id = @splat(id_char);
        const nonce: history.name.Id = @splat('9');
        const operation: history.name.Id = @splat(op_char);
        var target_buf: history.name.Buffer = undefined;
        const target = try gpa.dupe(u8, history.name.trash(&target_buf, &id));
        errdefer gpa.free(target);

        try cache.dir.createDir(io, &id, history.layout.directory_permissions);
        var src_dir = try cache.dir.openDir(io, &id, .{ .iterate = true });
        defer src_dir.close(io);
        try src_dir.writeFile(io, .{ .sub_path = "payload.txt", .data = "pinned-bytes" });

        const mnt_path = try toMntPath(cache.path);
        defer gpa.free(mnt_path);
        const dummy: history.move.file.State = .{ .device_major = 0, .device_minor = 0, .inode = 1, .links = 1, .kind = .file };
        const rec: history.move.intent.Record = .{
            .nonce = nonce,
            .from_path = mnt_path,
            .to_path = mnt_path,
            .from = &id,
            .to = target,
            .purpose = history.layout.moves.trash,
            .source = dummy,
            .source_root = dummy,
            .target_root = dummy,
            .anchor = dummy,
            .marker = dummy,
        };
        const line = try std.json.Stringify.valueAlloc(gpa, rec, .{});
        defer gpa.free(line);
        var anchor_buf: history.name.Buffer = undefined;
        const anchor_name = try history.move.intent.leaf(&anchor_buf, &id);
        try cache.dir.writeFile(io, .{ .sub_path = anchor_name, .data = line });
        try src_dir.writeFile(io, .{ .sub_path = history.move.intent.note, .data = line });

        const digest = history.move.wire.digest(line);
        return .{
            .tmp = tmp,
            .root_path = root_path,
            .cache_path = cache_path,
            .cache = cache,
            .id = id,
            .nonce = nonce,
            .operation = operation,
            .target = target,
            .proof = .{ .anchor = digest, .note = digest },
        };
    }

    fn request(self: *const IntentFixture, commit_ms: u32) history.move.wire.Request {
        const root: history.move.wire.Root = .{
            .path = self.cache.path,
            .marker = history.layout.root.marker_text,
        };
        return .{
            .version = history.move.wire.version,
            .nonce = self.nonce,
            .operation = self.operation,
            .proof = self.proof,
            .source = root,
            .target = root,
            .from = &self.id,
            .to = self.target,
            .ready_ms = 4000,
            .commit_ms = commit_ms,
            .drain_ms = 2000,
        };
    }

    fn deinit(self: *IntentFixture) void {
        gpa.free(self.target);
        self.cache.close();
        self.tmp.cleanup();
        gpa.free(self.cache_path);
        gpa.free(self.root_path);
    }
};

fn makeJunction(link_path: []const u8, target_path: []const u8) !void {
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link_path, target_path },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
}

test "Windows NtCreateFile DONT_REPARSE pins marked roots, refuses junctions, and RenameEx enforces no-replace" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win_move = history.move.windows;
    try std.testing.expect(win_move.selfPid() != 0);
    const b0 = try win_move.birth(io);
    try std.testing.expect(b0 != 0);
    try std.testing.expectEqual(b0, try win_move.birth(io));

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const cache_path = try std.fs.path.join(gpa, &.{ root_path, "cache" });
    defer gpa.free(cache_path);
    var cache = try history.base.Base.open(gpa, io, cache_path, .cache);
    defer cache.close();

    try std.testing.expectError(error.UnsupportedRoot, win_move.pinRoot(gpa, io, .{ .path = "relative", .marker = history.layout.root.marker_text }));
    try std.testing.expectError(error.Unmarked, win_move.pinRoot(gpa, io, .{ .path = cache.path, .marker = "bad-marker" }));

    const junc_root = try std.fs.path.join(gpa, &.{ root_path, "root-junc" });
    defer gpa.free(junc_root);
    try makeJunction(junc_root, cache.path);
    defer tmp.dir.deleteDir(io, "root-junc") catch {};
    try std.testing.expectError(error.OutsideRoot, win_move.pinRoot(gpa, io, .{ .path = junc_root, .marker = history.layout.root.marker_text }));

    var pinned_root = try win_move.pinRoot(gpa, io, .{ .path = cache.path, .marker = history.layout.root.marker_text });
    defer pinned_root.close(io);

    try cache.dir.createDir(io, "src-a", history.layout.directory_permissions);
    try cache.dir.writeFile(io, .{ .sub_path = "src-a/data", .data = "moved-ok" });
    var pinned_child = try win_move.pin(gpa, io, pinned_root, "src-a", true);
    try std.testing.expectEqual(history.move.wire.Status.success, try win_move.rename(gpa, pinned_child, pinned_root, "src-a", pinned_root, "dst-a"));
    pinned_child.close(io);
    try std.testing.expectError(error.FileNotFound, cache.dir.access(io, "src-a", .{}));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("moved-ok", try cache.dir.readFile(io, "dst-a/data", &buf));

    try cache.dir.createDir(io, "src-b", history.layout.directory_permissions);
    var pinned_b = try win_move.pin(gpa, io, pinned_root, "src-b", true);
    defer pinned_b.close(io);
    try std.testing.expectEqual(history.move.wire.Status.collision, try win_move.rename(gpa, pinned_b, pinned_root, "src-b", pinned_root, "dst-a"));
    try std.testing.expectEqualStrings("moved-ok", try cache.dir.readFile(io, "dst-a/data", &buf));
}

test "Windows native move peer proves intent, guards root marker, and commits rename via owned handle" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var f = try IntentFixture.init('a', '1');
    defer f.deinit();

    // Native provider activation remains OFF on Windows host bridge.
    try std.testing.expectError(
        error.OperationUnsupported,
        history.move.bridge.move(.{ .source = &f.cache, .target = &f.cache, .authorities = &.{} }, &f.id, f.target, history.layout.moves.trash),
    );

    const exe_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, test_paths.host_move_peer, gpa);
    defer gpa.free(exe_abs);
    const sha = try history.move.provider.digest(io, exe_abs);
    try std.testing.expect(try history.move.provider.pe(io, exe_abs));
    try history.move.provider.check(io, .{ .executable = exe_abs, .sha256 = sha });
    try std.testing.expectError(error.PeerDigestMismatch, history.move.provider.check(io, .{ .executable = exe_abs, .sha256 = @splat(0) }));

    var peer = try MovePeer.spawn();
    defer peer.deinit();
    const req = f.request(4000);
    try history.move.wire.write(gpa, io, peer.child.stdin.?, req);
    const bound = try history.move.wire.read(history.move.wire.Reply, gpa, io, peer.child.stdout.?, null);
    defer bound.deinit();
    try std.testing.expectEqual(history.move.wire.Phase.bound, bound.value.phase);
    try std.testing.expectEqual(win32.GetProcessId(peer.child.id.?), bound.value.pid);
    try std.testing.expect(bound.value.birth != 0);

    {
        const marker = try f.cache.dir.openFile(io, history.layout.root.marker, .{ .mode = .read_write });
        defer marker.close(io);
        try std.testing.expect(!try marker.tryLock(io, .exclusive));
    }

    const commit_msg: history.move.wire.Commit = .{
        .version = history.move.wire.version,
        .nonce = f.nonce,
        .operation = f.operation,
        .proof = f.proof,
        .commit = true,
    };
    try history.move.wire.write(gpa, io, peer.child.stdin.?, commit_msg);
    const done = try history.move.wire.read(history.move.wire.Reply, gpa, io, peer.child.stdout.?, null);
    defer done.deinit();
    try history.move.verify.pair(bound.value, done.value);
    try std.testing.expectEqual(history.move.wire.Status.success, done.value.status);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = history.move.peer.exits.success }, try peer.waitExit());
    try std.testing.expectError(error.FileNotFound, f.cache.dir.access(io, &f.id, .{}));
    try f.cache.dir.access(io, f.target, .{});
}

test "Windows native move peer refuses forged COMMIT, collision, and expires under suspension" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    // 1. Forged COMMIT (wrong operation ID) refuses rename with exit rejected.
    {
        var f = try IntentFixture.init('b', '2');
        defer f.deinit();
        var peer = try MovePeer.spawn();
        defer peer.deinit();
        try history.move.wire.write(gpa, io, peer.child.stdin.?, f.request(4000));
        const bound = try history.move.wire.read(history.move.wire.Reply, gpa, io, peer.child.stdout.?, null);
        defer bound.deinit();
        const forged: history.move.wire.Commit = .{
            .version = history.move.wire.version,
            .nonce = f.nonce,
            .operation = @splat('f'),
            .proof = f.proof,
            .commit = true,
        };
        try history.move.wire.write(gpa, io, peer.child.stdin.?, forged);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try peer.waitExit());
        try f.cache.dir.access(io, &f.id, .{});
        try std.testing.expectError(error.FileNotFound, f.cache.dir.access(io, f.target, .{}));
    }

    // 2. Collision at target returns collision status and leaves both intact.
    {
        var f = try IntentFixture.init('c', '3');
        defer f.deinit();
        try f.cache.dir.createDir(io, f.target, history.layout.directory_permissions);
        var peer = try MovePeer.spawn();
        defer peer.deinit();
        try history.move.wire.write(gpa, io, peer.child.stdin.?, f.request(4000));
        const bound = try history.move.wire.read(history.move.wire.Reply, gpa, io, peer.child.stdout.?, null);
        defer bound.deinit();
        try history.move.wire.write(gpa, io, peer.child.stdin.?, history.move.wire.Commit{
            .version = history.move.wire.version,
            .nonce = f.nonce,
            .operation = f.operation,
            .proof = f.proof,
            .commit = true,
        });
        const done = try history.move.wire.read(history.move.wire.Reply, gpa, io, peer.child.stdout.?, null);
        defer done.deinit();
        try std.testing.expectEqual(history.move.wire.Status.collision, done.value.status);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = history.move.peer.exits.rejected }, try peer.waitExit());
        try f.cache.dir.access(io, &f.id, .{});
    }

    // 3. Suspended peer main thread across commit_ms expires cleanly via watchdog with no late publication.
    {
        var f = try IntentFixture.init('d', '4');
        defer f.deinit();
        var peer = try MovePeer.spawn();
        defer peer.deinit();
        try history.move.wire.write(gpa, io, peer.child.stdin.?, f.request(250));
        const bound = try history.move.wire.read(history.move.wire.Reply, gpa, io, peer.child.stdout.?, null);
        defer bound.deinit();
        try std.testing.expect(win32.SuspendThread(peer.child.thread_handle) != std.math.maxInt(u32));
        try io.sleep(.fromMilliseconds(450), .awake);
        _ = win32.ResumeThread(peer.child.thread_handle);
        const term = try peer.waitExit();
        try std.testing.expectEqual(std.process.Child.Term{ .exited = history.move.peer.exits.expired }, term);
        try f.cache.dir.access(io, &f.id, .{});
        try std.testing.expectError(error.FileNotFound, f.cache.dir.access(io, f.target, .{}));
    }
}
