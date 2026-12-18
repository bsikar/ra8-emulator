//! Prefetch policy and bookkeeping: which checkpoint snapshots may be
//! loaded ahead of a seek, how many at once, and which results still count.
//!
//! This file is the state machine only. It holds no thread and no lock:
//! the application that owns the worker threads serialises calls to it,
//! and runs `load` on a worker. A worker reads immutable objects through
//! `ObjectSource` and hands the bytes back with `finish`; it never touches
//! the live session, never runs the machine and never mutates what it
//! loaded, so prefetch cannot execute concurrently with Session execution.
//!
//! Budget (the session's RAM budget table): workers draw on the
//! checkpoints' share, 5/8 of the budget, in fixed shares of 128 MiB each.
//! A 1 GiB budget allows several workers, 512 MiB at most one, and 256 MiB
//! and the 128 MiB floor none.
//!
//! Epochs: every transport command bumps the epoch. A request still
//! queued is dropped by the bump, and a worker's result carries the epoch
//! it started in, so a result that comes back after a newer command is
//! discarded instead of kept.
const std = @import("std");

const ObjectId = @import("object_id.zig").ObjectId;
const test_object_id = @import("object_id.zig");

pub const mib: u64 = 1024 * 1024;
/// The memory one worker's snapshot may take.
pub const default_share: u64 = 128 * mib;

pub const Error = error{ Disabled, OverBudget, NotFound, BadHash, OutOfMemory };

pub const Config = struct {
    /// Workers allowed at once; zero disables prefetch.
    workers: u32,
    /// Bytes one worker reserves.
    share: u64,
    /// Bytes the in-flight, queued and ready snapshots may hold together.
    capacity: u64,

    /// The configuration a RAM budget allows.
    pub fn forBudget(ram_budget: u64, share: u64) Config {
        const capacity = ram_budget / 8 * 5;
        const fit: u64 = if (share == 0) 0 else capacity / share;
        const workers: u64 = if (ram_budget >= 1024 * mib)
            fit
        else if (ram_budget >= 512 * mib)
            @min(fit, 1)
        else
            0;
        return .{ .workers = @intCast(@min(workers, 64)), .share = share, .capacity = capacity };
    }
};

/// One checkpoint snapshot to load: the checkpoint and the object that
/// pins its state.
pub const Request = struct {
    id: u32,
    object: ObjectId,
};

/// A claimed request and the epoch it was claimed in.
pub const Job = struct {
    request: Request,
    epoch: u64,
};

/// What `finish` did with a result.
pub const Finished = enum { kept, stale, over_budget };

/// Read-only access to immutable objects. `hash` names the digest the
/// store files its objects under; a store that names them another way
/// than the content-addressed engine does supplies its own.
pub const ObjectSource = struct {
    context: *anyopaque,
    read: *const fn (context: *anyopaque, allocator: std.mem.Allocator, object: ObjectId) Error![]u8,
    hash: *const fn (bytes: []const u8) ObjectId = &ObjectId.compute,
};

/// A worker's body: reads the snapshot and refuses bytes that do not hash
/// to the object they were asked under. The caller owns the result.
pub fn load(allocator: std.mem.Allocator, source: ObjectSource, job: Job) Error![]u8 {
    const bytes = try source.read(source.context, allocator, job.request.object);
    errdefer allocator.free(bytes);
    if (!source.hash(bytes).eql(job.request.object)) return Error.BadHash;
    return bytes;
}

const Ready = struct { id: u32, object: ObjectId, bytes: []u8 };

