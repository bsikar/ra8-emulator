//! Application-side bridge from a host history session to harness open options
//! (RA8EMU-1196): log storage, object space, lease ownership, and cleanup.
const history_references = @import("history_references.zig");
const history_startup = @import("history_startup.zig");
const history_validity = @import("history_validity.zig");
const served_initial = @import("served_initial.zig");
const served_media = @import("served_media.zig");

const std = @import("std");

const branches_recover = @import("ra8_session").history_branches_recover;
const history = @import("ra8_host").history;
const history_live = @import("history_live.zig");
const history_pending = @import("history_pending.zig");
const history_root = @import("ra8_session").history_root;
const history_segments = @import("history_segments.zig");
const pack_store = @import("pack_store.zig");
const ra8_session = @import("ra8_session");
const session_branch = @import("ra8_session").history_branch;
const session_branches_codec = @import("ra8_session").history_branches_codec;
const session_fork = @import("ra8_session").history_fork_router;
const session_fork_types = @import("ra8_session").fork;
const session_recorder = @import("ra8_session").history_recorder;

/// Formats the segment leaf name for a given branch and segment index.
pub fn segmentName(buf: []u8, branch: u32, seg: u32) ![]const u8 {
    if (branch == 0 and seg == 0) return "events-0";
    return std.fmt.bufPrint(buf, "events-{d}-{d}", .{ branch, seg });
}

