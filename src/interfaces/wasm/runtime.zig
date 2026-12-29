//! Core WASM emulator runtime state: harness lifecycle, chunked ELF staging,
//! framed RPC dispatch, event pumping, and non-blocking tick execution
//! (RA8EMU-1445, RA8EMU-1446).
const std = @import("std");

const abi = @import("abi.zig");
const api = @import("ra8_session").api;
const chip = @import("ra8_chip");
const Cpu1 = @import("ra8_session").cpu1.bringup.Cpu1;
const device_metrics = @import("ra8_session").device_metrics;
const events = @import("events.zig");
const Harness = @import("ra8_session").harness.Harness;
const harness_mod = @import("ra8_session").harness;
const io_mod = @import("io.zig");
const Media = @import("media.zig").Media;
const proto = @import("proto.zig");
const rpc_handlers = @import("rpc_handlers.zig");
const rpc_rewind = @import("rpc_rewind.zig");
const symbols = @import("ra8_session").symbols;
const wasm_history = @import("history.zig");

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
    second: ?*Cpu1 = null,
    ram_history: ?*wasm_history.WasmHistory = null,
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

    pub fn loadedImage(self: *const Runtime, core: api.Core) ?symbols.Image {
        if (core == .cpu1) {
            if (self.second) |cpu1| if (cpu1.image) |img| return img;
        }
        if (self.harness) |*h| return h.loadedImage(core);
        return null;
    }

    pub fn closeSession(self: *Runtime) void {
        if (self.second) |cpu1| {
            cpu1.close(self.allocator);
            self.allocator.destroy(cpu1);
            self.second = null;
        }
        if (self.harness) |*h| {
            self.feeds.clear(h.session());
            self.media.detachBoard();
            h.deinit();
        }
        self.harness = null;
        if (self.ram_history) |wh| {
            wh.deinit();
            self.ram_history = null;
        }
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
        if (core == .cpu1) return self.loadCpu1Elf(bytes);
        const saved_topics = self.feeds.topics;
        const elf_dup = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(elf_dup);

        const next_hist = try wasm_history.WasmHistory.open(self.allocator, wasm_history.default_ram_share);
        errdefer next_hist.deinit();

        var next = try harness_mod.open(self.allocator, self.clock.io(), .{
            .elf_bytes = elf_dup,
            .device = self.machine.part,
            .machine = self.machine,
            .board_profile = self.board_profile,
            .history_storage = next_hist.storage,
            .history_objects = next_hist.object_space,
            .history_disk = next_hist.budget,
            .history_frames = 32,
            .checkpoint_every = 64,
        });
        errdefer next.deinit();

        self.closeSession();
        if (self.last_elf) |old| self.allocator.free(old);
        self.last_elf = elf_dup;
        self.ram_history = next_hist;
        self.harness = next;
        next_hist.attach(&self.harness.?);
        self.media.resetState();
        self.media.attachBoard(self.harness.?.board());
        self.feeds.topics = saved_topics;
        self.feeds.bindAll(self.harness.?.session()) catch {
            self.feeds.dropped_events +%= 1;
        };
        _ = self.media.refreshFramebuffer(&self.harness.?) catch 0;
    }

    fn loadCpu1Elf(self: *Runtime, bytes: []const u8) !void {
        const h = &(self.harness orelse return error.NoSession);
        if (h.session().machine_desc.core(.cpu1) == null) return error.CoreNotAttached;
        if (self.second != null) {
            try h.session().load(.cpu1, bytes);
            return;
        }
        const cpu1 = try self.allocator.create(Cpu1);
        errdefer self.allocator.destroy(cpu1);
        cpu1.* = .{};
        try cpu1.openBytes(self.allocator, h, bytes);
        if (h.state.window) |window| window.attachSecond(&cpu1.cpu().slots);
        self.second = cpu1;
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
        rpc_rewind.pumpTransport(self, &writer);
        if (self.session()) |sess| {
            self.feeds.pump(sess, &self.media, self.allocator, &writer, self.encode_buf);
        }
        return writer.written().len;
    }

    /// Drain pending session events into `rpc_res` as contiguous `Kind.event` frames.
    pub fn pollEvents(self: *Runtime) usize {
        var writer: events.FrameWriter = .{ .buf = self.rpc_res };
        rpc_rewind.pumpTransport(self, &writer);
        if (self.session()) |sess| {
            self.feeds.pump(sess, &self.media, self.allocator, &writer, self.encode_buf);
        }
        return writer.written().len;
    }

    /// Advance CPU0 by `budget` instructions (or `default_tick_budget` when 0),
    /// refresh the shared RGBA8888 framebuffer, and queue any stop event.
    pub fn tick(self: *Runtime, budget: u32) TickError!TickOutcome {
        const h = &(self.harness orelse return error.NoSession);
        if (h.transport().job != null) {
            rpc_rewind.pumpTransport(self, null);
            return if (h.transport().job == null) .stopped else .budget_exhausted;
        }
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

fn makeMinimalThumbElf(alloc: std.mem.Allocator, base_addr: u32) ![]u8 {
    // 52-byte ELF32 header + 32-byte PT_LOAD program header + 16-byte image (SP, Reset_Handler, 2x NOP + B .)
    const hdr_len: usize = 52;
    const ph_len: usize = 32;
    const payload_off: usize = hdr_len + ph_len;
    const payload_len: usize = 16;
    const buf = try alloc.alloc(u8, payload_off + payload_len);
    @memset(buf, 0);
    // ELF header
    buf[0..4].* = .{ 0x7F, 'E', 'L', 'F' };
    buf[4] = 1; // ELFCLASS32
    buf[5] = 1; // ELFDATA2LSB
    buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, buf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, buf[18..20], 40, .little); // EM_ARM
    std.mem.writeInt(u32, buf[20..24], 1, .little); // EV_CURRENT
    std.mem.writeInt(u32, buf[24..28], base_addr + 9, .little); // entry (Thumb)
    std.mem.writeInt(u32, buf[28..32], hdr_len, .little); // e_phoff
    std.mem.writeInt(u16, buf[40..42], hdr_len, .little); // e_ehsize
    std.mem.writeInt(u16, buf[42..44], ph_len, .little); // e_phentsize
    std.mem.writeInt(u16, buf[44..46], 1, .little); // e_phnum
    // Program header: PT_LOAD
    const ph = buf[hdr_len..][0..ph_len];
    std.mem.writeInt(u32, ph[0..4], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, ph[4..8], payload_off, .little);
    std.mem.writeInt(u32, ph[8..12], base_addr, .little);
    std.mem.writeInt(u32, ph[12..16], base_addr, .little);
    std.mem.writeInt(u32, ph[16..20], payload_len, .little);
    std.mem.writeInt(u32, ph[20..24], payload_len, .little);
    std.mem.writeInt(u32, ph[24..28], 5, .little); // PF_R | PF_X
    std.mem.writeInt(u32, ph[28..32], 4, .little);
    // Vector table + Thumb code: NOP (0xBF00), NOP (0xBF00), NOP (0xBF00), B . (0xE7FE)
    const img = buf[payload_off..];
    std.mem.writeInt(u32, img[0..4], 0x2201_0000, .little); // Initial SP
    std.mem.writeInt(u32, img[4..8], base_addr + 9, .little); // Reset vector (Thumb bit set)
    std.mem.writeInt(u16, img[8..10], 0xBF00, .little);
    std.mem.writeInt(u16, img[10..12], 0xBF00, .little);
    std.mem.writeInt(u16, img[12..14], 0xBF00, .little);
    std.mem.writeInt(u16, img[14..16], 0xE7FE, .little);
    return buf;
}

