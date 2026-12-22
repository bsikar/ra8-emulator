//! Persistent event staging and object-before-log durability.
const std = @import("std");

const budget = @import("budget.zig");
const commit_batch = @import("commit_batch.zig");
const format = @import("format.zig");
const log_mod = @import("log.zig");
const manifest_mod = @import("manifest.zig");
const ra8_chip = @import("ra8_chip");
const record = @import("record.zig");
const segment_recover = @import("segment_recover.zig");
const test_history = @import("../history.zig");
const touched_pages = @import("touched_pages.zig");

/// The host storage the recorder writes through, as the application
/// fills it. Session calls these and nothing else about the host.
pub const Storage = struct {
    context: *anyopaque,
    append: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,
    flush: *const fn (context: *anyopaque) anyerror!void,
    truncate: *const fn (context: *anyopaque, len: u64) anyerror!void,
    /// Makes segment `seg` of `branch` the one appends reach, opened for
    /// appending when it exists and made when it does not, and answers the
    /// bytes it already holds. Null keeps one segment for every line.
    switchSegment: ?*const fn (context: *anyopaque, branch: u32, seg: u32) anyerror!u64 = null,
};

/// Which log segment the recorder appends to.
pub const Segment = struct {
    branch: u32 = 0,
    index: u32 = 0,
};

/// What a recovered segment answered, and the scan a reopen runs.
pub const Recovery = segment_recover.Recovery;
pub const recoverSegment = segment_recover.recoverSegment;

pub const Error = error{ OutOfMemory, WriteFailed, NoObjects } || format.Error;

/// The recorder over one log segment.
/// The object space a checkpoint's saved machine reaches, as the
/// application fills it. `put` stores the bytes under the name the
/// recorder chose; `sync` makes them durable. Object-before-log is the
/// order this module proves: a checkpoint's bytes are durable here
/// before its record can become visible in the log, so a reader never
/// follows a record to an object the storage does not hold.
pub const Objects = struct {
    pub const Kind = @import("object_reuse.zig").Kind;

    context: *anyopaque,
    put: *const fn (context: *anyopaque, kind: Kind, name: []const u8, bytes: []const u8) anyerror!void,
    sync: *const fn (context: *anyopaque) anyerror!void,
    /// Stores a content-addressed page or blob object (named by its 128-bit
    /// identity) where the application keeps such objects; `sync` makes it
    /// durable like the rest. Null stores them through `put` by hex name.
    putPacked: ?*const fn (context: *anyopaque, id: [16]u8, bytes: []const u8) anyerror!void = null,
};

/// The disk-side budget the application fills: the share this history's
/// bytes must stay under on the volume, and the fresh free-space read the
/// recorder asks for before each commit and checkpoint. Null keeps an
/// unmeasured history, the way an in-RAM session runs. The share and the
/// floor come from the application's budget math; the free-space read
/// crosses as a callback because session never touches the host.
pub const Budget = struct {
    context: *anyopaque,
    /// Bytes the volume has free right now, read fresh per check.
    free: *const fn (context: *anyopaque) anyerror!u64,
    /// This history's share of the volume.
    cap: u64,
    /// The free space the volume must still hold after the bytes go out.
    floor: u64,
    /// The relief the application supplies for a refused commit or
    /// checkpoint: it runs once when the check refuses, before the
    /// refusal stands, so the retry can land. Null keeps a history
    /// that refuses without relief.
    relief: ?*const fn (context: *anyopaque) anyerror!void = null,
};