/// The first log segment; later segments number upward.
const log_leaf = "events-0";
pub const Bind = struct {
    gpa: std.mem.Allocator,
    pending: history_pending.Pending,
    base: history.base.Base,
    session: history.session.Session,
    log: history.storage.ByteFile,
    sink: *LogSink,
    /// The shapes the harness's open options take. Both point into this
    /// bind, which stays put until close.
    storage: session_recorder.Storage,
    objects: session_recorder.Objects,
    /// The pack store the checkpoint engine's page and blob objects go to.
    packs: *pack_store.PackStore = undefined,
    /// The disk budget the recorder checks before every commit and
    /// checkpoint: this history's share of the volume and a fresh
    /// free-space read per check.
    disk: ?session_recorder.Budget = null,
    watch: ?*VolumeWatch = null,
    /// The checkpoints partition's bytes, what the cadence projection
    /// keeps the checkpoint objects within.
    checkpoint_cap: u64 = 0,
    io: std.Io = undefined,
    graph: session_branch.BranchGraph = undefined,
    router: session_fork.ForkRouter = undefined,
    graph_sink: session_fork_types.GraphSink = undefined,
    root: ?history_root.Root = null,
    /// Owns every slice borrowed by a decoded root until the bind closes.
    root_bytes: ?[]u8 = null,
    media_bytes: ?[]u8 = null,
    /// Set when the session stopped recording into this history (a
    /// different image loaded): close leaves its branches.bin as it was,
    /// since the in-memory graph then describes the new program.
    detached: bool = false,
    /// Set when this bind took over a session an earlier run recorded.
    reopened: bool = false,

    /// Open or reopen a leased history session at `path`.
    pub const Options = struct {
        cap: ?u64 = null,
        kept: bool = false,
        reopen: ?history.name.Id = null,
        board_profile: ?[]const u8 = null,
        images: ?*served_initial.Images = null,
        expected_part: []const u8 = "ra8p1",
    };

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8, opts: Options) !*Bind {
        const bind = try allocate(allocator);
        errdefer allocator.destroy(bind);
        errdefer bind.pending.deinit();
        bind.base = if (opts.reopen != null)
            try history.base.Base.existingConfigured(allocator, io, path, .cache, .{ .recover = false })
        else
            try history_startup.openFresh(allocator, io, path);
        errdefer bind.base.close();
        bind.session = if (opts.reopen) |id|
            try history.session.Session.reopenUnsettled(&bind.base, id)
        else
            try history.session.Session.create(&bind.base, .{});
        errdefer if (opts.reopen != null) {
            bind.session.dir.close(io);
            bind.session.lock.close(io);
        } else {
            _ = bind.session.close(null, .move) catch |err| std.log.warn("history: close: {s}", .{@errorName(err)});
        };
        try initialize(bind, allocator, io, opts);
        return bind;
    }

    /// Borrow a validated import's lease until success, then take ownership without an unlock gap.
    pub fn adopt(allocator: std.mem.Allocator, base: *history.base.Base, incoming: *history.session.Session) !*Bind {
        return adoptFor(allocator, base, incoming, "ra8p1");
    }

    pub fn adoptFor(
        allocator: std.mem.Allocator,
        base: *history.base.Base,
        incoming: *history.session.Session,
        expected_part: []const u8,
    ) !*Bind {
        const bind = try allocate(allocator);
        errdefer allocator.destroy(bind);
        errdefer bind.pending.deinit();
        bind.base = base.*;
        bind.session = incoming.*;
        bind.session.base = &bind.base;
        try initialize(bind, allocator, base.io, .{ .reopen = incoming.id, .expected_part = expected_part });
        return bind;
    }

    fn allocate(allocator: std.mem.Allocator) !*Bind {
        const bind = try allocator.create(Bind);
        bind.* = .{
            .gpa = allocator,
            .pending = .init(allocator),
            .base = undefined,
            .session = undefined,
            .log = undefined,
            .sink = undefined,
            .storage = undefined,
            .objects = undefined,
        };
        return bind;
    }

    fn initialize(bind: *Bind, allocator: std.mem.Allocator, io: std.Io, opts: Options) !void {
        errdefer if (bind.media_bytes) |bytes| allocator.free(bytes);
        errdefer if (bind.root_bytes) |bytes| allocator.free(bytes);
        try bind.readRoot(opts);
        if (opts.reopen != null) try history.rename.settle(io, bind.session.dir);
        if (opts.kept) try bind.session.keep();
        const graph = try bind.recoverGraph(allocator, opts.reopen != null);
        bind.io = io;
        bind.graph = graph;
        errdefer bind.graph.deinit();
        bind.router = session_fork.ForkRouter.init(allocator, &bind.graph);
        errdefer bind.router.deinit();
        bind.graph_sink = .{ .context = bind, .writeFn = &writeBranchesBin };
        const store = history.storage.Store.from(&bind.session);
        bind.reopened = opts.reopen != null;
        bind.log = try store.vtable.open(store.context, .log, log_leaf, if (bind.reopened) .update else .create);
        errdefer bind.log.vtable.close(bind.log.context);
        bind.sink = try allocator.create(LogSink);
        errdefer allocator.destroy(bind.sink);
        bind.sink.* = .{ .bind = bind, .byte = bind.log, .prepared = .init(allocator) };
        errdefer bind.sink.prepared.deinit();
        bind.storage = .{
            .context = bind.sink,
            .append = &appendLog,
            .flush = &flushLog,
            .truncate = &truncateLog,
            .switchSegment = &switchSegmentLog,
        };
        bind.packs = try pack_store.PackStore.open(allocator, &bind.session);
        errdefer bind.packs.close();
        bind.objects = .{
            .context = bind,
            .put = &history_pending.putObject,
            .sync = &syncObjects,
            .putPacked = &history_pending.putPacked,
        };
        try bind.bindBudget(allocator, io, store, opts.cap);
    }

    /// End the run: the log closes first, then the session (an ephemeral
    /// one deletes, and every file inside it is closed by then), then
    /// the root.
    pub fn close(self: *Bind) !history.session.Outcome {
        const gpa = self.gpa;
        self.packs.close();
        self.pending.deinit();
        self.sink.prepared.deinit();
        self.log.vtable.close(self.log.context);
        self.disk = null;
        if (self.watch) |watch| gpa.destroy(watch);
        self.watch = null;
        // The graph's last state, recorded ends included, reaches
        // branches.bin; a write that fails is reported once the session
        // and the root are closed, not dropped.
        const saved: anyerror!void = if (self.detached) {} else self.saveGraph();
        self.router.deinit();
        self.graph.deinit();
        defer {
            self.base.close();
            if (self.root_bytes) |bytes| gpa.free(bytes);
            if (self.media_bytes) |bytes| gpa.free(bytes);
            gpa.destroy(self.sink);
            gpa.destroy(self);
        }
        const outcome = try self.session.close(null, .move);
        try saved;
        return outcome;
    }

    fn bindBudget(
        self: *Bind,
        allocator: std.mem.Allocator,
        io: std.Io,
        store: history.storage.Store,
        cap: ?u64,
    ) !void {
        // The budget: one read at open sizes the share this history
        // takes, and every check reads the volume fresh.
        const volume = try history.resources.volume(allocator, io, self.base.dir);
        const shares = if (cap) |capped|
            try history.budget.diskCapped(volume.total, 1, capped)
        else
            history.budget.disk(volume.total, 1);
        const watch = try allocator.create(VolumeWatch);
        errdefer allocator.destroy(watch);
        watch.* = .{ .gpa = allocator, .io = io, .dir = self.base.dir, .store = store, .pending = &self.pending };
        self.watch = watch;
        watch.packs = self.packs;
        self.disk = .{
            .context = watch,
            .free = &freeVolume,
            .cap = shares.session,
            .floor = shares.free_floor,
            .relief = &relieveVolume,
        };
        self.checkpoint_cap = shares.checkpoints;
    }

    fn recoverGraph(self: *Bind, allocator: std.mem.Allocator, reopen: bool) !session_branch.BranchGraph {
        const io = self.base.io;
        var candidates = try history.branches_file.readCandidates(io, self.session.dir, allocator);
        defer candidates.deinit(allocator);
        // A reopened log may end in a commit a crash cut short: it is cut
        // off before anything reads the log or the recorder appends to it.
        if (reopen) _ = try history_segments.repair(allocator, history.storage.Store.from(&self.session));
        // The log is the last source: a graph rebuilt from its Branch
        // records when neither file decodes, recorded ends raised from it.
        const log_bytes = try history_segments.readAll(allocator, history.storage.Store.from(&self.session));
        defer allocator.free(log_bytes);
        const rec = try branches_recover.recoverWithLog(allocator, candidates.current, candidates.temp, log_bytes);
        switch (rec.action) {
            .use_temp => history.branches_file.settle(io, self.session.dir) catch |err| {
                std.log.warn("history: branch file settle failed: {s}", .{@errorName(err)});
            },
            else => history.branches_file.cleanupTemp(io, self.session.dir),
        }
        return rec.graph;
    }

    fn readRoot(self: *Bind, opts: Options) !void {
        if (opts.reopen != null) try served_initial.checkRootRename(self.base.io, self.session.dir);
        self.root_bytes = try history.branches_file.readAlloc(
            self.base.io,
            self.session.dir,
            history.layout.files.root,
            self.gpa,
        );
        if (self.root_bytes) |bytes| self.root = history_root.decode(bytes) catch null;
        if (opts.reopen == null) return;
        const root = self.root orelse return error.NoRoot;
        try history_validity.checkFor(root, opts.expected_part);
        if (opts.board_profile) |profile| {
            if (!std.mem.eql(u8, profile, root.board_profile)) return error.BoardProfileMismatch;
        }
        if (opts.images) |images| try images.check(root);
        if (root.media) |id| self.media_bytes = try served_media.read(
            self.gpa,
            history.storage.Store.from(&self.session),
            id,
        );
    }

    fn saveGraph(self: *Bind) anyerror!void {
        const encoded = try session_branches_codec.encodeAlloc(&self.graph, self.gpa);
        defer self.gpa.free(encoded);
        try history.branches_file.writeAtomic(self.io, self.session.dir, encoded);
    }

    /// The log segment's length, where a reader's tail sits.
    pub fn logLength(self: *Bind) !u64 {
        return self.log.vtable.length(self.log.context);
    }
};

