//! The session's checkpoint policy: every N closed rounds the run's save
//! stream lands in the recorder's object space and a Checkpoint record
//! names it (RA8EMU-1196). The session arms the controller on its
//! boundary; the run loop only offers the closed round.
const std = @import("std");

const picture_mod = @import("checkpoint_picture.zig");
const record = @import("record.zig");
const recorder_mod = @import("recorder.zig");
const scheduler = @import("ra8_chip").core.scheduler;
const test_format = @import("format.zig");
const test_log = @import("log.zig");
const test_ra8_chip = @import("ra8_chip");
const test_session = @import("../zig/session.zig");
const touched_pages = @import("touched_pages.zig");

/// One session's checkpoint policy and sink. The application binds the
/// serializer (the run's own save stream, the bytes a state file carries)
/// and the recorder; the policy checkpoints every N closed rounds.
/// Sees each closed round's boundary.
pub const RoundObserver = struct {
    context: *anyopaque,
    roundFn: *const fn (context: *anyopaque, at: scheduler.Position) void,
};

pub const Checkpoint = struct {
    context: *anyopaque,
    /// Writes the whole machine's save stream into `writer`.
    saveFn: *const fn (context: *anyopaque, writer: *std.Io.Writer) anyerror!void,
    /// The recorder the object bytes and the Checkpoint record reach.
    recorder: *recorder_mod.Recorder,
    /// The run's saved scheduler state; the record's position is the
    /// state's position at the boundary the hook offers.
    saved: *const scheduler.State,
    /// One checkpoint every N closed rounds; zero disables.
    every: u32 = 64,
    /// The next checkpoint's record id.
    next_id: u32 = 0,
    /// The bytes checkpoints may take on the volume; zero runs the
    /// cadence unprojected. The application fills it from its share
    /// math (the checkpoints partition, 60% of the ephemeral share).
    object_cap: u64 = 0,
    /// The last landed checkpoint's object size, the projection's stand
    /// in for the next one.
    last_size: u64 = 0,
    /// Where the picture of the last scan at or before a checkpoint comes
    /// from, bound by the application (the frame cache's lookup, after the
    /// compositor worker drained). Null stores no pictures.
    picture: ?picture_mod.Source = null,
    /// Told of every closed round, replayed ones too, with the position the
    /// next round starts at. The navigation index counts iterations from it.
    rounds: ?RoundObserver = null,
    /// A second observer of closed rounds, set by the seek that wants the
    /// run to stop at a round it names; it clears itself when it fires.
    stop: ?RoundObserver = null,
    /// Touched-page record for the interval ending at this checkpoint.
    touched_record: ?touched_pages.Touched = null,
    /// The encoded manifest of the state this checkpoint saves, owned until
    /// it is filed beside the checkpoint's object (recorder.gpa's memory).
    manifest_record: ?[]u8 = null,

    /// Offers a closed round to the policy. On every Nth round the save
    /// stream goes to the recorder's object space first, then the
    /// Checkpoint record stages behind it, so the record never names an
    /// object the storage does not hold (object-before-log).
    pub fn fire(self: *Checkpoint, round: u64) anyerror!void {
        if (self.every == 0 or round == 0 or round % self.every != 0) return;
        return self.checkpointNow();
    }

    /// Takes a checkpoint immediately at the saved machine's current state.
    pub fn checkpointNow(self: *Checkpoint) anyerror!void {
        // A replayed round is already in the history (its checkpoint, if
        // it took one, is in the log), and a stopped history takes none.
        if (self.recorder.replaying or self.recorder.stopped) return;
        // The budget's relief order, the controller's share of it: the
        // orphans and frames steps belong to the host's prune (the
        // recorder cannot scan its object space), so the controller
        // applies the checkpoints step, thinning the cadence when the
        // last checkpoint's size again would put the objects past the
        // checkpoints partition, and the stop step, refusing when one
        // checkpoint alone cannot fit whatever cadence runs.
        if (self.object_cap != 0) {
            if (self.last_size > self.object_cap) return error.HistoryFull;
            if (self.recorder.object_bytes + self.last_size > self.object_cap) {
                self.every = std.math.mul(u32, self.every, 2) catch std.math.maxInt(u32);
                return;
            }
        }
        var staging: std.Io.Writer.Allocating = try .initCapacity(self.recorder.gpa, 4096);
        defer staging.deinit();
        try self.saveFn(self.context, &staging.writer);
        const bytes = staging.writer.buffered();
        const header: record.Header = .{ .position = self.saved.at, .seq = 0 };
        // The picture's object and record go first, so the checkpoint's
        // record never commits ahead of the picture it promises. A
        // checkpoint that then fails takes its staged picture with it, so
        // no picture record commits without its checkpoint.
        const extra = try self.stagePair(header, bytes);
        self.next_id += 1;
        self.last_size = bytes.len + extra;
        // CP0 is durable before open returns. Later complete pairs share
        // a batch on the caller clock; clockless embedders stay conservative.
        if (self.next_id == 1 or self.recorder.clock == null) {
            try self.recorder.force();
        } else {
            try self.recorder.maybeCommit(self.recorder.now());
        }
    }

    /// Stages the picture (when bound) and then the checkpoint's record;
    /// a failure unstages both. Returns the picture's object bytes.
    fn stagePair(self: *Checkpoint, header: record.Header, bytes: []const u8) !u64 {
        const staged = self.recorder.mark();
        errdefer self.recorder.rollback(staged);
        errdefer if (self.touched_record) |*t| {
            t.deinit();
            self.touched_record = null;
        };
        defer if (self.manifest_record) |m| {
            self.recorder.gpa.free(m);
            self.manifest_record = null;
        };
        var extra: u64 = 0;
        if (self.picture) |source| {
            extra = try picture_mod.capture(self.recorder, source, self.recorder.gpa, header, self.next_id) orelse 0;
        }
        if (self.touched_record) |*t| {
            try self.recorder.checkpointRecords(header, self.next_id, bytes, t, self.manifest_record);
            t.deinit();
            self.touched_record = null;
        } else {
            try self.recorder.checkpointRecords(header, self.next_id, bytes, null, self.manifest_record);
        }
        return extra;
    }

    /// The boundary-facing hook.
    pub fn hook(context: *anyopaque, round: u64) anyerror!void {
        const self: *Checkpoint = @ptrCast(@alignCast(context));
        if (self.rounds) |watching| watching.roundFn(watching.context, self.saved.at);
        if (self.stop) |watching| watching.roundFn(watching.context, self.saved.at);
        try self.fire(round);
    }
};