pub const Recorder = struct {
    gpa: std.mem.Allocator,
    storage: Storage,
    log: log_mod.Log,
    /// The staged bytes between commits; a commit hands them to the
    /// storage as one append and empties it. Heap-owned, so the log's
    /// writer pointer stays valid wherever the recorder itself lives.
    staging: *std.Io.Writer.Allocating,
    /// Bytes the storage holds for this segment so far.
    committed_bytes: u64 = 0,
    /// Total committed bytes across all segments of this history.
    history_bytes: u64 = 0,
    /// Set while re-executing recorded history; skips staging new records
    /// and checkpoint objects.
    replaying: bool = false,
    /// Set once the session stops recording into this history (a different
    /// image loaded with no new history to open): nothing more is staged,
    /// checkpointed or committed.
    stopped: bool = false,
    /// The segment appends reach.
    segment: Segment = .{},
    /// The object space checkpoints write through, as the application
    /// fills it; a recorder without one refuses checkpoints.
    objects: ?Objects = null,
    /// The disk-side budget, as the application fills it; null is
    /// unmeasured, and nothing is refused.
    disk: ?Budget = null,
    /// Bytes the object space holds for this segment's checkpoints, part
    /// of what the budget counts as used.
    object_bytes: u64 = 0,
    root_bytes: u64 = 0,
    /// The pressure the last disk check answered with; the application
    /// reads it to warn at 80 percent before the stop at 100.
    last_pressure: budget.Pressure = .normal,
    /// Optional caller clock, borrowed for the recorder lifetime.
    clock: ?log_mod.Clock = null,
    /// A failed append/flush must be truncated before any retry appends.
    batch: commit_batch.Batch = .{},

    pub fn init(gpa: std.mem.Allocator, storage: Storage, policy: log_mod.CommitPolicy) Error!Recorder {
        const staging = try gpa.create(std.Io.Writer.Allocating);
        errdefer gpa.destroy(staging);
        staging.* = try std.Io.Writer.Allocating.initCapacity(gpa, 4096);
        return .{
            .gpa = gpa,
            .storage = storage,
            .log = .{ .writer = &staging.writer, .policy = policy },
            .staging = staging,
        };
    }

    pub fn deinit(self: *Recorder) void {
        self.staging.deinit();
        self.gpa.destroy(self.staging);
    }

    /// Records an external event at the boundary where it landed.
    pub fn recordBoundary(self: *Recorder, header: record.Header, boundary: record.Boundary) anyerror!void {
        try self.stage(@backingInt(record.Kind.boundary), header, boundary.what, boundary.body);
    }

    /// Records a branch record when a line forks from another.
    pub fn recordBranch(self: *Recorder, header: record.Header, branch: record.Branch) anyerror!void {
        if (self.replaying) return;
        var staging: std.Io.Writer.Allocating = try .initCapacity(self.gpa, 64);
        defer staging.deinit();
        try record.encodeBranch(&staging.writer, header, branch);
        try self.stagePayload(@backingInt(record.Kind.branch), staging.writer.buffered());
    }

    /// Switches the recorder to a new segment for branch `branch`, committing
    /// any pending bytes on the current segment first.
    pub fn switchSegment(self: *Recorder, now_ns: u64, branch: u32, seg: u32) anyerror!void {
        try self.commit(now_ns);
        const sw = self.storage.switchSegment orelse {
            self.segment = .{ .branch = branch, .index = seg };
            return;
        };
        self.committed_bytes = try sw(self.storage.context, branch, seg);
        self.segment = .{ .branch = branch, .index = seg };
    }

    /// Drops every staged byte without committing it.
    pub fn discardStaged(self: *Recorder) void {
        self.staging.writer.end = 0;
        self.log.pending_bytes = 0;
    }

    /// Undoes what a failed fork wrote: discards staged bytes, truncates the
    /// segment to `cut_at`, and switches appends back to `back`. Returns the
    /// first storage error after attempting both cleanup steps.
    pub fn abandonSegment(self: *Recorder, back: Segment, cut_at: u64) anyerror!void {
        self.discardStaged();
        var first_err: ?anyerror = null;
        if (self.committed_bytes > cut_at) {
            if (self.storage.truncate(self.storage.context, cut_at)) |_| {
                self.history_bytes -|= self.committed_bytes - cut_at;
                self.committed_bytes = cut_at;
            } else |err| {
                std.log.warn("history: abandonSegment truncate failed: {s}", .{@errorName(err)});
                first_err = err;
            }
        }
        if (self.segment.branch != back.branch or self.segment.index != back.index) {
            self.switchSegment(0, back.branch, back.index) catch |err| {
                std.log.warn("history: abandonSegment switchSegment failed: {s}", .{@errorName(err)});
                first_err = first_err orelse err;
            };
        }
        if (first_err) |err| return err;
    }

    /// Records a host-originated mutation that crossed a dispatching
    /// boundary.
    pub fn recordIntervention(self: *Recorder, header: record.Header, intervention: record.Intervention) anyerror!void {
        try self.stage(@backingInt(record.Kind.intervention), header, intervention.what, intervention.body);
    }

    /// Immutable root objects share the checkpoint budget and durability gate.
    pub fn putRootObject(self: *Recorder, name: []const u8, bytes: []const u8) anyerror!void {
        const objects = self.objects orelse return Error.NoObjects;
        if (self.disk) |watch| _ = try self.checkDisk(watch, self.usedBytes(), bytes.len);
        try objects.put(objects.context, .data, name, bytes);
        try objects.sync(objects.context);
        self.root_bytes += bytes.len;
    }

    /// Pins one checkpoint: writes the saved machine's bytes into the
    /// object space under the 128-bit truncated SHA-256 of the bytes,
    /// makes them durable with a sync, and only then stages the
    /// Checkpoint record, so the record never names an object the
    /// storage does not hold yet. The staged record leaves at the next
    /// commit, with whatever frames share it.
    pub fn checkpoint(self: *Recorder, header: record.Header, id: u32, bytes: []const u8) anyerror!void {
        try self.pin(.checkpoint, header, id, bytes);
    }

    pub fn checkpointTouched(
        self: *Recorder,
        header: record.Header,
        id: u32,
        bytes: []const u8,
        touched: *const touched_pages.Touched,
    ) anyerror!void {
        try self.pinWithTouched(.checkpoint, header, id, bytes, touched, null);
    }

    /// `checkpointTouched` that also files the checkpoint's encoded
    /// manifest as an object beside it, when one is given.
    pub fn checkpointRecords(
        self: *Recorder,
        header: record.Header,
        id: u32,
        bytes: []const u8,
        touched: ?*const touched_pages.Touched,
        manifest_bytes: ?[]const u8,
    ) anyerror!void {
        try self.pinWithTouched(.checkpoint, header, id, bytes, touched, manifest_bytes);
    }

    /// What a caller needs to undo a group of staged pins that did not
    /// all land (a picture staged, then its checkpoint refused).
    pub const Mark = struct { end: usize, pending: usize, object_bytes: u64 };

    pub fn mark(self: *const Recorder) Mark {
        return .{
            .end = self.staging.writer.end,
            .pending = self.log.pending_bytes,
            .object_bytes = self.object_bytes,
        };
    }

    /// Unstages every record after `to` and gives back the object bytes
    /// counted since. The objects themselves stay in the object space,
    /// unnamed, for the orphan sweep.
    pub fn rollback(self: *Recorder, to: Mark) void {
        self.staging.writer.end = to.end;
        self.log.pending_bytes = to.pending;
        self.object_bytes = to.object_bytes;
    }

    /// Pins one checkpoint's picture the same way: object first, durable,
    /// then its record. The record is what keeps the object off the orphan
    /// sweep, so a picture the log names is never reclaimed.
    pub fn checkpointPicture(self: *Recorder, header: record.Header, id: u32, bytes: []const u8) anyerror!void {
        try self.pin(.checkpoint_picture, header, id, bytes);
    }

    fn pin(self: *Recorder, kind: record.Kind, header: record.Header, id: u32, bytes: []const u8) anyerror!void {
        return self.pinWithTouched(kind, header, id, bytes, null, null);
    }

    fn pinWithTouched(
        self: *Recorder,
        kind: record.Kind,
        header: record.Header,
        id: u32,
        bytes: []const u8,
        touched: ?*const touched_pages.Touched,
        manifest_bytes: ?[]const u8,
    ) anyerror!void {
        // A replayed round's state is already in the history: neither its
        // object nor its record is written again, nor counted again.
        if (self.replaying or self.stopped) return;
        const objects = self.objects orelse return Error.NoObjects;
        if (self.disk) |watch| {
            _ = try self.checkDisk(watch, self.usedBytes(), bytes.len);
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        var name: [32]u8 = undefined;
        for (digest[0..16], 0..) |byte, i| {
            _ = std.fmt.bufPrint(name[i * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;
        }
        try objects.put(objects.context, .data, &name, bytes);
        if (touched) |t| {
            var touched_buf: std.Io.Writer.Allocating = try .initCapacity(self.gpa, 256);
            defer touched_buf.deinit();
            try t.encode(&touched_buf.writer);
            const t_name = touched_pages.objectName(digest[0..16].*);
            try objects.put(objects.context, .touched, &t_name, touched_buf.writer.buffered());
        }
        if (manifest_bytes) |m| {
            const m_name = manifest_mod.objectName(digest[0..16].*);
            try objects.put(objects.context, .manifest, &m_name, m);
        }
        try objects.sync(objects.context);
        var staging: std.Io.Writer.Allocating = try .initCapacity(self.gpa, 64);
        defer staging.deinit();
        try record.encodeCheckpoint(&staging.writer, header, .{ .id = id, .object = digest[0..16].* });
        try self.stagePayload(@backingInt(kind), staging.writer.buffered());
        self.object_bytes += bytes.len;
    }

    /// The disk-side check both a commit and a checkpoint run: one
    /// fresh free-space read, and on a refusal the application's
    /// relief, once, then one re-check whose answer stands. The relief
    /// crosses as a callback the same way the free-space read does,
    /// because session never touches the host.
    fn usedBytes(self: *const Recorder) u64 {
        return self.history_bytes + self.object_bytes + self.root_bytes;
    }

    fn checkDisk(self: *Recorder, watch: Budget, used: u64, additional: u64) anyerror!budget.Pressure {
        const free = try watch.free(watch.context);
        if (budget.checkCommit(used, additional, watch.cap, free, watch.floor)) |answer| {
            self.last_pressure = answer;
            return answer;
        } else |err| {
            const relieve = watch.relief orelse return err;
            try relieve(watch.context);
            const relieved = try watch.free(watch.context);
            self.last_pressure = try budget.checkCommit(used, additional, watch.cap, relieved, watch.floor);
            return self.last_pressure;
        }
    }

    fn stagePayload(self: *Recorder, kind: u16, payload: []const u8) anyerror!void {
        if (self.replaying or self.stopped) return;
        try format.encode(&self.staging.writer, kind, payload);
        self.log.pending_bytes += format.header_len + payload.len;
    }

    fn stage(self: *Recorder, kind: u16, header: record.Header, what: anytype, body: []const u8) anyerror!void {
        if (self.replaying) return;
        var staging: std.Io.Writer.Allocating = try .initCapacity(self.gpa, 64 + body.len);
        defer staging.deinit();
        try record.encodeBodied(&staging.writer, header, @backingInt(what), body);
        try self.stagePayload(kind, staging.writer.buffered());
    }

    /// Commits at the first of the policy's two thresholds, on the
    /// caller's clock.
    pub fn maybeCommit(self: *Recorder, now_ns: u64) anyerror!void {
        if (!self.log.have_time) self.observe(now_ns);
        if (self.log.shouldCommit(now_ns) == .no) return;
        try self.commit(now_ns);
    }

    /// Hands the log its first time sample without committing.
    pub fn observe(self: *Recorder, now_ns: u64) void {
        self.log.observe(now_ns);
    }

    pub fn bindClock(self: *Recorder, clock: log_mod.Clock) void {
        self.clock = clock;
        self.observe(self.now());
    }

    pub fn now(self: *const Recorder) u64 {
        return if (self.clock) |clock| clock.nowFn(clock.context) else self.log.last_commit_ns;
    }

    /// Flush at a visibility/lifecycle boundary using the caller clock.
    pub fn force(self: *Recorder) anyerror!void {
        try self.commit(self.now());
    }

    /// Preserve staging and thresholds until append and durable flush succeed.
    pub fn commit(self: *Recorder, now_ns: u64) anyerror!void {
        if (self.stopped or self.replaying) return;
        const bytes = self.staging.writer.buffered();
        if (self.disk) |watch| {
            if (self.log.pending_bytes > 0) {
                _ = try self.checkDisk(watch, self.usedBytes(), self.log.pending_bytes);
            }
        }
        if (bytes.len == 0) return;
        try self.batch.write(self.storage, self.committed_bytes, bytes);
        self.committed_bytes += bytes.len;
        self.history_bytes += bytes.len;
        self.staging.writer.end = 0;
        self.log.acknowledge(now_ns);
    }

    /// Bytes staged but not yet in the storage's hands.
    pub fn pendingBytes(self: *const Recorder) usize {
        return self.staging.writer.buffered().len;
    }
};

test "boundary and intervention frames land in order and decode back" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);
    try rec.recordBoundary(test_header(1), .{ .what = .c6_bytes, .body = "abc" });
    try rec.recordIntervention(test_header(2), .{ .what = .tap, .body = "xy" });
    try std.testing.expectEqual(@as(usize, 0), sink.flushes);
    try rec.commit(1);
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);
    try std.testing.expectEqual(@as(usize, 0), rec.pendingBytes());

    var kinds: [8]u16 = undefined;
    var seqs: [8]u32 = undefined;
    var index: usize = 0;
    var cursor: usize = 0;
    while (cursor < sink.bytes.items.len) {
        const hit = try format.decode(sink.bytes.items[cursor..]);
        const frame = hit.frame;
        const payload = frame.payload;
        switch (frame.kind) {
            @backingInt(record.Kind.boundary) => {
                const boundary = try record.decodeBoundary(payload);
                kinds[index] = frame.kind;
                seqs[index] = boundary.header.seq;
                try std.testing.expectEqualStrings("abc", boundary.boundary.body);
            },
            @backingInt(record.Kind.intervention) => {
                const intervention = try record.decodeIntervention(payload);
                kinds[index] = frame.kind;
                seqs[index] = intervention.header.seq;
                try std.testing.expectEqualStrings("xy", intervention.intervention.body);
            },
            else => return error.UnexpectedKind,
        }
        index += 1;
        cursor += hit.consumed;
    }
    try std.testing.expectEqual(@as(usize, 2), index);
    try std.testing.expectEqual(@backingInt(record.Kind.boundary), kinds[0]);
    try std.testing.expectEqual(@as(u32, 1), seqs[0]);
    try std.testing.expectEqual(@backingInt(record.Kind.intervention), kinds[1]);
    try std.testing.expectEqual(@as(u32, 2), seqs[1]);
}