pub const Prefetch = struct {
    allocator: std.mem.Allocator,
    config: Config,
    epoch: u64 = 0,
    queue: std.ArrayList(Request) = .empty,
    claimed: std.ArrayList(Job) = .empty,
    ready: std.ArrayList(Ready) = .empty,
    ready_bytes: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Config) Prefetch {
        return .{ .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *Prefetch) void {
        for (self.ready.items) |entry| {
            self.allocator.free(entry.bytes);
        }
        self.ready.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.claimed.deinit(self.allocator);
        self.* = undefined;
    }

    /// Queues a snapshot. Asking again for one already queued, running or
    /// ready is a no-op.
    pub fn request(self: *Prefetch, req: Request) Error!void {
        if (self.config.workers == 0) return Error.Disabled;
        if (self.known(req.id)) return;
        if (self.committed() + self.config.share > self.config.capacity) return Error.OverBudget;
        try self.queue.append(self.allocator, req);
    }

    /// Hands the oldest queued request to a worker, if a worker slot and
    /// the share allow.
    pub fn claim(self: *Prefetch) Error!?Job {
        if (self.queue.items.len == 0 or self.claimed.items.len >= self.config.workers) return null;
        const job: Job = .{ .request = self.queue.items[0], .epoch = self.epoch };
        try self.claimed.append(self.allocator, job);
        _ = self.queue.orderedRemove(0);
        return job;
    }

    /// A worker's result. Takes ownership of `bytes`: kept for `take`, or
    /// freed when the epoch has moved on or the snapshot no longer fits.
    pub fn finish(self: *Prefetch, job: Job, bytes: []u8) Error!Finished {
        self.release(job);
        if (job.epoch != self.epoch) {
            self.allocator.free(bytes);
            return .stale;
        }
        const room = self.config.capacity -| (self.ready_bytes + self.reservedShares());
        if (bytes.len > room) {
            self.allocator.free(bytes);
            return .over_budget;
        }
        self.ready.append(
            self.allocator,
            .{ .id = job.request.id, .object = job.request.object, .bytes = bytes },
        ) catch |err| {
            self.allocator.free(bytes);
            return err;
        };
        self.ready_bytes += bytes.len;
        return .kept;
    }

    /// A worker that could not load: frees its slot, keeps nothing.
    pub fn fail(self: *Prefetch, job: Job) void {
        self.release(job);
    }

    /// A transport command ran: drops what is queued and makes every
    /// running worker's result stale. Returns the new epoch.
    pub fn bump(self: *Prefetch) u64 {
        self.epoch += 1;
        self.queue.clearRetainingCapacity();
        return self.epoch;
    }

    /// Takes a loaded snapshot, transferring ownership to the caller.
    pub fn take(self: *Prefetch, id: u32) ?[]u8 {
        for (self.ready.items, 0..) |entry, i| {
            if (entry.id != id) continue;
            _ = self.ready.orderedRemove(i);
            self.ready_bytes -= entry.bytes.len;
            return entry.bytes;
        }
        return null;
    }

    /// Takes the loaded snapshot of `object`, whichever checkpoint asked
    /// for it, transferring ownership to the caller.
    pub fn takeObject(self: *Prefetch, object: ObjectId) ?[]u8 {
        for (self.ready.items) |entry| {
            if (entry.object.eql(object)) return self.take(entry.id);
        }
        return null;
    }

    pub fn running(self: *const Prefetch) usize {
        return self.claimed.items.len;
    }

    pub fn queued(self: *const Prefetch) usize {
        return self.queue.items.len;
    }

    pub fn readyCount(self: *const Prefetch) usize {
        return self.ready.items.len;
    }

    pub fn hasReadyObject(self: *const Prefetch, object: ObjectId) bool {
        for (self.ready.items) |entry| {
            if (entry.object.eql(object)) return true;
        }
        return false;
    }

    fn release(self: *Prefetch, job: Job) void {
        for (self.claimed.items, 0..) |held, i| {
            if (held.request.id == job.request.id and held.epoch == job.epoch) {
                _ = self.claimed.orderedRemove(i);
                return;
            }
        }
    }

    fn reservedShares(self: *const Prefetch) u64 {
        return (self.queue.items.len + self.claimed.items.len) * self.config.share;
    }

    fn committed(self: *const Prefetch) u64 {
        return self.ready_bytes + self.reservedShares();
    }

    fn known(self: *const Prefetch, id: u32) bool {
        for (self.queue.items) |req| if (req.id == id) return true;
        for (self.claimed.items) |job| if (job.request.id == id) return true;
        for (self.ready.items) |entry| if (entry.id == id) return true;
        return false;
    }
};