const LogSink = struct {
    bind: *Bind,
    byte: history.storage.ByteFile,
    prepared: history_pending.Pending,
    unsafe_from: ?u64 = null,
};

/// Reads the volume fresh for every budget check; the history root's
/// directory is the handle the read goes through. The store rides along
/// for the relief the budget's refusal path runs.
const VolumeWatch = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    store: history.storage.Store,
    pending: *history_pending.Pending,
    packs: ?*pack_store.PackStore = null,
};

/// Pending object writes stay live until the log's durable flush acknowledges them.
fn relieveVolume(context: *anyopaque) anyerror!void {
    const watch: *VolumeWatch = @ptrCast(@alignCast(context));
    var referrer = prune_referrer;
    referrer.extra = .{ .context = watch.pending, .collect = &history_pending.Pending.collect };
    _ = try history.prune.relief(watch.store, watch.gpa, referrer);
    if (watch.packs) |packs| _ = try history_live.compactPacksWithReferrer(watch.store, watch.gpa, packs, referrer);
}

fn freeVolume(context: *anyopaque) anyerror!u64 {
    const watch: *VolumeWatch = @ptrCast(@alignCast(context));
    const volume = try history.resources.volume(watch.gpa, watch.io, watch.dir);
    return volume.available;
}

fn sinkOf(context: *anyopaque) *LogSink {
    return @ptrCast(@alignCast(context));
}