test "a torn final tail recovers to the last whole frame" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);
    defer sink.truncations.deinit(gpa);

    // One whole frame, then half of a second one's header.
    var whole: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
    defer whole.deinit();
    try format.encode(&whole.writer, @backingInt(record.Kind.boundary), "\x00\x01ab");
    try sink.bytes.appendSlice(gpa, whole.writer.buffered());
    try sink.bytes.appendSlice(gpa, &[_]u8{ 0x09, 0x00, 0x00, 0x00, 0x01 });

    const recovery = try recorder_mod.recoverSegment(sink.bytes.items, sink.storage());
    try std.testing.expect(recovery.torn);
    try std.testing.expectEqual(@as(usize, 1), sink.truncations.items.len);
    try std.testing.expectEqual(whole.writer.buffered().len, sink.bytes.items.len);
    const hit = try format.decode(sink.bytes.items);
    try std.testing.expectEqual(@backingInt(record.Kind.boundary), hit.frame.kind);
}

test "group commit fires on the byte threshold and on the clock" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);

    // A one-frame byte threshold commits on the frame's back.
    var rec = try recorder_mod.Recorder.init(
        gpa,
        sink.storage(),
        .{ .max_bytes = 16, .max_delay_ns = std.math.maxInt(u64) },
    );
    defer rec.deinit();
    try rec.recordBoundary(test_header(1), .{ .what = .camera_change, .body = "x" });
    try std.testing.expect(rec.pendingBytes() > 0);
    try rec.maybeCommit(0);
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);

    // A time threshold commits once the caller's clock crosses it.
    var timed = try recorder_mod.Recorder.init(
        gpa,
        sink.storage(),
        .{ .max_bytes = std.math.maxInt(usize), .max_delay_ns = 1_000 },
    );
    defer timed.deinit();
    timed.observe(0);
    try timed.recordIntervention(test_header(1), .{ .what = .rpc_mutation, .body = "" });
    try timed.maybeCommit(500);
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);
    try timed.maybeCommit(1_100);
    try std.testing.expectEqual(@as(usize, 2), sink.flushes);
}