const test_self = @This();

const test_prefetch = test_self;
const test_ObjectId = test_object_id.ObjectId;
const test_mib = test_prefetch.mib;

test "budget scales workers: 1 GiB allowed, 512 MiB one, 256 MiB and the floor none" {
    const gib = test_prefetch.Config.forBudget(1024 * test_mib, test_prefetch.default_share);
    try std.testing.expectEqual(@as(u64, 640 * test_mib), gib.capacity);
    try std.testing.expectEqual(@as(u32, 5), gib.workers);
    const half = test_prefetch.Config.forBudget(512 * test_mib, test_prefetch.default_share);
    try std.testing.expectEqual(@as(u64, 320 * test_mib), half.capacity);
    try std.testing.expectEqual(@as(u32, 1), half.workers);
    try std.testing.expectEqual(
        @as(u32, 0),
        test_prefetch.Config.forBudget(256 * test_mib, test_prefetch.default_share).workers,
    );
    try std.testing.expectEqual(
        @as(u32, 0),
        test_prefetch.Config.forBudget(128 * test_mib, test_prefetch.default_share).workers,
    );
    try std.testing.expectEqual(@as(u64, 128 * test_mib), gib.share);
}

test "a disabled budget refuses every request" {
    var p = test_prefetch.Prefetch.init(
        std.testing.allocator,
        test_prefetch.Config.forBudget(256 * test_mib, test_prefetch.default_share),
    );
    defer p.deinit();
    try std.testing.expectError(test_prefetch.Error.Disabled, p.request(.{ .id = 1, .object = test_ObjectId.zero }));
}

fn small(workers: u32, shares: u64) test_prefetch.Config {
    return .{ .workers = workers, .share = 100, .capacity = 100 * shares };
}

test "requests are bounded by the share capacity" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(8, 2));
    defer p.deinit();
    try p.request(.{ .id = 1, .object = test_ObjectId.zero });
    try p.request(.{ .id = 2, .object = test_ObjectId.zero });
    try std.testing.expectError(test_prefetch.Error.OverBudget, p.request(.{ .id = 3, .object = test_ObjectId.zero }));
    // Asking again for one already queued is a no-op, not a refusal.
    try p.request(.{ .id = 2, .object = test_ObjectId.zero });
    try std.testing.expectEqual(@as(usize, 2), p.queued());
}

test "running workers never exceed the clamp" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(2, 8));
    defer p.deinit();
    for (1..5) |i| {
        try p.request(.{ .id = @intCast(i), .object = test_ObjectId.zero });
    }
    const a = (try p.claim()).?;
    const b = (try p.claim()).?;
    try std.testing.expect((try p.claim()) == null);
    try std.testing.expectEqual(@as(usize, 2), p.running());
    p.fail(a);
    const c = (try p.claim()).?;
    try std.testing.expectEqual(@as(u32, 3), c.request.id);
    p.fail(b);
    p.fail(c);
    try std.testing.expectEqual(@as(usize, 0), p.running());
}

test "a result in the current epoch is kept and taken once" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(1, 4));
    defer p.deinit();
    try p.request(.{ .id = 7, .object = test_ObjectId.zero });
    const job = (try p.claim()).?;
    const bytes = try std.testing.allocator.dupe(u8, "snapshot");
    try std.testing.expectEqual(test_prefetch.Finished.kept, try p.finish(job, bytes));
    const got = p.take(7).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("snapshot", got);
    try std.testing.expect(p.take(7) == null);
}