fn writeBranchesBin(context: *anyopaque, encoded: []const u8) anyerror!void {
    const b: *Bind = @ptrCast(@alignCast(context));
    try history.branches_file.writeAtomic(b.io, b.session.dir, encoded);
}

fn appendLog(context: *anyopaque, bytes: []const u8) anyerror!void {
    const sink = sinkOf(context);
    errdefer sink.prepared.clear();
    const end = try sink.byte.vtable.length(sink.byte.context);
    if (sink.unsafe_from == null) {
        if (!sink.prepared.prepare(history.storage.Store.from(&sink.bind.session), bytes)) sink.unsafe_from = end;
    }
    sink.byte.vtable.write(sink.byte.context, end, bytes) catch |err| {
        sink.unsafe_from = @min(sink.unsafe_from orelse end, end);
        return err;
    };
}

fn flushLog(context: *anyopaque) anyerror!void {
    const sink = sinkOf(context);
    try sink.byte.vtable.sync(sink.byte.context);
    sink.bind.pending.acknowledge(&sink.prepared);
    sink.prepared.clear();
}

fn truncateLog(context: *anyopaque, len: u64) anyerror!void {
    const sink = sinkOf(context);
    sink.prepared.clear();
    try sink.byte.vtable.truncate(sink.byte.context, len);
    if (sink.unsafe_from) |at| if (len <= at) {
        sink.unsafe_from = null;
    };
}

/// Moves appends to segment `seg` of `branch`: the current segment is
/// made durable first (a failure leaves appends where they were), then
/// the target opens for update when it exists and is made when it does
/// not. Answers the bytes the target already holds.
fn switchSegmentLog(context: *anyopaque, branch: u32, seg: u32) anyerror!u64 {
    const sink = sinkOf(context);
    sink.prepared.clear();
    const bind = sink.bind;
    var buf: [64]u8 = undefined;
    const leaf = try segmentName(&buf, branch, seg);
    const store = history.storage.Store.from(&bind.session);
    try sink.byte.vtable.sync(sink.byte.context);
    const new_byte = store.vtable.open(store.context, .log, leaf, .create) catch |err| switch (err) {
        error.PathAlreadyExists => try store.vtable.open(store.context, .log, leaf, .update),
        else => return err,
    };
    errdefer new_byte.vtable.close(new_byte.context);
    const length = try new_byte.vtable.length(new_byte.context);
    sink.byte.vtable.close(sink.byte.context);
    sink.byte = new_byte;
    bind.log = new_byte;
    // Certify old bytes once here, keeping normal flushes batch-local.
    sink.unsafe_from = if (history_pending.validSegment(bind.gpa, new_byte, length)) null else 0;
    return length;
}

