//! A served session's prefetch (row 23): when the session keeps its
//! history on disk, the application opens a pool sized from the host RAM
//! budget, attaches it to the session, hooks it to the transport so a
//! seek loads the checkpoints near its target ahead of time, and lets the
//! history bridge take a loaded snapshot instead of reading it again.
//! A RAM-only history has nothing to load ahead, so it gets no pool.

const std = @import("std");

const history_resources = @import("ra8_host").history.resources;
const history_storage = @import("ra8_host").history.storage;
const hook_mod = @import("prefetch_hook.zig");
const pool_mod = @import("prefetch_pool.zig");
const ra8_session = @import("ra8_session");
const served_setup = @import("served_setup.zig");

/// The pool and the transport hook that drives it.
pub const Wired = struct {
    pool: *pool_mod.Pool,
    hook: hook_mod.Hook,
};

/// Opens the pool for a disk-backed history and binds it everywhere it is
/// read; a session without one is left as it was. Call after the bridge
/// is bound.
pub fn attach(self: *served_setup.Served, ram_budget: ?u64) !void {
    const bind = self.history orelse return;
    const budget = try history_resources.ramBudget(ram_budget);
    const store = history_storage.Store.from(&bind.session);
    const pool = try pool_mod.Pool.open(self.gpa, self.io, budget, store);
    errdefer pool.close();
    const wired = try self.gpa.create(Wired);
    const session = self.owner.session();
    const bridge_ptr = if (self.bridge) |*b| b else null;
    wired.* = .{ .pool = pool, .hook = .{ .pool = pool, .session = session, .bridge = bridge_ptr } };
    self.prefetch = wired;
    session.attachPrefetch(&pool.state);
    self.context.transport.?.hook = wired.hook.hook();
    if (self.bridge) |*bridge| bridge.prefetched = pool;
}

/// Unbinds and closes the pool, joining its workers; call before the
/// history they read from closes.
pub fn detach(self: *served_setup.Served) void {
    const wired = self.prefetch orelse return;
    self.prefetch = null;
    if (self.context.transport) |t| t.hook = null;
    if (self.bridge) |*bridge| bridge.prefetched = null;
    self.owner.session().prefetch_pool = null;
    wired.pool.close();
    self.gpa.destroy(wired);
}

const setup = served_setup;
const transport = ra8_session.transport;
const seek_facts = ra8_session.history_seek_facts;
const prefetch = ra8_session.history_prefetch;
const mib = prefetch.mib;

const image = "tests/fixtures/dfu/dfu_bootloader.elf";

const FakeWall = struct {
    now_ns: u64 = 0,
    fn now(context: *anyopaque) u64 {
        const self: *FakeWall = @ptrCast(@alignCast(context));
        self.now_ns += 1_000_000;
        return self.now_ns;
    }
    fn wall(self: *FakeWall) transport.Wall {
        return .{ .context = self, .nowFn = now };
    }
};

/// A source that holds every read until released, so a test can move the
/// epoch while a worker is mid-load.
const Gate = struct {
    inner: prefetch.ObjectSource,
    object: ?pool_mod.ObjectId = null,
    entered: std.atomic.Value(u32) = .init(0),
    released: std.atomic.Value(bool) = .init(false),

    fn source(self: *Gate) prefetch.ObjectSource {
        return .{ .context = self, .read = &read, .hash = self.inner.hash };
    }

    fn read(context: *anyopaque, allocator: std.mem.Allocator, object: pool_mod.ObjectId) prefetch.Error![]u8 {
        const self: *Gate = @ptrCast(@alignCast(context));
        if (self.object) |held| if (!held.eql(object)) return self.inner.read(self.inner.context, allocator, object);
        _ = self.entered.fetchAdd(1, .acq_rel);
        while (!self.released.load(.acquire)) {
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch |err| @panic(@errorName(err));
        }
        return self.inner.read(self.inner.context, allocator, object);
    }
};

fn waitFor(pool: *pool_mod.Pool, comptime field: []const u8, want: u64) !void {
    for (0..5000) |_| {
        if (@field(pool.counts(), field) >= want) return;
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch |err| @panic(@errorName(err));
    }
    return error.Timeout;
}