test "a result that returns after a new command is discarded" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(1, 4));
    defer p.deinit();
    try p.request(.{ .id = 7, .object = test_ObjectId.zero });
    const job = (try p.claim()).?;
    try std.testing.expectEqual(@as(u64, 1), p.bump());
    const bytes = try std.testing.allocator.dupe(u8, "stale");
    try std.testing.expectEqual(test_prefetch.Finished.stale, try p.finish(job, bytes));
    try std.testing.expect(p.take(7) == null);
    try std.testing.expectEqual(@as(usize, 0), p.running());
}

test "a new command cancels what is still queued" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(1, 4));
    defer p.deinit();
    try p.request(.{ .id = 1, .object = test_ObjectId.zero });
    try p.request(.{ .id = 2, .object = test_ObjectId.zero });
    _ = p.bump();
    try std.testing.expectEqual(@as(usize, 0), p.queued());
    try std.testing.expect((try p.claim()) == null);
}

test "a snapshot larger than the room left is dropped" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(1, 2));
    defer p.deinit();
    try p.request(.{ .id = 1, .object = test_ObjectId.zero });
    const job = (try p.claim()).?;
    const big = try std.testing.allocator.alloc(u8, 250);
    try std.testing.expectEqual(test_prefetch.Finished.over_budget, try p.finish(job, big));
    try std.testing.expect(p.take(1) == null);
}

const Store = struct {
    bytes: []const u8,

    fn source(self: *Store) test_prefetch.ObjectSource {
        return .{ .context = self, .read = read };
    }

    fn read(ctx: *anyopaque, allocator: std.mem.Allocator, object: test_ObjectId) test_prefetch.Error![]u8 {
        _ = object;
        const self: *Store = @ptrCast(@alignCast(ctx));
        return allocator.dupe(u8, self.bytes) catch return test_prefetch.Error.OutOfMemory;
    }
};

test "load verifies the object hash and refuses forged bytes" {
    var store: Store = .{ .bytes = "real bytes" };
    const good: test_prefetch.Job = .{
        .request = .{ .id = 1, .object = test_ObjectId.compute("real bytes") },
        .epoch = 0,
    };
    const bytes = try test_prefetch.load(std.testing.allocator, store.source(), good);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("real bytes", bytes);

    const forged: test_prefetch.Job = .{
        .request = .{ .id = 2, .object = test_ObjectId.compute("other") },
        .epoch = 0,
    };
    try std.testing.expectError(
        test_prefetch.Error.BadHash,
        test_prefetch.load(std.testing.allocator, store.source(), forged),
    );
}

test "a ready snapshot is taken by its object, once" {
    var p = test_prefetch.Prefetch.init(std.testing.allocator, small(1, 4));
    defer p.deinit();
    const object = test_ObjectId.compute("snapshot");
    try p.request(.{ .id = 9, .object = object });
    const job = (try p.claim()).?;
    const bytes = try std.testing.allocator.dupe(u8, "snapshot");
    try std.testing.expectEqual(test_prefetch.Finished.kept, try p.finish(job, bytes));
    try std.testing.expect(p.takeObject(test_ObjectId.compute("other")) == null);
    const got = p.takeObject(object).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("snapshot", got);
    try std.testing.expect(p.takeObject(object) == null);
}

fn firstByte(bytes: []const u8) test_ObjectId {
    var id = test_ObjectId.zero;
    id.bytes[0] = bytes[0];
    return id;
}

test "a source that files objects under its own digest is verified with it" {
    var store: Store = .{ .bytes = "real bytes" };
    var source = store.source();
    source.hash = &firstByte;
    const job: test_prefetch.Job = .{ .request = .{ .id = 1, .object = firstByte("r") }, .epoch = 0 };
    const bytes = try test_prefetch.load(std.testing.allocator, source, job);
    defer std.testing.allocator.free(bytes);
    const wrong: test_prefetch.Job = .{ .request = .{ .id = 2, .object = firstByte("x") }, .epoch = 0 };
    try std.testing.expectError(test_prefetch.Error.BadHash, test_prefetch.load(std.testing.allocator, source, wrong));
}
