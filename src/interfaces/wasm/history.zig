//! Freestanding RAM-only history store, branch graph, fork router, and
//! transport bridge for `ra8_emulator.wasm` (RA8EMU-1611).
//!
//! Mirrors `src/interfaces/rpc/history_ram.zig` and `history_bridge.zig` using
//! only `std` and `ra8_session` so time-travel rewind (`seek`, `rcont`,
//! `step_back`, `branch_*`) runs in wasm32-freestanding without `ra8_host`.
const std = @import("std");

const api = @import("ra8_session").api;
const harness_mod = @import("ra8_session").harness;
const object_reuse = @import("ra8_session").history_object_reuse;
const seek_engine = @import("ra8_session").history_seek_engine;
const seek_facts = @import("ra8_session").history_seek_facts;
const session_branch = @import("ra8_session").history_branch;
const session_fork = @import("ra8_session").history_fork_router;
const session_recorder = @import("ra8_session").history_recorder;

pub const default_ram_share: u64 = 16 * 1024 * 1024;

const Named = struct { name: [32]u8, bytes: []u8 };

pub const WasmHistory = struct {
    gpa: std.mem.Allocator,
    share: u64,
    session: ?*api.Session = null,
    log_bytes: std.ArrayList(u8) = .empty,
    objects: std.ArrayList(Named) = .empty,
    index: std.AutoHashMap([32]u8, usize),
    object_bytes: u64 = 0,
    facts_scratch: ?seek_facts.Facts = null,
    graph: session_branch.BranchGraph,
    router: session_fork.ForkRouter = undefined,
    storage: session_recorder.Storage = undefined,
    object_space: session_recorder.Objects = undefined,
    budget: session_recorder.Budget = undefined,

    pub fn open(gpa: std.mem.Allocator, share: u64) !*WasmHistory {
        const self = try gpa.create(WasmHistory);
        errdefer gpa.destroy(self);
        var graph = try session_branch.BranchGraph.init(gpa);
        errdefer graph.deinit();
        self.* = .{
            .gpa = gpa,
            .share = share,
            .index = std.AutoHashMap([32]u8, usize).init(gpa),
            .graph = graph,
        };
        self.router = session_fork.ForkRouter.init(gpa, &self.graph);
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

    pub fn deinit(self: *WasmHistory) void {
        if (self.facts_scratch) |old| self.gpa.free(old.checkpoints);
        self.router.deinit();
        self.graph.deinit();
        self.log_bytes.deinit(self.gpa);
        for (self.objects.items) |one| {
            self.gpa.free(one.bytes);
        }
        self.objects.deinit(self.gpa);
        self.index.deinit();
        self.gpa.destroy(self);
    }

    /// Bind this history's fork router and transport bridge onto an opened harness.
    pub fn attach(self: *WasmHistory, h: *harness_mod.Harness) void {
        const sess = h.session();
        self.session = sess;
        sess.attachForkRouter(&self.router);
        h.transport().history = .{
            .context = self,
            .facts = &factsFn,
            .restore = &restoreFn,
            .logBytes = &logBytesFn,
            .readObject = &readObjectFn,
        };
    }

    pub fn used(self: *const WasmHistory) u64 {
        return self.log_bytes.items.len + self.object_bytes;
    }

    pub fn get(self: *const WasmHistory, name: []const u8) ?[]const u8 {
        if (name.len != 32) return null;
        const key: *const [32]u8 = @ptrCast(name.ptr);
        const idx = self.index.get(key.*) orelse return null;
        return self.objects.items[idx].bytes;
    }

    fn appendLog(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        try self.log_bytes.appendSlice(self.gpa, bytes);
    }

    fn flushLog(_: *anyopaque) anyerror!void {}

    fn truncateLog(context: *anyopaque, len: u64) anyerror!void {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        self.log_bytes.shrinkRetainingCapacity(@intCast(len));
    }

    fn putObject(
        context: *anyopaque,
        kind: session_recorder.Objects.Kind,
        name: []const u8,
        bytes: []const u8,
    ) anyerror!void {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        if (self.get(name)) |old| return object_reuse.validate(self.gpa, kind, old, bytes);
        try self.insertNamed(name, bytes);
    }

    fn putPackedObject(context: *anyopaque, id: [16]u8, bytes: []const u8) anyerror!void {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        const hex = std.fmt.bytesToHex(id, .lower);
        if (self.get(&hex)) |old| {
            if (!std.mem.eql(u8, old, bytes)) return error.ObjectConflict;
            return;
        }
        try self.insertNamed(&hex, bytes);
    }

    fn syncObjects(_: *anyopaque) anyerror!void {}

    fn freeRam(context: *anyopaque) anyerror!u64 {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        return self.share -| self.used();
    }

    fn insertNamed(self: *WasmHistory, name: []const u8, bytes: []const u8) !void {
        var slot: Named = .{ .name = undefined, .bytes = try self.gpa.dupe(u8, bytes) };
        errdefer self.gpa.free(slot.bytes);
        if (name.len != slot.name.len) return error.InvalidName;
        @memcpy(&slot.name, name);
        const idx = self.objects.items.len;
        try self.index.ensureUnusedCapacity(1);
        try self.objects.append(self.gpa, slot);
        self.index.putAssumeCapacity(slot.name, idx);
        self.object_bytes += bytes.len;
    }

    fn factsFn(context: *anyopaque) anyerror!seek_engine.Facts {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        const sess = self.session orelse return error.NoHistory;
        if (sess.persistent_recorder) |rec| try rec.force();
        if (self.facts_scratch) |old| self.gpa.free(old.checkpoints);
        self.facts_scratch = null;
        const gathered = try seek_facts.gather(self.gpa, self.log_bytes.items);
        self.facts_scratch = gathered;
        const cur: api.Position = if (sess.grid) |grid| grid.at else .{};
        return .{ .current = cur, .checkpoints = gathered.checkpoints, .window = windowFacts(sess) };
    }

    fn restoreFn(context: *anyopaque, object: []const u8) anyerror!void {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        const sess = self.session orelse return error.NoHistory;
        const session_history = sess.history orelse return error.NoHistory;
        const bytes = self.get(object) orelse return error.ObjectMissing;
        try session_history.restoreBytes(bytes);
    }

    fn logBytesFn(context: *anyopaque) anyerror![]const u8 {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        if (self.session) |sess| if (sess.persistent_recorder) |rec| try rec.force();
        return self.log_bytes.items;
    }

    fn readObjectFn(context: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]u8 {
        const self: *WasmHistory = @ptrCast(@alignCast(context));
        const bytes = self.get(name) orelse return error.ObjectMissing;
        return allocator.dupe(u8, bytes);
    }
};

fn windowFacts(sess: *api.Session) ?seek_engine.WindowFacts {
    const w = sess.window orelse return null;
    if (!w.ready()) return null;
    return .{
        .start = w.start() orelse return null,
        .end = w.end() orelse return null,
        .at = w.at() orelse return null,
        .line = w.line,
        .slots = w.count(),
    };
}

test "WasmHistory stores log bytes and checkpoint objects in RAM within budget" {
    const wh = try WasmHistory.open(std.testing.allocator, 4096);
    defer wh.deinit();
    try wh.storage.append(wh.storage.context, "log-entry");
    try std.testing.expectEqualStrings("log-entry", wh.log_bytes.items);
    const id = "0123456789abcdef0123456789abcdef";
    try wh.object_space.put(wh.object_space.context, .data, id, "snap");
    try std.testing.expectEqualStrings("snap", wh.get(id).?);
    try std.testing.expectEqual(@as(u64, 13), wh.used());
}
