//! Core WASM emulator runtime state: harness lifecycle, chunked ELF staging,
//! framed RPC dispatch, event pumping, and non-blocking tick execution
//! (RA8EMU-1445, RA8EMU-1446).
const std = @import("std");

const abi = @import("abi.zig");
const api = @import("ra8_session").api;
const chip = @import("ra8_chip");
const device_metrics = @import("ra8_session").device_metrics;
const events = @import("events.zig");
const Harness = @import("ra8_session").harness.Harness;
const harness_mod = @import("ra8_session").harness;
const io_mod = @import("io.zig");
const Media = @import("media.zig").Media;
const proto = @import("proto.zig");
const rpc_handlers = @import("rpc_handlers.zig");

const rpc = proto.rpc;

pub const max_elf_bytes: usize = harness_mod.limits.max_elf_bytes;
pub const max_profile_bytes: usize = 64 * 1024;
pub const default_tick_budget: u32 = 50_000;

pub const DispatchError = error{ BadLength, Protocol, NoSpace };
pub const TickError = error{ NoSession, Runtime };
pub const TickOutcome = enum { stopped, budget_exhausted };

pub const ChunkUpload = struct {
    active: bool = false,
    core: proto.Core = .cpu0,
    total_len: usize = 0,
    checksum: u32 = 0,
    received: usize = 0,
    buf: []u8 = &.{},

    pub fn drop(self: *ChunkUpload, allocator: std.mem.Allocator) void {
        if (self.buf.len != 0) allocator.free(self.buf);
        self.* = .{};
    }

    pub fn begin(self: *ChunkUpload, allocator: std.mem.Allocator, core: proto.Core, total: u64, crc: u32) !void {
        self.drop(allocator);
        if (total == 0 or total > max_elf_bytes) return error.BadLength;
        const size: usize = @intCast(total);
        const buf = try allocator.alloc(u8, size);
        @memset(buf, 0);
        self.* = .{
            .active = true,
            .core = core,
            .total_len = size,
            .checksum = crc,
            .received = 0,
            .buf = buf,
        };
    }

    pub fn writeChunk(self: *ChunkUpload, core: proto.Core, offset: u64, bytes: []const u8) !void {
        if (!self.active or self.core != core) return error.NotActive;
        if (offset != self.received) return error.BadOffset;
        if (bytes.len > self.total_len - self.received) return error.Overflow;
        @memcpy(self.buf[self.received .. self.received + bytes.len], bytes);
        self.received += bytes.len;
    }

    pub fn finish(self: *ChunkUpload, core: proto.Core) ![]const u8 {
        if (!self.active or self.core != core) return error.NotActive;
        if (self.received != self.total_len) return error.Incomplete;
        if (std.hash.Crc32.hash(self.buf) != self.checksum) return error.BadChecksum;
        return self.buf;
    }
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    clock: io_mod.ClockIo = .{},
    harness: ?Harness = null,
    media: Media,
    feeds: events.Feeds = .{},
    chunks: ChunkUpload = .{},
    machine: *const chip.core.machine.Machine = &chip.core.machine.catalog.ra8d2,
    board_profile: ?[]u8 = null,
    last_elf: ?[]u8 = null,
    peer_caps: ?u32 = null,
    cpu0_window: device_metrics.Window = .{},
    cpu1_window: device_metrics.Window = .{},
    rpc_req: []u8,
    rpc_res: []u8,
    scratch: []u8,
    encode_buf: []u8,

    pub fn init(allocator: std.mem.Allocator) !*Runtime {
        const self = try allocator.create(Runtime);
        errdefer allocator.destroy(self);
        const rpc_req = try allocator.alloc(u8, abi.rpc_req_capacity);
        errdefer allocator.free(rpc_req);
        const rpc_res = try allocator.alloc(u8, abi.rpc_res_capacity);
        errdefer allocator.free(rpc_res);
        const scratch = try allocator.alloc(u8, proto.max_body + 64);
        errdefer allocator.free(scratch);
        const encode_buf = try allocator.alloc(u8, proto.max_body + 64);
        errdefer allocator.free(encode_buf);
        @memset(rpc_req, 0);
        @memset(rpc_res, 0);
        @memset(scratch, 0);
        @memset(encode_buf, 0);
        self.* = .{
            .allocator = allocator,
            .media = Media.init(allocator),
            .rpc_req = rpc_req,
            .rpc_res = rpc_res,
            .scratch = scratch,
            .encode_buf = encode_buf,
        };
        return self;
    }

    pub fn deinit(self: *Runtime) void {
        self.closeSession();
        self.chunks.drop(self.allocator);
        if (self.board_profile) |p| self.allocator.free(p);
        if (self.last_elf) |e| self.allocator.free(e);
        self.media.deinit();
        self.allocator.free(self.rpc_req);
        self.allocator.free(self.rpc_res);
        self.allocator.free(self.scratch);
        self.allocator.free(self.encode_buf);
        self.allocator.destroy(self);
    }

    pub fn reset(self: *Runtime) void {
        self.closeSession();
        self.chunks.drop(self.allocator);
        self.peer_caps = null;
        self.feeds.clear(null);
        self.media.resetState();
        self.cpu0_window = .{};
        self.cpu1_window = .{};
    }

    pub fn session(self: *Runtime) ?*api.Session {
        if (self.harness) |*h| return h.session();
        return null;
    }

    pub fn closeSession(self: *Runtime) void {
        if (self.harness) |*h| {
            self.feeds.clear(h.session());
            self.media.detachBoard();
            h.deinit();
        }
        self.harness = null;
        self.cpu0_window = .{};
        self.cpu1_window = .{};
    }

    pub fn configure(self: *Runtime, machine_name: []const u8, profile_text: []const u8) !void {
        if (profile_text.len > max_profile_bytes) return error.ProfileTooLarge;
        const next_machine = if (machine_name.len != 0)
            resolveMachine(machine_name) orelse return error.UnknownMachine
        else
            self.machine;
        const next_profile: ?[]u8 = if (profile_text.len != 0)
            try self.allocator.dupe(u8, profile_text)
        else
            null;
        self.machine = next_machine;
        if (self.board_profile) |old| self.allocator.free(old);
        self.board_profile = next_profile;
    }

    pub fn loadElf(self: *Runtime, core: proto.Core, bytes: []const u8) !void {
        if (bytes.len == 0 or bytes.len > max_elf_bytes) return error.BadImage;
        if (core == .cpu1) {
            const h = &(self.harness orelse return error.NoSession);
            try h.session().load(.cpu1, bytes);
            return;
        }
        const saved_topics = self.feeds.topics;
        const elf_dup = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(elf_dup);

        var next = try harness_mod.open(self.allocator, self.clock.io(), .{
            .elf_bytes = elf_dup,
            .device = self.machine.part,
            .machine = self.machine,
            .board_profile = self.board_profile,
            .history_frames = 32,
            .checkpoint_every = 0,
        });
        errdefer next.deinit();

        self.closeSession();
        if (self.last_elf) |old| self.allocator.free(old);
        self.last_elf = elf_dup;
        self.harness = next;
        self.media.resetState();
        self.media.attachBoard(self.harness.?.board());
        self.feeds.topics = saved_topics;
        self.feeds.bindAll(self.harness.?.session()) catch {
            self.feeds.dropped_events +%= 1;
        };
        _ = self.media.refreshFramebuffer(&self.harness.?) catch 0;
    }

    pub fn reloadLastElf(self: *Runtime) !void {
        const bytes = self.last_elf orelse return error.NoImage;
        const copy = try self.allocator.dupe(u8, bytes);
        defer self.allocator.free(copy);
        try self.loadElf(.cpu0, copy);
    }

    /// Decode one binary `ra8_rpc` frame from `rpc_req[0..req_len]`, write the
    /// reply frame (plus any newly queued event frames) into `rpc_res`, and
    /// return the total byte length written.
    pub fn dispatchFrame(self: *Runtime, req_len: u32) DispatchError!usize {
        if (req_len == 0 or req_len > self.rpc_req.len) return error.BadLength;
        const frame = rpc.frame.split(self.rpc_req[0..req_len], proto.max_body) catch
            return error.Protocol;
        var writer: events.FrameWriter = .{ .buf = self.rpc_res };
        switch (frame.kind) {
            rpc.Kind.hello => self.handleHello(frame.payload, &writer) catch return error.NoSpace,
            rpc.Kind.request => self.handleRequest(frame.payload, &writer) catch return error.NoSpace,
            rpc.Kind.fault => return error.Protocol,
            else => return error.Protocol,
        }
        if (self.session()) |sess| {
            self.feeds.pump(sess, &self.media, self.allocator, &writer, self.encode_buf);
        }
        return writer.written().len;
    }

    /// Drain pending session events into `rpc_res` as contiguous `Kind.event` frames.
    pub fn pollEvents(self: *Runtime) usize {
        var writer: events.FrameWriter = .{ .buf = self.rpc_res };
        if (self.session()) |sess| {
            self.feeds.pump(sess, &self.media, self.allocator, &writer, self.encode_buf);
        }
        return writer.written().len;
    }

    /// Advance CPU0 by `budget` instructions (or `default_tick_budget` when 0),
    /// refresh the shared RGBA8888 framebuffer, and queue any stop event.
    pub fn tick(self: *Runtime, budget: u32) TickError!TickOutcome {
        const h = &(self.harness orelse return error.NoSession);
        const sess = h.session();
        const steps: u64 = if (budget == 0) default_tick_budget else budget;
        sess.setRunBudget(.cpu0, steps) catch return error.Runtime;
        const ended = sess.run(.cpu0, .cont) catch return error.Runtime;
        _ = self.media.refreshFramebuffer(h) catch 0;
        switch (ended) {
            .count => return .budget_exhausted,
            else => {
                self.feeds.pending_stop = events.stoppedOf(sess, .cpu0, ended);
                return .stopped;
            },
        }
    }

    fn handleHello(self: *Runtime, payload: []const u8, writer: *events.FrameWriter) !void {
        const peer = rpc.codec.decode(rpc.Hello, payload) catch {
            try writer.emitFrame(rpc.Fault, rpc.Kind.fault, .{ .code = .bad_args });
            return;
        };
        peer.check() catch |err| {
            const code: rpc.Code = if (err == error.BadMagic) .bad_magic else .version_mismatch;
            try writer.emitFrame(rpc.Fault, rpc.Kind.fault, .{ .code = code });
            return;
        };
        self.peer_caps = peer.caps;
        try writer.emitFrame(rpc.Hello, rpc.Kind.hello, .{ .caps = proto.capabilities });
    }

    fn handleRequest(self: *Runtime, payload: []const u8, writer: *events.FrameWriter) !void {
        if (self.peer_caps == null) {
            try writer.emitFrame(rpc.Fault, rpc.Kind.fault, .{ .code = .not_ready });
            return;
        }
        const req = rpc.codec.decode(proto.Env.Request, payload) catch {
            try writer.emitFrame(rpc.Fault, rpc.Kind.fault, .{ .code = .bad_args });
            return;
        };
        try rpc_handlers.dispatch(self, req, writer);
    }
};