const test_self = @This();

const checkpoint_mod = test_self;
const format = test_format;
const test_scheduler = test_ra8_chip.core.scheduler;

const test_position: test_scheduler.Position = .{ .branch = 1, .r = 2, .phase = .cpu0, .o = 0, .gap = .retired };

/// The in-memory log storage a test fills: bytes land in one buffer and
/// every flush counts.
const Sink = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    flushes: usize = 0,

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
    }

    fn storage(self: *Sink) recorder_mod.Storage {
        return .{ .context = self, .append = append, .flush = flush, .truncate = truncate };
    }

    fn deinit(self: *Sink) void {
        self.bytes.deinit(self.gpa);
    }
};

/// The in-memory object space: names keep the bytes they were put with,
/// every sync counts.
const Objects = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Named) = .empty,
    syncs: usize = 0,

    const Named = struct { name: [32]u8, bytes: []u8 };

    fn put(context: *anyopaque, _: recorder_mod.Objects.Kind, name: []const u8, bytes: []const u8) anyerror!void {
        const self: *Objects = @ptrCast(@alignCast(context));
        var slot: Named = .{ .name = undefined, .bytes = try self.gpa.dupe(u8, bytes) };
        @memcpy(&slot.name, name);
        try self.items.append(self.gpa, slot);
    }

    fn sync(context: *anyopaque) anyerror!void {
        const self: *Objects = @ptrCast(@alignCast(context));
        self.syncs += 1;
    }

    fn objects(self: *Objects) recorder_mod.Objects {
        return .{ .context = self, .put = put, .sync = sync };
    }

    fn deinit(self: *Objects) void {
        for (self.items.items) |one| {
            self.gpa.free(one.bytes);
        }
        self.items.deinit(self.gpa);
    }
};

