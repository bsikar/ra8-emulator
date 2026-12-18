//! The RAM-only history a served session records through when it keeps
//! no history root (`--history off`): the same recorder interfaces the
//! disk bind answers, backed by allocator-owned bytes and capped by the
//! application's RAM share, so an off history keeps its checkpoint and
//! window ability while nothing it writes lands on the host's disk
//! (RA8EMU-1196).
const std = @import("std");

const object_reuse = @import("ra8_session").history_object_reuse;
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
const session_recorder = @import("ra8_session").history_recorder;

/// A checkpoint object's stored bytes, keyed by its 32-character name.
const Named = struct { name: [32]u8, bytes: []u8 };

/// The recorder's host side for a history that never touches the disk.
/// Its budget answers with this history's own remaining share the way a
/// volume watch would answer with the volume's, so the recorder's usual
/// checks refuse at the share's edge and warn at 80% of it.
pub const RamHistory = struct {
    gpa: std.mem.Allocator,
    /// The RAM share this history may take, the budget's cap.
    share: u64,
    log_bytes: std.ArrayList(u8) = .empty,
    objects: std.ArrayList(Named) = .empty,
    index: std.AutoHashMap([32]u8, usize),
    object_bytes: u64 = 0,
    /// The shapes the harness's open options take; all point into this
    /// history, which stays put until deinit.
    storage: session_recorder.Storage = undefined,
    object_space: session_recorder.Objects = undefined,
    budget: session_recorder.Budget = undefined,

    /// Open a RAM-only history under `share` bytes, the application's
    /// RAM share for this session (the host budget's ram answer).
    pub fn open(gpa: std.mem.Allocator, share: u64) !*RamHistory {
        const self = try gpa.create(RamHistory);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .share = share, .index = std.AutoHashMap([32]u8, usize).init(gpa) };
        self.storage = .{ .context = self, .append = &appendLog, .flush = &flushLog, .truncate = &truncateLog };
        self.object_space = .{
            .context = self,
            .put = &putObject,
            .sync = &syncObjects,
            .putPacked = &putPackedObject,
        };
        self.budget = .{ .context = self, .free = &freeRam, .cap = share, .floor = 0, .relief = null };
        return self;
    }

    pub fn deinit(self: *RamHistory) void {
        self.log_bytes.deinit(self.gpa);
        for (self.objects.items) |one| {
            self.gpa.free(one.bytes);
        }
        self.objects.deinit(self.gpa);
        self.index.deinit();
        self.gpa.destroy(self);
    }

    /// The bytes this history holds, its log and its objects together.
    pub fn used(self: *const RamHistory) u64 {
        return self.log_bytes.items.len + self.object_bytes;
    }

    /// The bytes one name holds, or null when nothing was put under it.
    pub fn get(self: *const RamHistory, name: []const u8) ?[]const u8 {
        if (name.len != 32) return null;
        const key: *const [32]u8 = @ptrCast(name.ptr);
        const idx = self.index.get(key.*) orelse return null;
        return self.objects.items[idx].bytes;
    }

    fn appendLog(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *RamHistory = @ptrCast(@alignCast(context));
        try self.log_bytes.appendSlice(self.gpa, bytes);
    }

    fn flushLog(context: *anyopaque) anyerror!void {
        _ = context;
    }

    fn truncateLog(context: *anyopaque, len: u64) anyerror!void {
        const self: *RamHistory = @ptrCast(@alignCast(context));
        self.log_bytes.shrinkRetainingCapacity(@intCast(len));
    }

    fn putObject(
        context: *anyopaque,
        kind: session_recorder.Objects.Kind,
        name: []const u8,
        bytes: []const u8,
    ) anyerror!void {
        const self: *RamHistory = @ptrCast(@alignCast(context));
        if (self.get(name)) |old| return object_reuse.validate(self.gpa, kind, old, bytes);
        try self.insertNamed(name, bytes);
    }

    fn putPackedObject(context: *anyopaque, id: [16]u8, bytes: []const u8) anyerror!void {
        const self: *RamHistory = @ptrCast(@alignCast(context));
        const hex = std.fmt.bytesToHex(id, .lower);
        if (self.get(&hex)) |old| {
            if (!std.mem.eql(u8, old, bytes)) return error.ObjectConflict;
            return;
        }
        try self.insertNamed(&hex, bytes);
    }

    fn insertNamed(self: *RamHistory, name: []const u8, bytes: []const u8) !void {
        var slot: Named = .{ .name = undefined, .bytes = try self.gpa.dupe(u8, bytes) };
        errdefer self.gpa.free(slot.bytes);
        std.debug.assert(name.len == slot.name.len);
        @memcpy(&slot.name, name);
        const idx = self.objects.items.len;
        try self.index.ensureUnusedCapacity(1);
        try self.objects.append(self.gpa, slot);
        self.index.putAssumeCapacity(slot.name, idx);
        self.object_bytes += bytes.len;
    }

    fn syncObjects(context: *anyopaque) anyerror!void {
        _ = context;
    }

    /// The RAM this history may still take: the share's remainder, read
    /// fresh per check the way a volume's free space would be.
    fn freeRam(context: *anyopaque) anyerror!u64 {
        const self: *RamHistory = @ptrCast(@alignCast(context));
        return self.share -| self.used();
    }
};