test "the input landing adapter records an intervention at the grid position" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);

    var history = try test_history.History.init(gpa, undefined, 4);
    defer history.deinit();
    history.attachRecorder(&rec);

    const grid: scheduler.State = .{ .at = .{ .branch = 2, .r = 9, .phase = .board, .o = 0, .gap = .retired } };
    var landing = test_history.Landing{ .history = &history, .grid = &grid };
    const observer = landing.observer();
    observer.notify(observer.context, .{ .tap = .{ .x = 0x1234, .y = 0x5678 } }, 1_000);
    observer.notify(observer.context, .{ .button = .{ .down = true, .button_id = .sw2 } }, 2_000);
    try std.testing.expectEqual(@as(?anyerror, null), landing.failed);
    try rec.commit(1);

    // Two boundary frames in order: the tap's landing at the grid position
    // with the tap's own bytes, then the button's. A landing is an
    // observation; the intervention that scheduled it is what replay applies.
    var index: usize = 0;
    var cursor: usize = 0;
    var positions: [2]record.Position = undefined;
    var whats: [2]record.Boundary.What = undefined;
    var bodies: [2]?[]const u8 = .{ null, null };
    while (cursor < sink.bytes.items.len) {
        const hit = try format.decode(sink.bytes.items[cursor..]);
        try std.testing.expectEqual(@backingInt(record.Kind.boundary), hit.frame.kind);
        const landed = try record.decodeBoundary(hit.frame.payload);
        positions[index] = landed.header.position;
        whats[index] = landed.boundary.what;
        bodies[index] = landed.boundary.body;
        cursor += hit.consumed;
        index += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), index);
    try std.testing.expect(std.meta.eql(positions[0], grid.at));
    try std.testing.expectEqual(record.Boundary.What.tap_landed, whats[0]);
    try std.testing.expectEqualStrings(&.{ 1, 0x34, 0x12, 0x78, 0x56 }, bodies[0].?);
    try std.testing.expectEqual(record.Boundary.What.button_landed, whats[1]);
    try std.testing.expectEqualStrings(&.{ 4, 1, 1 }, bodies[1].?);
}