fn bindOf(context: *anyopaque) *Bind {
    return @ptrCast(@alignCast(context));
}

/// Every loose object synced its own file; the pack store's waiting
/// objects reach disk here, pack before index.
fn syncObjects(context: *anyopaque) anyerror!void {
    try bindOf(context).packs.seal();
}

pub const prune_referrer = history_references.prune_referrer;

test "successful probe cannot publish a replacement temporary file" {
    try replacedTemp(.replace);
}

test "aborting probe preserves a replacement temporary file on both platforms" {
    try replacedTemp(.replace_error);
}

fn replacedTemp(mode: @FieldType(NativeProbe, "mode")) !void {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        var dir = try history.paths.area(&bind.session, .objects);
        defer dir.close(std.testing.io);
        {
            var probe: NativeProbe = .{ .session = &bind.session, .mode = mode };
            bind.session.move_probe = probe.hook();
            defer bind.session.move_probe = null;
            try std.testing.expectError(
                error.IdentityConflict,
                bind.objects.put(bind.objects.context, .data, "target", "complete bytes"),
            );
            try std.testing.expectError(error.FileNotFound, dir.statFile(std.testing.io, "target", .{}));
            const store = history.storage.Store.from(&bind.session);
            const bytes = try object_read.read(store, gpa, probe.from[0..probe.len]);
            defer gpa.free(bytes);
            try std.testing.expectEqualStrings("foreign bytes", bytes);
            try std.testing.expect(bind.pending.names.contains("target"));
        }
    }
    _ = try bind.close();
}

test "published object failure leaves complete readable bytes and retry preserves first file" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        var probe: NativeProbe = .{ .session = &bind.session, .mode = .published };
        bind.session.move_probe = probe.hook();
        try std.testing.expectError(
            error.InjectedPublished,
            bind.objects.put(bind.objects.context, .data, "target", "complete bytes"),
        );
        bind.session.move_probe = null;
        const store = history.storage.Store.from(&bind.session);
        const bytes = try object_read.read(store, gpa, "target");
        defer gpa.free(bytes);
        try std.testing.expectEqualStrings("complete bytes", bytes);
        var dir = try history.paths.area(&bind.session, .objects);
        defer dir.close(std.testing.io);
        const before = try dir.statFile(std.testing.io, "target", .{});
        try bind.objects.put(bind.objects.context, .data, "target", "complete bytes");
        try std.testing.expectEqual(before.inode, (try dir.statFile(std.testing.io, "target", .{})).inode);
    }
    _ = try bind.close();
}

test "Linux persistent rename intent and both linked fallback error prefixes survive retry" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        const modes = [_]@FieldType(NativeProbe, "mode"){ .intent, .fallback_link, .fallback_unlink };
        const faults = [_]anyerror{ error.InjectedIntent, error.InjectedLinked, error.InjectedUnlinked };
        for (modes, faults, 0..) |mode, fault, index| {
            var probe: NativeProbe = .{ .session = &bind.session, .mode = mode };
            bind.session.move_probe = probe.hook();
            try std.testing.expectError(
                fault,
                bind.objects.put(bind.objects.context, .data, "target", "complete bytes"),
            );
            bind.session.move_probe = null;
            const disk = bind.disk.?;
            try disk.relief.?(disk.context);
            var pending = (try history.rename.pending(std.testing.io, bind.session.dir)) orelse
                return error.LostRenameIntent;
            defer pending.deinit();
            var dir = try history.paths.area(&bind.session, .objects);
            defer dir.close(std.testing.io);
            if (index < 2) {
                const obj_store = history.storage.Store.from(&bind.session);
                const from = try object_read.read(obj_store, gpa, probe.from[0..probe.len]);
                defer gpa.free(from);
                try std.testing.expectEqualStrings("complete bytes", from);
            }
            try bind.objects.put(bind.objects.context, .data, "target", "complete bytes");
            try std.testing.expect((try history.rename.pending(std.testing.io, bind.session.dir)) == null);
            if (index != 0) {
                try std.testing.expectError(
                    error.FileNotFound,
                    dir.statFile(std.testing.io, probe.from[0..probe.len], .{}),
                );
            }
            try disk.relief.?(disk.context);
            try std.testing.expectError(
                error.FileNotFound,
                dir.statFile(std.testing.io, probe.from[0..probe.len], .{}),
            );
            const bytes = try object_read.read(history.storage.Store.from(&bind.session), gpa, "target");
            defer gpa.free(bytes);
            try std.testing.expectEqualStrings("complete bytes", bytes);
            try dir.deleteFile(std.testing.io, "target");
        }
    }
    _ = try bind.close();
}