/// Completion counts do not identify which concurrently loaded object is ready.
fn takeWhenReady(pool: *pool_mod.Pool, object: pool_mod.ObjectId) ![]u8 {
    for (0..5000) |_| {
        if (pool.take(object)) |bytes| return bytes;
        if (pool.counts().failed != 0) return error.PrefetchLoadFailed;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    return error.Timeout;
}

fn rootOf(gpa: std.mem.Allocator, temp: *std.testing.TmpDir) ![:0]u8 {
    return temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
}

fn seekTo(served: *setup.Served, gpa: std.mem.Allocator, index: usize) !void {
    const t = served.owner.transport();
    const bridge = t.history.?;
    const facts = try seek_facts.gather(gpa, try bridge.logBytes.?(bridge.context));
    defer gpa.free(facts.checkpoints);
    const at = facts.checkpoints[index].position;
    const text = try std.fmt.allocPrint(gpa, "{d}:{s}:{d}:{s}", .{ at.r, @tagName(at.phase), at.o, @tagName(at.gap) });
    defer gpa.free(text);
    var wall = FakeWall{};
    _ = try t.command(.{ .seek = .{ .target = text } });
    const pumped = try t.pump(wall.wall(), wall.now_ns + 4_000_000);
    try std.testing.expect(pumped.finished != null);
}

fn openWith(served: *setup.Served, gpa: std.mem.Allocator, root: []const u8, ram_mib: u64) !void {
    try served.open(
        gpa,
        std.testing.io,
        image,
        null,
        .{ .root = root, .checkpoint_every = 1, .ram_budget = ram_mib * mib },
    );
}

test "a 1 GiB budget starts prefetch workers and a 256 MiB budget starts none" {
    const gpa = std.testing.allocator;
    var big_dir = std.testing.tmpDir(.{});
    defer big_dir.cleanup();
    const big_root = try rootOf(gpa, &big_dir);
    defer gpa.free(big_root);
    var big: setup.Served = undefined;
    try openWith(&big, gpa, big_root, 1024);
    defer big.deinit();
    try std.testing.expectEqual(@as(usize, 5), big.prefetch.?.pool.workers());
    try std.testing.expect(big.owner.session().prefetch_pool != null);
    try std.testing.expect(big.owner.transport().hook != null);

    var mid_dir = std.testing.tmpDir(.{});
    defer mid_dir.cleanup();
    const mid_root = try rootOf(gpa, &mid_dir);
    defer gpa.free(mid_root);
    var mid: setup.Served = undefined;
    try openWith(&mid, gpa, mid_root, 512);
    defer mid.deinit();
    try std.testing.expectEqual(@as(usize, 1), mid.prefetch.?.pool.workers());

    var small_dir = std.testing.tmpDir(.{});
    defer small_dir.cleanup();
    const small_root = try rootOf(gpa, &small_dir);
    defer gpa.free(small_root);
    var small: setup.Served = undefined;
    try openWith(&small, gpa, small_root, 256);
    defer small.deinit();
    try std.testing.expectEqual(@as(usize, 0), small.prefetch.?.pool.workers());
    try std.testing.expectError(prefetch.Error.Disabled, small.owner.session().prefetch(.{ .id = 1, .object = .zero }));
}

test "a ram-only history opens no prefetch pool" {
    const gpa = std.testing.allocator;
    var served: setup.Served = undefined;
    try served.open(gpa, std.testing.io, image, null, .{ .ram_budget = 1024 * mib });
    defer served.deinit();
    try std.testing.expect(served.prefetch == null);
    try std.testing.expect(served.owner.session().prefetch_pool == null);
}

test "a seek loads the neighbouring checkpoints verified against their digest" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try rootOf(gpa, &temp);
    defer gpa.free(root);
    var served: setup.Served = undefined;
    try openWith(&served, gpa, root, 1024);
    defer served.deinit();
    const session = served.owner.session();
    _ = try session.run(.cpu0, .run);
    const pool = served.prefetch.?.pool;

    const hist = served.owner.transport().history.?;
    const facts = try seek_facts.gather(gpa, try hist.logBytes.?(hist.context));
    defer gpa.free(facts.checkpoints);
    try std.testing.expect(facts.checkpoints.len >= 3);

    const behind = pool_mod.ObjectId{ .bytes = facts.checkpoints[0].object };
    var gate: Gate = .{ .inner = pool.source, .object = behind };
    pool.source = gate.source();
    defer gate.released.store(true, .release);
    try seekTo(&served, gpa, 1);
    // Force the ahead object to finish first: aggregate progress cannot
    // establish that the behind object is ready.
    try waitFor(pool, "kept", 1);
    try std.testing.expect(pool.take(behind) == null);
    gate.released.store(true, .release);
    // The checkpoint behind the base came back verified against the digest
    // the recorder filed it under, and a restore consumes it once.
    const bytes = try takeWhenReady(pool, behind);
    defer gpa.free(bytes);
    try std.testing.expect(pool_mod.digest(bytes).eql(behind));
    try std.testing.expect(pool.take(behind) == null);
    try std.testing.expectEqual(@as(u64, 0), pool.counts().failed);
}

test "a result that returns after a newer command is discarded" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try rootOf(gpa, &temp);
    defer gpa.free(root);
    var served: setup.Served = undefined;
    try openWith(&served, gpa, root, 1024);
    defer served.deinit();
    const session = served.owner.session();
    _ = try session.run(.cpu0, .run);
    const pool = served.prefetch.?.pool;

    var gate: Gate = .{ .inner = pool.source };
    pool.source = gate.source();
    defer gate.released.store(true, .release);

    try seekTo(&served, gpa, 1);
    for (0..5000) |_| {
        if (gate.entered.load(.acquire) > 0) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch unreachable;
    }
    try std.testing.expect(gate.entered.load(.acquire) > 0);

    // Any later command moves the epoch while the load is still held.
    _ = try served.owner.transport().command(.pause);
    gate.released.store(true, .release);
    try waitFor(pool, "stale", 1);
    try std.testing.expectEqual(@as(u64, 0), pool.counts().kept);
}