/// One harness over both spaces: the order list proves object-before-log.
const Both = struct {
    gpa: std.mem.Allocator,
    log_bytes: std.ArrayList(u8) = .empty,
    order: std.ArrayList(u8) = .empty,
    name: [32]u8 = undefined,
    object: std.ArrayList(u8) = .empty,
    syncs: usize = 0,

    fn append(context: *anyopaque, data: []const u8) anyerror!void {
        const self: *Both = @ptrCast(@alignCast(context));
        try self.order.append(self.gpa, 'l');
        try self.log_bytes.appendSlice(self.gpa, data);
    }

    fn flush(context: *anyopaque) anyerror!void {
        const self: *Both = @ptrCast(@alignCast(context));
        try self.order.append(self.gpa, 'f');
    }

    fn truncate(context: *anyopaque, len: u64) anyerror!void {
        const self: *Both = @ptrCast(@alignCast(context));
        self.log_bytes.shrinkRetainingCapacity(@intCast(len));
    }

    fn put(context: *anyopaque, _: test_self.Objects.Kind, name: []const u8, bytes: []const u8) anyerror!void {
        const self: *Both = @ptrCast(@alignCast(context));
        try self.order.append(self.gpa, 'o');
        @memcpy(self.name[0..name.len], name);
        try self.object.appendSlice(self.gpa, bytes);
    }

    fn sync(context: *anyopaque) anyerror!void {
        const self: *Both = @ptrCast(@alignCast(context));
        self.syncs += 1;
        try self.order.append(self.gpa, 's');
    }

    fn storage(self: *Both) recorder_mod.Storage {
        return .{ .context = self, .append = append, .flush = flush, .truncate = truncate };
    }

    fn objects(self: *Both) recorder_mod.Objects {
        return .{ .context = self, .put = put, .sync = sync };
    }
};