test "Linux live relief protects exact recovery inputs across abandonment then reclaims settled garbage" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try object_relief.abandoned();
}

test "live relief refuses incomplete and unreadable notes before deleting any orphan" {
    try object_relief.invalid();
}

test "Linux live relief refuses wrong identity notes before deleting any orphan" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try object_relief.conflicts();
}

test "existing partial canonical object refuses reuse and preserves original bytes" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        const store = history.storage.Store.from(&bind.session);
        const file = try store.vtable.open(store.context, .objects, "partial", .create);
        defer file.vtable.close(file.context);
        try file.vtable.write(file.context, 0, "pa");
        try file.vtable.sync(file.context);
        try std.testing.expectError(
            error.ObjectConflict,
            bind.objects.put(bind.objects.context, .data, "partial", "partial object complete bytes"),
        );
        try std.testing.expectEqual(@as(u64, 2), try file.vtable.length(file.context));
        var kept: [2]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 2), try file.vtable.read(file.context, 0, &kept));
        try std.testing.expectEqualStrings("pa", &kept);
        try std.testing.expect(bind.pending.names.contains("partial"));
    }
    _ = try bind.close();
}

test "red control: new loose object put writes and syncs a temporary file before atomic rename" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        var dir = try history.paths.area(&bind.session, .objects);
        defer dir.close(std.testing.io);
        const Probe = struct {
            saw_temp_before_final: bool = false,
            expect_final_absent: bool = true,
            abort_once: bool = false,
            replace_temp: bool = false,
            replaced_name: [64]u8 = undefined,
            replaced_len: usize = 0,
            fn reach(
                ctx: *anyopaque,
                phase: history.move.probe.Phase,
                source: std.Io.Dir,
                from: []const u8,
                _: std.Io.Dir,
                to: []const u8,
            ) anyerror!void {
                if (phase != .native_before) return;
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (std.mem.eql(u8, from, to)) return error.DirectCanonicalWrite;
                const stat = try source.statFile(std.testing.io, from, .{ .follow_symlinks = false });
                try std.testing.expectEqual(@as(u64, "complete object payload".len), stat.size);
                if (self.expect_final_absent) {
                    try std.testing.expectError(
                        error.FileNotFound,
                        source.statFile(std.testing.io, to, .{ .follow_symlinks = false }),
                    );
                }
                self.saw_temp_before_final = true;
                if (self.replace_temp) {
                    @memcpy(self.replaced_name[0..from.len], from);
                    self.replaced_len = from.len;
                    try source.writeFile(std.testing.io, .{ .sub_path = "impostor-seed", .data = "impostor" });
                    try source.deleteFile(std.testing.io, from);
                    try history.move.preserve(std.testing.io, source, "impostor-seed", source, from);
                    return error.InjectedBeforeRename;
                }
                if (self.abort_once) {
                    self.abort_once = false;
                    return error.InjectedBeforeRename;
                }
            }
        };
        var probe: Probe = .{ .abort_once = true };
        bind.session.move_probe = .{ .context = &probe, .reached = Probe.reach };
        defer bind.session.move_probe = null;
        try std.testing.expectError(
            error.InjectedBeforeRename,
            bind.objects.put(bind.objects.context, .data, "atomic-target", "complete object payload"),
        );
        try std.testing.expect(probe.saw_temp_before_final);
        try std.testing.expect(bind.pending.names.contains("atomic-target"));
        try std.testing.expectError(
            error.FileNotFound,
            dir.statFile(std.testing.io, "atomic-target", .{ .follow_symlinks = false }),
        );

        try bind.objects.put(bind.objects.context, .data, "atomic-target", "complete object payload");
        const store = history.storage.Store.from(&bind.session);
        const immediate = try object_read.read(store, gpa, "atomic-target");
        defer gpa.free(immediate);
        try std.testing.expectEqualStrings("complete object payload", immediate);

        if (builtin.os.tag == .linux) {
            probe.expect_final_absent = false;
            const winner = try history.move.file.state(dir, "atomic-target");
            try bind.objects.put(bind.objects.context, .data, "atomic-target", "complete object payload");
            try std.testing.expect(winner.same(try history.move.file.state(dir, "atomic-target")));

            probe.expect_final_absent = true;
            probe.replace_temp = true;
            try std.testing.expectError(
                error.IdentityConflict,
                bind.objects.put(bind.objects.context, .data, "replaced-temp-target", "complete object payload"),
            );
            const imp = try object_read.read(store, gpa, probe.replaced_name[0..probe.replaced_len]);
            defer gpa.free(imp);
            try std.testing.expectEqualStrings("impostor", imp);
        }
    }
    _ = try bind.close();
}