/// A fixed save stream, so tests know the object's bytes and hash.
fn saveFixed(context: *anyopaque, writer: *std.Io.Writer) anyerror!void {
    _ = context;
    try writer.writeAll("ckpt");
}

fn test_controller(
    rec: *recorder_mod.Recorder,
    saved: *const test_scheduler.State,
    objects: *Objects,
    every: u32,
) checkpoint_mod.Checkpoint {
    return .{ .context = objects, .saveFn = saveFixed, .recorder = rec, .saved = saved, .every = every };
}

test "the policy checkpoints every Nth closed round" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.deinit();
    var objects: Objects = .{ .gpa = gpa };
    defer objects.deinit();

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);
    rec.objects = objects.objects();

    var saved: test_scheduler.State = .{};
    var cp = test_controller(&rec, &saved, &objects, 2);

    try cp.fire(1);
    try std.testing.expectEqual(@as(usize, 0), objects.syncs);
    try cp.fire(2);
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try std.testing.expectEqual(@as(usize, 1), objects.syncs);
    try std.testing.expect(sink.bytes.items.len > 0);
    try cp.fire(3);
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try cp.fire(4);
    try std.testing.expectEqual(@as(u32, 2), cp.next_id);
    cp.every = 0;
    try cp.fire(6);
    try std.testing.expectEqual(@as(u32, 2), cp.next_id);
}

test "a checkpoint's object holds the save stream and its record names it" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.deinit();
    var objects: Objects = .{ .gpa = gpa };
    defer objects.deinit();

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);
    rec.objects = objects.objects();

    var saved: test_scheduler.State = .{};
    saved.at = test_position;
    var cp = test_controller(&rec, &saved, &objects, 1);

    try cp.fire(2);
    try std.testing.expectEqual(@as(usize, 1), objects.syncs);
    try std.testing.expectEqual(@as(usize, 1), objects.items.items.len);
    try std.testing.expectEqualStrings("ckpt", objects.items.items[0].bytes);

    // The record committed with the object; decode it back out of the log.
    var hit: ?record.CheckpointRecord = null;
    var cursor: usize = 0;
    while (cursor < sink.bytes.items.len) {
        const frame = try format.decode(sink.bytes.items[cursor..]);
        if (frame.frame.kind == @backingInt(record.Kind.checkpoint)) {
            hit = try record.decodeCheckpoint(frame.frame.payload);
        }
        cursor += frame.consumed;
    }
    const found = hit orelse return error.MissingCheckpoint;
    try std.testing.expectEqual(test_position, found.header.position);
    try std.testing.expectEqual(@as(u32, 0), found.checkpoint.id);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("ckpt", &digest, .{});
    try std.testing.expectEqualSlices(u8, digest[0..16], &found.checkpoint.object);
}

test "arming refuses while a second core is attached" {
    var session: test_session.ZigSession = .{
        .core = undefined,
        .machine = undefined,
        .budget = 1,
        .other = .{ .core = undefined, .machine = undefined },
    };
    var cp: checkpoint_mod.Checkpoint = undefined;
    try std.testing.expectError(error.SecondCore, session.armCheckpoints(&cp));
}

test "a projected total past the checkpoint cap thins the cadence" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.deinit();
    var objects: Objects = .{ .gpa = gpa };
    defer objects.deinit();

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);
    rec.objects = objects.objects();

    var saved: test_scheduler.State = .{};
    var cp = test_controller(&rec, &saved, &objects, 2);
    cp.object_cap = 5;

    // The first checkpoint lands; its 4-byte object fits the cap.
    try cp.fire(2);
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try std.testing.expectEqual(@as(u64, 4), cp.last_size);
    try std.testing.expectEqual(@as(usize, 1), objects.items.items.len);

    // The next hit's projection (4 + 4) is past the cap: the cadence
    // doubles and nothing lands.
    try cp.fire(4);
    try std.testing.expectEqual(@as(u32, 4), cp.every);
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try std.testing.expectEqual(@as(usize, 1), objects.items.items.len);

    // The next hit at the doubled cadence still projects over: it
    // doubles again.
    try cp.fire(8);
    try std.testing.expectEqual(@as(u32, 8), cp.every);
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try std.testing.expectEqual(@as(usize, 1), objects.items.items.len);
}