test "a checkpoint writes its object before any log byte and the record decodes back" {
    const gpa = std.testing.allocator;
    var both: Both = .{ .gpa = gpa };
    defer both.log_bytes.deinit(gpa);
    defer both.order.deinit(gpa);
    defer both.object.deinit(gpa);

    var rec = try recorder_mod.Recorder.init(gpa, both.storage(), .{});
    defer rec.deinit();
    rec.objects = both.objects();
    rec.observe(0);
    try rec.checkpoint(test_header(1), 7, "machine bytes");
    try std.testing.expectEqualStrings("os", both.order.items);
    try std.testing.expectEqualStrings("machine bytes", both.object.items);
    try std.testing.expectEqual(@as(usize, 0), both.log_bytes.items.len);

    try rec.commit(1);
    try std.testing.expectEqual(@as(usize, 0), rec.pendingBytes());
    var rest: []const u8 = both.log_bytes.items;
    var frames: usize = 0;
    while (rest.len > 0) {
        const hit = try format.decode(rest);
        if (hit.frame.kind == @backingInt(record.Kind.checkpoint)) {
            const got = try record.decodeCheckpoint(hit.frame.payload);
            try std.testing.expectEqual(@as(u32, 7), got.checkpoint.id);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash("machine bytes", &digest, .{});
            try std.testing.expectEqual(digest[0..16].*, got.checkpoint.object);
        }
        rest = rest[hit.consumed..];
        frames += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), frames);
}