test "an explicit cap sizes the bind's budget and scales its pieces" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const cap = history.budget.bytes.floor;
    const plain = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    const plain_floor = plain.disk.?.floor;
    _ = try plain.close();
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{ .cap = cap });
    errdefer closeBindOnErr(bind);
    try std.testing.expectEqual(cap, bind.disk.?.cap);
    try std.testing.expectEqual(cap * 60 / 100, bind.checkpoint_cap);
    try std.testing.expectEqual(plain_floor, bind.disk.?.floor);
    _ = try bind.close();
}

test "a cap below the minimum share refuses the open" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    try std.testing.expectError(error.BudgetTooSmall, bind_mod.Bind.open(gpa, std.testing.io, root, .{ .cap = 1024 }));
}

test "the bind appends the log, puts objects and deletes its session on close" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    try bind.storage.append(bind.storage.context, "hello");
    try bind.storage.append(bind.storage.context, "world");
    try bind.storage.flush(bind.storage.context);
    try std.testing.expectEqual(@as(u64, 10), try bind.logLength());
    try bind.storage.truncate(bind.storage.context, 5);
    try bind.storage.append(bind.storage.context, "!");
    try std.testing.expectEqual(@as(u64, 6), try bind.logLength());
    try bind.objects.put(bind.objects.context, .data, "0123456789abcdef", "object bytes");
    try bind.objects.put(bind.objects.context, .data, "0123456789abcdef", "object bytes");
    const store = history.storage.Store.from(&bind.session);
    const log = try store.vtable.open(store.context, .log, "events-0", .read);
    var log_bytes: [6]u8 = undefined;
    const seen = try log.vtable.read(log.context, 0, &log_bytes);
    log.vtable.close(log.context);
    try std.testing.expectEqual(@as(usize, 6), seen);
    try std.testing.expectEqualStrings("hello!", &log_bytes);
    const object = try store.vtable.open(store.context, .objects, "0123456789abcdef", .read);
    var object_bytes: [12]u8 = undefined;
    const held = try object.vtable.read(object.context, 0, &object_bytes);
    object.vtable.close(object.context);
    try std.testing.expectEqual(@as(usize, 12), held);
    try std.testing.expectEqualStrings("object bytes", &object_bytes);
    try std.testing.expect(bind.disk != null);
    try std.testing.expect(bind.disk.?.cap > 0);
    try std.testing.expect(bind.disk.?.floor > 0);
    try std.testing.expect(try bind.disk.?.free(bind.disk.?.context) > 0);
    try std.testing.expectEqual(history.session.Outcome.deleted, try bind.close());
}

