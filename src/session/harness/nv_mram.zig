//! Nonvolatile extra-MRAM backing for a harness session.
//!
//! Hydrates persisted OTP option cells and hardware anti-rollback counters on
//! startup and flushes committed MACI mutations atomically through the
//! host-provided `file_ops.StateStore`. Kept strictly separate from debugger
//! snapshots, which perform host-controlled time travel rather than modeling
//! power-cycle persistence.
const std = @import("std");

const file_ops = @import("../file_ops.zig");
const files = @import("files.zig");
const mram_mod = @import("ra8_chip").periph.mram;
const state_mod = @import("../board/state.zig");

const Mram = mram_mod.Mram;

pub const max_bytes: usize = 1024 * 1024;
pub const RollbackPolicy = state_mod.NvMramPolicy;

pub const Store = struct {
    allocator: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    dir: ?[]const u8 = null,
    name: ?[]const u8 = null,
    store: ?file_ops.StateStore = null,
    rollback_policy: RollbackPolicy = .keep_host,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: ?[]const u8,
        name: ?[]const u8,
        ops: ?file_ops.Ops,
    ) Store {
        return initWithPolicy(allocator, io, dir, name, ops, .keep_host);
    }

    pub fn initWithPolicy(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: ?[]const u8,
        name: ?[]const u8,
        ops: ?file_ops.Ops,
        rollback_policy: RollbackPolicy,
    ) Store {
        return .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .name = name,
            .store = if (ops) |held| held.state else null,
            .rollback_policy = rollback_policy,
        };
    }

    pub fn hook(self: *Store) state_mod.NvMramHook {
        return .{
            .context = self,
            .policy = self.rollback_policy,
            .syncFn = syncThunk,
        };
    }

    pub fn syncToHost(self: *Store, mram: *const Mram) anyerror!void {
        if (self.name == null or self.store == null) return;
        const encoded = try mram_mod.persist.encode(self.allocator, &mram.otp, mram.counters);
        defer self.allocator.free(encoded);
        try commit(self, encoded);
    }

    fn syncThunk(context: *anyopaque, mram: *const Mram) anyerror!void {
        const self: *Store = @ptrCast(@alignCast(context));
        return self.syncToHost(mram);
    }

    /// Load existing nonvolatile extra-MRAM state if present and bind the
    /// write-through commit hook. Missing files start virgin; unreadable or
    /// corrupted files fail closed.
    pub fn loadAndBind(self: *Store, mram: *Mram) anyerror!void {
        const name = self.name orelse return;
        try files.bareName(name);
        const store = self.store orelse return error.NoStateFiles;
        const loaded = store.restore(self.io, self.allocator, self.dir, name, max_bytes) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (loaded) |bytes| {
            defer self.allocator.free(bytes);
            try mram.loadPersisted(bytes);
        }
        mram.backing = .{ .context = self, .commitFn = commit };
    }

    const Payload = struct { bytes: []const u8 };

    fn writeBytes(context: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        const payload: *const Payload = @ptrCast(@alignCast(context));
        try writer.writeAll(payload.bytes);
    }

    fn commit(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Store = @ptrCast(@alignCast(context));
        const name = self.name orelse return error.NoStateFiles;
        const store = self.store orelse return error.NoStateFiles;
        var payload: Payload = .{ .bytes = bytes };
        try store.save(self.io, self.dir, name, &payload, writeBytes);
    }
};