const ram_mod = @This();

test "the RAM history takes the log's appends and answers the share's remainder" {
    const gpa = std.testing.allocator;
    const share: u64 = 1024;
    const ram = try ram_mod.RamHistory.open(gpa, share);
    defer ram.deinit();
    try std.testing.expectEqual(share, ram.budget.cap);
    try std.testing.expectEqual(@as(u64, 0), ram.budget.floor);
    try std.testing.expectEqual(@as(u64, share), try ram.budget.free(ram.budget.context));

    try ram.storage.append(ram.storage.context, "first frame");
    try ram.storage.append(ram.storage.context, " second");
    try ram.storage.flush(ram.storage.context);
    try std.testing.expectEqualStrings("first frame second", ram.log_bytes.items);
    try std.testing.expectEqual(@as(u64, 18), ram.used());
    try std.testing.expectEqual(@as(u64, share - 18), try ram.budget.free(ram.budget.context));

    try ram.storage.truncate(ram.storage.context, 5);
    try std.testing.expectEqualStrings("first", ram.log_bytes.items);
    try std.testing.expectEqual(@as(u64, 5), ram.used());
}

test "the RAM history keeps objects under their names" {
    const gpa = std.testing.allocator;
    const ram = try ram_mod.RamHistory.open(gpa, 4096);
    defer ram.deinit();
    try ram.object_space.put(ram.object_space.context, .data, "0123456789abcdef0123456789abcdef", "checkpoint bytes");
    try ram.object_space.sync(ram.object_space.context);
    try std.testing.expectEqualStrings("checkpoint bytes", ram.get("0123456789abcdef0123456789abcdef").?);
    try std.testing.expect(ram.get("ffffffffffffffffffffffffffffffff") == null);
    try std.testing.expectEqual(@as(u64, 16), ram.used());
}

test "the share's remainder never dips below zero" {
    const gpa = std.testing.allocator;
    const ram = try ram_mod.RamHistory.open(gpa, 8);
    defer ram.deinit();
    try ram.storage.append(ram.storage.context, "way more than eight");
    try std.testing.expectEqual(@as(u64, 0), try ram.budget.free(ram.budget.context));
}

test "RAM object reuse retains first bytes without duplicate allocation or collision acceptance" {
    const ram = try ram_mod.RamHistory.open(std.testing.allocator, 4096);
    defer ram.deinit();
    const name = "0123456789abcdef0123456789abcdef";
    try ram.object_space.put(ram.object_space.context, .data, name, "original");
    try ram.object_space.put(ram.object_space.context, .data, name, "original");
    try std.testing.expectEqual(@as(u64, 8), ram.used());
    try std.testing.expectError(
        error.ObjectConflict,
        ram.object_space.put(ram.object_space.context, .data, name, "Original"),
    );
    try std.testing.expectEqualStrings("original", ram.get(name).?);
    try std.testing.expectEqual(@as(u64, 8), ram.used());
}