test "switchSegment creates events-<branch>-<seg> preserving parent segment byte-for-byte" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        const parent_bytes = "parent-future-preserved";
        try bind.storage.append(bind.storage.context, parent_bytes);
        try bind.storage.flush(bind.storage.context);
        try std.testing.expectEqual(@as(u64, parent_bytes.len), try bind.logLength());

        const sw = bind.storage.switchSegment orelse return error.NoSwitchSegment;
        try std.testing.expectEqual(@as(u64, 0), try sw(bind.storage.context, 1, 0));

        const child_bytes = "child-branch-1-content";
        try bind.storage.append(bind.storage.context, child_bytes);
        try bind.storage.flush(bind.storage.context);
        try std.testing.expectEqual(@as(u64, child_bytes.len), try bind.logLength());

        const store = history.storage.Store.from(&bind.session);
        const parent_file = try store.vtable.open(store.context, .log, "events-0", .read);
        defer parent_file.vtable.close(parent_file.context);
        var read_parent: [64]u8 = undefined;
        const parent_len = try parent_file.vtable.read(parent_file.context, 0, &read_parent);
        try std.testing.expectEqual(parent_bytes.len, parent_len);
        try std.testing.expectEqualStrings(parent_bytes, read_parent[0..parent_len]);

        const child_file = try store.vtable.open(store.context, .log, "events-1-0", .read);
        defer child_file.vtable.close(child_file.context);
        var read_child: [64]u8 = undefined;
        const child_len = try child_file.vtable.read(child_file.context, 0, &read_child);
        try std.testing.expectEqual(child_bytes.len, child_len);
        try std.testing.expectEqualStrings(child_bytes, read_child[0..child_len]);
    }
    _ = try bind.close();
}

const Pictures = struct {
    fn save(_: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        try writer.writeAll("machine");
    }
    fn scan(
        _: *anyopaque,
        allocator: std.mem.Allocator,
        at: ra8_session.history_checkpoint_picture.Position,
    ) anyerror!?ra8_session.history_checkpoint_picture.Decoded {
        return .{
            .position = at,
            .virtual_ns = 1,
            .width = 4,
            .height = 2,
            .pixels = try allocator.dupe(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }),
        };
    }
};

test "relief through the bind's referrer drops orphans and keeps checkpoint pictures" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const bind = try bind_mod.Bind.open(gpa, std.testing.io, root, .{});
    errdefer closeBindOnErr(bind);
    {
        var rec = try ra8_session.history_recorder.Recorder.init(gpa, bind.storage, .{});
        defer rec.deinit();
        rec.observe(0);
        rec.objects = bind.objects;
        var saved: ra8_chip.core.scheduler.State = .{ .at = .{ .r = 2 } };
        var context: u8 = 0;
        var cp: ra8_session.history_checkpoint.Checkpoint = .{
            .context = &context,
            .saveFn = Pictures.save,
            .recorder = &rec,
            .saved = &saved,
            .every = 1,
            .picture = .{ .context = &context, .lastScanFn = Pictures.scan },
        };
        try cp.fire(2);
        try bind.objects.put(bind.objects.context, .data, "ffffffffffffffffffffffffffffffff", "stray");

        try std.testing.expect(bind_mod.prune_referrer.pictures != null);
        const store = history.storage.Store.from(&bind.session);
        const report = try history.prune.relief(store, gpa, bind_mod.prune_referrer);
        try std.testing.expectEqual(@as(usize, 1), report.orphans);
        try std.testing.expectEqual(@as(usize, 1), report.pictures_kept);
        try std.testing.expect(report.intact());
    }
    _ = try bind.close();
}

const builtin = @import("builtin");
const NativeProbe = @import("test_object_stage.zig").NativeProbe;
const object_read = @import("object_read.zig");
const object_relief = @import("test_object_relief.zig");
const ra8_chip = @import("ra8_chip");

const bind_mod = @This();

fn closeBindOnErr(bind: *Bind) void {
    _ = bind.close() catch |err| {
        std.log.err("history_bind: test bind.close cleanup failed: {s}", .{@errorName(err)});
    };
}