fn resolveMachine(name: []const u8) ?*const chip.core.machine.Machine {
    if (std.mem.eql(u8, name, "ek-ra8d2") or std.mem.eql(u8, name, "ek_ra8d2")) {
        return &chip.core.machine.catalog.ra8d2;
    }
    return chip.core.machine.catalog.find(name);
}

test "Runtime performs Hello handshake and session_status over binary RPC" {
    var rt = try Runtime.init(std.testing.allocator);
    defer rt.deinit();

    const hello_frame = try rpc.frame.encode(rpc.Hello, rpc.Kind.hello, .{ .caps = proto.capabilities }, rt.rpc_req);
    const n1 = try rt.dispatchFrame(@intCast(hello_frame.len));
    try std.testing.expect(n1 > 0);
    const f1 = try rpc.frame.split(rt.rpc_res[0..n1], proto.max_body);
    try std.testing.expectEqual(rpc.Kind.hello, f1.kind);
    const server_hello = try rpc.codec.decode(rpc.Hello, f1.payload);
    try server_hello.check();
    try std.testing.expectEqual(proto.capabilities, server_hello.caps);

    const req: proto.Env.Request = .{ .id = 42, .method = @backingInt(proto.Method.session_status), .args = &.{} };
    const req_frame = try rpc.frame.encode(proto.Env.Request, rpc.Kind.request, req, rt.rpc_req);
    const n2 = try rt.dispatchFrame(@intCast(req_frame.len));
    try std.testing.expect(n2 > 0);
    const f2 = try rpc.frame.split(rt.rpc_res[0..n2], proto.max_body);
    try std.testing.expectEqual(rpc.Kind.response, f2.kind);
    const resp = try rpc.codec.decode(proto.Env.Response, f2.payload);
    try std.testing.expectEqual(@as(u32, 42), resp.id);
    const status = try rpc.codec.decode(proto.Status, resp.result.ok);
    try std.testing.expectEqual(@as(u8, 0), status.loaded);
    try std.testing.expect(status.machine.len > 0);
}

test "configure preserves existing board_profile on OOM and loadElf(.cpu1) requires session" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const rt = try Runtime.init(failing.allocator());
    defer rt.deinit();

    try rt.configure("", "profile-a");
    try std.testing.expectEqualStrings("profile-a", rt.board_profile.?);

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, rt.configure("", "profile-b"));
    try std.testing.expectEqualStrings("profile-a", rt.board_profile.?);

    const huge_profile = try std.testing.allocator.alloc(u8, max_profile_bytes + 1);
    defer std.testing.allocator.free(huge_profile);
    @memset(huge_profile, 'p');
    try std.testing.expectError(error.ProfileTooLarge, rt.configure("", huge_profile));
    try std.testing.expectEqualStrings("profile-a", rt.board_profile.?);

    try std.testing.expectError(error.NoSession, rt.loadElf(.cpu1, &.{ 0x7f, 'E', 'L', 'F' }));
}