const recorder_mod = ra8_session.history_recorder;
const record = ra8_session.history_record;
const scheduler = ra8_chip.core.scheduler;

const base: scheduler.Position = .{ .branch = 1, .r = 4, .phase = .cpu0, .o = 0, .gap = .retired };

fn header(seq: u32) record.Header {
    return .{ .position = base, .seq = seq };
}

/// The name the recorder writes a checkpoint under: the hex of the
/// first 128 bits of the bytes' SHA-256, the same digest the disk bind's
/// object space files.
fn checkpointName(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var name: [32]u8 = undefined;
    for (digest[0..16], 0..) |byte, i| {
        _ = std.fmt.bufPrint(name[i * 2 ..][0..2], "{x:0>2}", .{byte}) catch |err| @panic(@errorName(err));
    }
    return name;
}

test "an off history records the run through RAM alone and needs no disk" {
    const gpa = std.testing.allocator;
    const share: u64 = 1 << 20;
    const ram = try ram_mod.RamHistory.open(gpa, share);
    defer ram.deinit();
    var rec = try recorder_mod.Recorder.init(gpa, ram.storage, .{});
    defer rec.deinit();
    rec.objects = ram.object_space;
    rec.disk = ram.budget;
    rec.observe(0);
    try rec.recordBoundary(header(1), .{ .what = .c6_bytes, .body = "first" });
    try rec.recordBoundary(header(2), .{ .what = .c6_bytes, .body = "second" });
    try rec.checkpoint(header(3), 5, "checkpoint-state");
    try rec.recordBoundary(header(4), .{ .what = .c6_bytes, .body = "third" });
    try rec.commit(1);

    // The whole run lives in this history's own bytes: the committed log
    // and the one checkpoint object, and nothing else in the process
    // wrote anywhere.
    try std.testing.expect(ram.log_bytes.items.len > 0);
    try std.testing.expectEqual(@as(usize, 1), ram.objects.items.len);
    try std.testing.expectEqualStrings("checkpoint-state", ram.get(&checkpointName("checkpoint-state")).?);
    // The budget counts exactly what the history holds, read fresh.
    try std.testing.expectEqual(ram.used(), share - (try ram.budget.free(ram.budget.context)));
}

test "an off history stops with history_full at its share and the retry lands when room returns" {
    const gpa = std.testing.allocator;
    const share: u64 = 256;
    const ram = try ram_mod.RamHistory.open(gpa, share);
    defer ram.deinit();
    var rec = try recorder_mod.Recorder.init(gpa, ram.storage, .{});
    defer rec.deinit();
    rec.objects = ram.object_space;
    rec.disk = ram.budget;
    rec.observe(0);

    // A batch the share takes lands.
    try rec.recordBoundary(header(1), .{ .what = .c6_bytes, .body = "fits" });
    try rec.commit(1);
    const held = ram.log_bytes.items.len;
    try std.testing.expect(held > 0);

    // A batch the share cannot take refuses with history_full before
    // any byte moves: the storage stays at the committed length and the
    // batch stays staged for a later retry.
    // A body far larger than the share, built without the repetition
    // operator so the line stays plain.
    var big: [400]u8 = undefined;
    @memset(&big, 'x');
    try rec.recordBoundary(header(2), .{ .what = .c6_bytes, .body = &big });
    try std.testing.expectError(error.HistoryFull, rec.commit(2));
    try std.testing.expectEqual(held, ram.log_bytes.items.len);
    try std.testing.expect(rec.pendingBytes() > 0);

    // The relief frees memory: the share's remainder is read fresh per
    // check, the way a volume's free space is, and the recorder's copy
    // of the budget takes the widened share the same way a volume watch
    // would take a bigger volume, so the same batch lands unchanged.
    ram.share = 1 << 20;
    rec.disk.?.cap = 1 << 20;
    try rec.commit(2);
    try std.testing.expect(ram.log_bytes.items.len > held);
    try std.testing.expectEqual(@as(usize, 0), rec.pendingBytes());
}