test "a checkpoint refuses when no object space is attached" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    try std.testing.expectError(error.NoObjects, rec.checkpoint(test_header(1), 7, "x"));
}

/// The disk-side budget a test fills: a fixed free-space answer, every
/// read counted.
const Watch = struct {
    free_bytes: u64,
    reads: usize = 0,
    /// How many bytes each relief run adds to the free-space answer,
    /// and how many times the relief ran.
    relief_bytes: u64 = 0,
    reliefs: usize = 0,

    fn free(context: *anyopaque) anyerror!u64 {
        const self: *Watch = @ptrCast(@alignCast(context));
        self.reads += 1;
        return self.free_bytes;
    }

    fn budget(self: *Watch, cap: u64, floor: u64) recorder_mod.Budget {
        return .{ .context = self, .free = free, .cap = cap, .floor = floor };
    }

    /// The same budget with the test's relief attached: a refusal frees
    /// `relief_bytes` and re-checks once.
    fn reliefBudget(self: *Watch, cap: u64, floor: u64) recorder_mod.Budget {
        return .{ .context = self, .free = free, .cap = cap, .floor = floor, .relief = &relief };
    }

    fn relief(context: *anyopaque) anyerror!void {
        const self: *Watch = @ptrCast(@alignCast(context));
        self.reliefs += 1;
        self.free_bytes += self.relief_bytes;
    }
};

test "a commit the share cannot take refuses and keeps its bytes staged" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);
    var watch: Watch = .{ .free_bytes = 1_000_000 };

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.disk = watch.budget(1_000, 0);
    try rec.recordBoundary(test_header(1), .{ .what = .c6_bytes, .body = "abc" });
    try rec.commit(0);
    const first = rec.committed_bytes;
    try std.testing.expect(first > 0);

    // A share already exactly spent refuses the next commit, and the
    // refused bytes stay staged for a later retry.
    rec.disk = watch.budget(first, 0);
    try rec.recordBoundary(test_header(2), .{ .what = .camera_change, .body = "x" });
    try std.testing.expectError(error.HistoryFull, rec.commit(1));
    try std.testing.expect(rec.pendingBytes() > 0);
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);
    try std.testing.expectEqual(@as(usize, 2), watch.reads);

    // With the share raised past the spent bytes into the warning band on
    // purpose (20% headroom over what the retry will spend), the same
    // bytes go out, and the pressure the commit leaves behind is the
    // warning band.
    const spent = first + rec.pendingBytes();
    rec.disk = watch.budget(spent + spent / 5, 0);
    try rec.commit(2);
    try std.testing.expectEqual(@as(usize, 2), sink.flushes);
    try std.testing.expectEqual(budget_mod.Pressure.warning, rec.last_pressure);
}

test "a refused commit runs the application's relief and lands on the re-check" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);
    var watch: Watch = .{ .free_bytes = 1_000_000 };

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.disk = watch.budget(1_000, 0);
    try rec.recordBoundary(test_header(1), .{ .what = .c6_bytes, .body = "abc" });
    try rec.commit(0);
    const first = rec.committed_bytes;

    // The volume, not the share, is what refuses: the free-space read
    // holds almost nothing. The relief frees enough for the re-check,
    // so the same bytes go out without a second commit call.
    watch.free_bytes = 10;
    watch.relief_bytes = 10_000;
    rec.disk = watch.reliefBudget(1_000, 0);
    try rec.recordBoundary(test_header(2), .{ .what = .camera_change, .body = "def" });
    try rec.commit(1);
    try std.testing.expectEqual(@as(usize, 0), rec.pendingBytes());
    try std.testing.expect(rec.committed_bytes > first);
    try std.testing.expectEqual(@as(usize, 1), watch.reliefs);
    try std.testing.expectEqual(@as(usize, 2), sink.flushes);
}