fn callRpc(rt: *Runtime, id: u32, method: proto.Method, comptime Args: type, args: Args) !proto.Env.Response {
    var arg_buf: [512]u8 = undefined;
    const encoded_args = try rpc.codec.encode(Args, args, &arg_buf);
    const req: proto.Env.Request = .{ .id = id, .method = @backingInt(method), .args = encoded_args };
    const req_frame = try rpc.frame.encode(proto.Env.Request, rpc.Kind.request, req, rt.rpc_req);
    const n = try rt.dispatchFrame(@intCast(req_frame.len));
    const frame = try rpc.frame.split(rt.rpc_res[0..n], proto.max_body);
    try std.testing.expectEqual(rpc.Kind.response, frame.kind);
    return rpc.codec.decode(proto.Env.Response, frame.payload);
}

test "Runtime brings up CPU1 on loadElf(.cpu1) and serves disasm, backtrace, locals, and rewind RPCs" {
    const rt = try Runtime.init(std.testing.allocator);
    defer rt.deinit();

    // Handshake first.
    const hello_frame = try rpc.frame.encode(rpc.Hello, rpc.Kind.hello, .{ .caps = proto.capabilities }, rt.rpc_req);
    _ = try rt.dispatchFrame(@intCast(hello_frame.len));

    const elf0 = try makeMinimalThumbElf(std.testing.allocator, 0x0200_0000);
    defer std.testing.allocator.free(elf0);
    const elf1 = try makeMinimalThumbElf(std.testing.allocator, 0x0204_0000);
    defer std.testing.allocator.free(elf1);

    try rt.loadElf(.cpu0, elf0);
    try std.testing.expect(rt.session().?.hasCore(.cpu0));
    try std.testing.expect(!rt.session().?.hasCore(.cpu1));

    // Disasm (0x012F) and disassemble (0x01A0)
    const d_resp = try callRpc(rt, 1, .disasm, proto.ext.DisasmAsk, .{ .core = .cpu0, .use_pc = 1, .count = 2 });
    const d_reply = try rpc.codec.decode(proto.ext.DisasmReply, d_resp.result.ok);
    try std.testing.expectEqual(@as(u8, 2), d_reply.count);
    try std.testing.expectEqual(@as(u32, 0x0200_0008), d_reply.pc);

    const t_resp = try callRpc(rt, 2, .disassemble, proto.ext.Disassemble, .{ .core = .cpu0, .address = 0x0200_0008, .count = 2 });
    const t_reply = try rpc.codec.decode(proto.ext.Disassembly, t_resp.result.ok);
    try std.testing.expectEqual(@as(u16, 2), t_reply.count);
    try std.testing.expect(t_reply.text.len > 0);

    // Backtrace (0x0120) and locals (0x0129, 0x012A)
    const bt_resp = try callRpc(rt, 3, .backtrace, proto.CoreOnly, .{ .core = .cpu0 });
    const bt = try rpc.codec.decode(proto.ext.Backtrace, bt_resp.result.ok);
    try std.testing.expect(bt.count >= 1);

    const loc_resp = try callRpc(rt, 4, .locals, proto.CoreOnly, .{ .core = .cpu0 });
    const loc = try rpc.codec.decode(proto.ext.Locals, loc_resp.result.ok);
    try std.testing.expectEqual(@as(u8, 0), loc.count);

    const loc_at_resp = try callRpc(rt, 5, .locals_at, proto.ext.CoreFrame, .{ .core = .cpu0, .frame = 0 });
    const loc_at = try rpc.codec.decode(proto.ext.Locals, loc_at_resp.result.ok);
    try std.testing.expectEqual(@as(u8, 0), loc_at.count);

    // Step twice so two stop frames are recorded, then step_back (0x01A2) rewinds to pc1.
    const pc0 = try rt.session().?.register(.cpu0, .pc);
    _ = try callRpc(rt, 6, .step, proto.CoreOnly, .{ .core = .cpu0 });
    const pc1 = try rt.session().?.register(.cpu0, .pc);
    try std.testing.expect(pc1 != pc0);
    _ = try callRpc(rt, 7, .step, proto.CoreOnly, .{ .core = .cpu0 });
    const pc2 = try rt.session().?.register(.cpu0, .pc);
    try std.testing.expect(pc2 != pc1);
    const sb_resp = try callRpc(rt, 8, .step_back, proto.CoreOnly, .{ .core = .cpu0 });
    const sb_ack = try rpc.codec.decode(proto.Ack, sb_resp.result.ok);
    try std.testing.expectEqual(@as(u8, 1), sb_ack.accepted);
    try std.testing.expectEqual(pc1, try rt.session().?.register(.cpu0, .pc));

    // Malformed seek target returns bad_args rather than unknown_method.
    const bad_seek = try callRpc(rt, 9, .seek, proto.ext.Seek, .{ .target = "not-a-valid-target" });
    try std.testing.expectEqual(rpc.Code.bad_args, bad_seek.result.err);

    // Branch list (0x0130) and branch status (0x0135)
    const bl_resp = try callRpc(rt, 10, .branch_list, proto.CoreOnly, .{ .core = .cpu0 });
    const bl = try rpc.codec.decode(proto.ext.BranchList, bl_resp.result.ok);
    try std.testing.expect(bl.count >= 1);

    const bs_resp = try callRpc(rt, 11, .branch_status, proto.CoreOnly, .{ .core = .cpu0 });
    const bs = try rpc.codec.decode(proto.ext.ForkStatus, bs_resp.result.ok);
    try std.testing.expectEqual(@as(u8, 0), bs.pending);

    // Bring up unattached CPU1 cleanly and verify disasm on CPU1.
    try rt.loadElf(.cpu1, elf1);
    try std.testing.expect(rt.session().?.hasCore(.cpu1));
    const d1_resp = try callRpc(rt, 12, .disasm, proto.ext.DisasmAsk, .{ .core = .cpu1, .use_pc = 1, .count = 2 });
    const d1_reply = try rpc.codec.decode(proto.ext.DisasmReply, d1_resp.result.ok);
    try std.testing.expectEqual(@as(u8, 2), d1_reply.count);
    try std.testing.expectEqual(@as(u32, 0x0204_0008), d1_reply.pc);
}