test "a checkpoint alone past the cap refuses the run" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.deinit();
    var objects: Objects = .{ .gpa = gpa };
    defer objects.deinit();

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);
    rec.objects = objects.objects();

    var saved: test_scheduler.State = .{};
    var cp = test_controller(&rec, &saved, &objects, 1);
    cp.object_cap = 3;

    // The first checkpoint lands at 4 bytes; the cap cannot take a
    // second one whatever cadence runs, so the next hit refuses.
    try cp.fire(1);
    try std.testing.expectEqual(@as(u64, 4), cp.last_size);
    try std.testing.expectError(error.HistoryFull, cp.fire(2));
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try std.testing.expectEqual(@as(usize, 1), objects.items.items.len);
}

test "a replayed or stopped history takes no checkpoint, object or count" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.deinit();
    var objects: Objects = .{ .gpa = gpa };
    defer objects.deinit();

    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    rec.observe(0);
    rec.objects = objects.objects();
    var saved: test_scheduler.State = .{};
    var cp = test_controller(&rec, &saved, &objects, 2);
    try cp.fire(2);
    const bytes_before = sink.bytes.items.len;
    const object_bytes = rec.object_bytes;
    const history_bytes = rec.history_bytes;

    // A seek or a forward play over the recorded past passes the same rounds.
    rec.replaying = true;
    try cp.fire(4);
    try cp.fire(6);
    try rec.checkpoint(.{ .position = test_position, .seq = 0 }, 9, "ckpt");
    try rec.commit(1);
    try std.testing.expectEqual(@as(usize, 1), objects.items.items.len);
    try std.testing.expectEqual(@as(u32, 1), cp.next_id);
    try std.testing.expectEqual(object_bytes, rec.object_bytes);
    try std.testing.expectEqual(history_bytes, rec.history_bytes);
    try std.testing.expectEqual(bytes_before, sink.bytes.items.len);

    // Live again, the next round is checkpointed as before.
    rec.replaying = false;
    try cp.fire(8);
    try std.testing.expectEqual(@as(u32, 2), cp.next_id);

    rec.stopped = true;
    try cp.fire(10);
    try std.testing.expectEqual(@as(u32, 2), cp.next_id);
    try std.testing.expectEqual(@as(usize, 2), objects.items.items.len);
}

const FakeClock = struct {
    ns: u64 = 0,
    fn now(context: *anyopaque) u64 {
        return @as(*FakeClock, @ptrCast(@alignCast(context))).ns;
    }
};

test "caller clock groups complete checkpoints after durable CP0" {
    const gpa = std.testing.allocator;
    var sink: Sink = .{ .gpa = gpa };
    defer sink.deinit();
    var objects: Objects = .{ .gpa = gpa };
    defer objects.deinit();
    var rec = try recorder_mod.Recorder.init(gpa, sink.storage(), .{});
    defer rec.deinit();
    var clock = FakeClock{};
    // The same test compiles on the old production source for a red control.
    if (@hasField(recorder_mod.Recorder, "clock")) rec.clock = .{ .context = &clock, .nowFn = FakeClock.now };
    rec.observe(0);
    rec.objects = objects.objects();
    var saved: test_scheduler.State = .{};
    var cp = test_controller(&rec, &saved, &objects, 1);
    try cp.checkpointNow();
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);
    clock.ns = 249 * std.time.ns_per_ms;
    try cp.fire(1);
    try cp.fire(2);
    try std.testing.expectEqual(@as(usize, 1), sink.flushes);
    try std.testing.expect(rec.pendingBytes() > 0);
    try std.testing.expectEqual(@as(usize, 3), objects.syncs);
    clock.ns = 250 * std.time.ns_per_ms;
    try cp.fire(3);
    try std.testing.expectEqual(@as(usize, 2), sink.flushes);
    try std.testing.expectEqual(@as(usize, 0), rec.pendingBytes());
    const recovered = try logScan(sink.bytes.items);
    try std.testing.expectEqual(@as(usize, 4), recovered);
}

fn logScan(bytes: []const u8) !usize {
    const Ignore = struct {
        fn visit(_: void, _: test_log.Boundary) void {}
    };
    return (try test_log.scan(bytes, {}, Ignore.visit)).frames;
}