test "a relief that frees nothing keeps the refusal" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);
    var watch: Watch = .{ .free_bytes = 10 };

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.disk = watch.reliefBudget(1_000, 0);
    try rec.recordBoundary(test_header(1), .{ .what = .c6_bytes, .body = "abc" });
    try std.testing.expectError(error.HistoryFull, rec.commit(0));
    // The relief ran once and the re-check refused again, so the bytes
    // stay staged for a later retry.
    try std.testing.expectEqual(@as(usize, 1), watch.reliefs);
    try std.testing.expect(rec.pendingBytes() > 0);
    try std.testing.expectEqual(@as(usize, 2), watch.reads);
    try std.testing.expectEqual(@as(usize, 0), sink.flushes);
}

const test_self = @This();

const recorder_mod = test_self;
const budget_mod = budget;
const scheduler = ra8_chip.core.scheduler;

const base: scheduler.Position = .{ .branch = 1, .r = 4, .phase = .cpu0, .o = 0, .gap = .retired };

fn test_header(seq: u32) record.Header {
    return .{ .position = base, .seq = seq };
}

/// The in-memory storage a test fills: bytes land in one buffer, every
/// flush counts, and every truncation records the length it cut to.
const Sink = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    flushes: usize = 0,
    truncations: std.ArrayList(usize) = .empty,

    fn append(context: *anyopaque, data: []const u8) anyerror!void {
        const self: *Sink = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(self.gpa, data);
    }

    fn flush(context: *anyopaque) anyerror!void {
        const self: *Sink = @ptrCast(@alignCast(context));
        self.flushes += 1;
    }

    fn truncate(context: *anyopaque, len: u64) anyerror!void {
        const self: *Sink = @ptrCast(@alignCast(context));
        self.bytes.shrinkRetainingCapacity(@intCast(len));
        try self.truncations.append(self.gpa, @intCast(len));
    }

    fn storage(self: *Sink) recorder_mod.Storage {
        return .{ .context = self, .append = append, .flush = flush, .truncate = truncate };
    }
};

const FailingSink = struct {
    fail_truncate: bool = false,
    fail_switch: bool = false,
    switched_to: ?recorder_mod.Segment = null,

    fn append(_: *anyopaque, _: []const u8) anyerror!void {}
    fn flush(_: *anyopaque) anyerror!void {}

    fn truncate(context: *anyopaque, _: u64) anyerror!void {
        const self: *FailingSink = @ptrCast(@alignCast(context));
        if (self.fail_truncate) return error.TruncateFailed;
    }

    fn switchSeg(context: *anyopaque, branch: u32, seg: u32) anyerror!u64 {
        const self: *FailingSink = @ptrCast(@alignCast(context));
        if (self.fail_switch) return error.SwitchFailed;
        self.switched_to = .{ .branch = branch, .index = seg };
        return 12;
    }

    fn storage(self: *FailingSink) recorder_mod.Storage {
        return .{
            .context = self,
            .append = append,
            .flush = flush,
            .truncate = truncate,
            .switchSegment = switchSeg,
        };
    }
};

test "abandonSegment propagates truncate failure without corrupting counts and still switches" {
    const gpa = std.testing.allocator;
    var sink: FailingSink = .{ .fail_truncate = true };
    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.segment = .{ .branch = 2, .index = 0 };
    rec.committed_bytes = 64;
    rec.history_bytes = 100;

    try std.testing.expectError(error.TruncateFailed, rec.abandonSegment(.{ .branch = 1, .index = 0 }, 16));
    try std.testing.expectEqual(@as(u64, 100), rec.history_bytes);
    try std.testing.expectEqual(@as(u32, 1), rec.segment.branch);
    try std.testing.expectEqual(@as(u64, 12), rec.committed_bytes);
    try std.testing.expectEqual(@as(?recorder_mod.Segment, .{ .branch = 1, .index = 0 }), sink.switched_to);
}

test "abandonSegment propagates switchSegment failure" {
    const gpa = std.testing.allocator;
    var sink: FailingSink = .{ .fail_switch = true };
    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.segment = .{ .branch = 2, .index = 0 };
    rec.committed_bytes = 64;
    rec.history_bytes = 100;

    try std.testing.expectError(error.SwitchFailed, rec.abandonSegment(.{ .branch = 1, .index = 0 }, 16));
    try std.testing.expectEqual(@as(u64, 52), rec.history_bytes);
    try std.testing.expectEqual(@as(u64, 16), rec.committed_bytes);
    try std.testing.expectEqual(@as(u32, 2), rec.segment.branch);
}

test {
    _ = commit_batch;
}
