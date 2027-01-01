//! Unified `fw_rpc.Client` link for MCP Mode 1 (in-process `fw_rpc.Loopback`
//! Ephemeral Sandbox) and Mode 2 (`--attach` live daemon connection).
//!
//! All MCP tools and resources traverse `ra8_rpc_wire` and `served.Host` via
//! `RpcLink`, preserving single-implementation wire parity with zero shadow state.
const ra8_board = @import("ra8_board");
const ra8_host = @import("ra8_host");
const ra8_render = @import("ra8_render");
const ra8_rpc = @import("ra8_rpc");
const rpc = @import("ra8_rpc_wire");
const std = @import("std");
const subscriptions = @import("subscriptions.zig");
const ws_client = @import("ws_client.zig");

const SocketConn = ra8_rpc.socket_transport.Connection;
const proto = ra8_rpc.session.rpc;
const served = ra8_rpc.session.server;
const session_slot = ra8_rpc.session_slot;

const Env = proto.Client.Env;
const chunk_size: usize = 512 * 1024; // 512 KiB chunks (< proto.max_payload 1 MiB)
pub const default_ram_budget: u64 = 256 * 1024 * 1024;

pub const Mode = enum { loopback, attach };

pub const PrepareFn = *const fn (?*anyopaque, *ra8_rpc.served_setup.Served) anyerror!void;

pub const LoopbackOpts = struct {
    ram_budget: u64 = default_ram_budget,
    prepare_ctx: ?*anyopaque = null,
    prepare_fn: ?PrepareFn = null,
    board_registry: ?*const ra8_board.registry.BoardRegistry = null,
    initial_part: ?[]const u8 = null,
    sdhi: ra8_rpc.served_card.Options = .{},
};

fn resolveInitialStartup(
    registry: ?*const ra8_board.registry.BoardRegistry,
    part_name: ?[]const u8,
) !ra8_rpc.served_setup.Startup {
    const reg = registry orelse return .{};
    if (part_name) |name| {
        const resolved = reg.resolve(name) orelse return error.UnknownPart;
        return switch (resolved) {
            .builtin => |m| .{ .machine = m },
            .custom => |entry| .{ .machine = entry.base_machine, .custom_part = entry.part },
        };
    }
    const entries = reg.items();
    if (entries.len == 1) {
        return .{ .machine = entries[0].base_machine, .custom_part = entries[0].part };
    }
    return .{};
}

const LoopbackBackend = struct {
    slot: *session_slot.Slot,
    pipes: [2][]u8,
    rx_host: []u8,
    sdhi: ra8_rpc.served_card.Options = .{},
    loop: rpc.Loopback = undefined,
    host: served.Host = undefined,
};

const Backend = union(enum) {
    loopback: LoopbackBackend,
    socket: SocketConn,
    ws: ws_client.WsClient,
};

pub const RpcLink = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mode: Mode,
    mutex: std.Io.Mutex = .init,
    backend: Backend,
    rx_client: []u8,
    tx: []u8,
    client: proto.Client = undefined,
    subs: *subscriptions.SubscriptionManager,
    last_stop: ?proto.Stopped = null,
    last_refused: u16 = 0,
    uart_ring: std.ArrayList(u8) = .empty,

    /// Mode 1: Ephemeral in-process sandbox over `fw_rpc.Loopback`.
    /// All host hooks (`workspace`, `shell`, `targets`, `state`, `artifacts`,
    /// `camera`, `usbip`) remain statically `null`; history is strictly RAM-only.
    pub fn openLoopback(
        gpa: std.mem.Allocator,
        io: std.Io,
        opts: LoopbackOpts,
        subs: *subscriptions.SubscriptionManager,
    ) !*RpcLink {
        const self = try gpa.create(RpcLink);
        errdefer gpa.destroy(self);

        const slot = try gpa.create(session_slot.Slot);
        errdefer gpa.destroy(slot);
        var startup = try resolveInitialStartup(opts.board_registry, opts.initial_part);
        startup.card = opts.sdhi;
        try slot.init(gpa, io, .{
            .startup = startup,
            .history = .{ .ram_budget = @max(opts.ram_budget, 128 * 1024 * 1024) },
            .context = opts.prepare_ctx,
            .prepareFn = opts.prepare_fn,
            .board_registry = opts.board_registry,
        });
        errdefer slot.deinit();

        const p0 = try gpa.alloc(u8, 2 * Env.max_frame);
        errdefer gpa.free(p0);
        const p1 = try gpa.alloc(u8, 2 * Env.max_frame);
        errdefer gpa.free(p1);
        const rx_h = try gpa.alloc(u8, 2 * Env.max_frame);
        errdefer gpa.free(rx_h);
        const rx_c = try gpa.alloc(u8, 2 * Env.max_frame);
        errdefer gpa.free(rx_c);
        const tx = try gpa.alloc(u8, Env.max_frame);
        errdefer gpa.free(tx);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .mode = .loopback,
            .backend = .{ .loopback = .{
                .slot = slot,
                .pipes = .{ p0, p1 },
                .rx_host = rx_h,
                .sdhi = opts.sdhi,
            } },
            .rx_client = rx_c,
            .tx = tx,
            .subs = subs,
        };
        const lb = &self.backend.loopback;
        lb.loop = rpc.Loopback.init(lb.pipes[0], lb.pipes[1]);
        self.client = try proto.Client.init(lb.loop.a(), self.rx_client, proto.capabilities);
        lb.host = served.Host.init(lb.loop.b(), lb.rx_host, &lb.slot.context);

        try self.client.greet(self.tx);
        _ = try lb.host.poll(self.tx);
        _ = try self.client.poll(self.tx);
        return self;
    }

    /// Mode 2: Attach to a live daemon over `unix:`, `tcp:`, or `ws://`.
    pub fn openAttach(
        gpa: std.mem.Allocator,
        io: std.Io,
        target_str: []const u8,
        bearer_token: ?[]const u8,
        read_only: bool,
        subs: *subscriptions.SubscriptionManager,
    ) !*RpcLink {
        const spec = try ws_client.parseAttachTarget(target_str);
        const self = try gpa.create(RpcLink);
        errdefer gpa.destroy(self);

        const rx_c = try gpa.alloc(u8, 2 * Env.max_frame);
        errdefer gpa.free(rx_c);
        const tx = try gpa.alloc(u8, Env.max_frame);
        errdefer gpa.free(tx);

        const backend: Backend = switch (spec) {
            .unix => |path| .{ .socket = try SocketConn.unix(io, path) },
            .tcp => |addr| .{ .socket = try SocketConn.tcp(io, addr) },
            .ws => |ep| .{ .ws = try ws_client.WsClient.connect(io, ep, bearer_token, read_only) },
        };
        self.* = .{
            .gpa = gpa,
            .io = io,
            .mode = .attach,
            .backend = backend,
            .rx_client = rx_c,
            .tx = tx,
            .subs = subs,
        };
        errdefer switch (self.backend) {
            .socket => |*s| s.close(),
            .ws => |*w| w.close(),
            .loopback => {},
        };
        const tr = switch (self.backend) {
            .socket => |*s| s.transport(),
            .ws => |*w| w.transport(),
            .loopback => unreachable,
        };
        self.client = try proto.Client.init(tr, self.rx_client, proto.capabilities);
        try self.client.greet(self.tx);
        try self.waitReady();
        return self;
    }

    fn flushLoopbackSdhi(self: *RpcLink, lb: *LoopbackBackend) void {
        if (!lb.sdhi.writable) return;
        const path = lb.sdhi.image orelse return;
        const active = lb.slot.active orelse return;
        const card = &active.owner.board().host_card;
        ra8_host.disk_file.replace(self.io, std.Io.Dir.cwd(), path, card) catch |err| {
            std.log.warn("mcp: failed to flush writable --sd-image {s}: {s}", .{ path, @errorName(err) });
        };
    }

    pub fn deinit(self: *RpcLink) void {
        switch (self.backend) {
            .loopback => |*lb| {
                self.flushLoopbackSdhi(lb);
                lb.slot.deinit();
                self.gpa.destroy(lb.slot);
                self.gpa.free(lb.pipes[0]);
                self.gpa.free(lb.pipes[1]);
                self.gpa.free(lb.rx_host);
            },
            .socket => |*s| s.close(),
            .ws => |*w| w.close(),
        }
        self.uart_ring.deinit(self.gpa);
        self.gpa.free(self.rx_client);
        self.gpa.free(self.tx);
        self.gpa.destroy(self);
    }

    /// Asserts Mode 1 sandbox invariant: zero host hooks configured on `served.Context`.
    pub fn hasZeroHostHooks(self: *const RpcLink) bool {
        return switch (self.backend) {
            .loopback => |lb| blk: {
                const c = &lb.slot.context;
                break :blk c.targets == null and
                    c.custodian == null and
                    c.artifacts == null and
                    c.state == null and
                    c.camera == null;
            },
            .socket, .ws => true,
        };
    }

    /// Invokes a known `proto.Method` over RPC and decodes `Reply`.
    pub fn call(self: *RpcLink, comptime Reply: type, comptime Args: type, method: proto.Method, args: Args) !Reply {
        return self.callCode(Reply, Args, @backingInt(method), args);
    }

    /// Invokes a raw u16 RPC opcode and decodes `Reply`.
    pub fn callCode(self: *RpcLink, comptime Reply: type, comptime Args: type, opcode: u16, args: Args) !Reply {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        _ = try self.client.call(Args, opcode, args, 0, self.tx);
        if (self.backend == .loopback) {
            try self.pumpLoopback();
        }
        return try self.waitReply(Reply);
    }

    /// Loads an ELF image over RPC, transparently auto-chunking payloads > `proto.max_payload` (1 MiB).
    pub fn loadElfBytes(self: *RpcLink, core: proto.Core, bytes: []const u8) !void {
        if (bytes.len <= chunk_size) {
            _ = try self.call(proto.Ack, proto.Load, .load, .{ .core = core, .image = bytes });
            return;
        }
        const checksum = std.hash.Crc32.hash(bytes);
        _ = try self.call(proto.Ack, proto.LoadBegin, .load_begin, .{
            .core = core,
            .total_len = bytes.len,
            .checksum = checksum,
        });
        var off: usize = 0;
        while (off < bytes.len) {
            const end = @min(off + chunk_size, bytes.len);
            _ = try self.call(proto.Ack, proto.LoadChunk, .load_chunk, .{
                .core = core,
                .offset = off,
                .bytes = bytes[off..end],
            });
            off = end;
        }
        _ = try self.call(proto.Ack, proto.CoreOnly, .load_end, .{ .core = core });
    }

    pub const RgbaFrame = struct { width: u32, height: u32, rgba: []u8 };

    /// Captures the active session's framebuffer (Mode 1 loopback) as raw RGBA pixels if available.
    pub fn captureFramebufferRgba(self: *RpcLink, allocator: std.mem.Allocator) !?RgbaFrame {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.backend != .loopback) return null;
        const active = self.backend.loopback.slot.active orelse return null;
        const display = &active.owner.board().display;
        const width = display.panelWidth();
        const height = display.panelHeight();
        if (width == 0 or height == 0) return null;
        const input = display.compositeInputs() orelse return null;
        const count = @as(usize, width) * @as(usize, height);
        const argb = try allocator.alloc(u32, count);
        defer allocator.free(argb);
        switch (display.composite(input, display.domain.powered(), argb)) {
            .picture => {},
            .refused => return null,
        }
        const rgba = try allocator.alloc(u8, count * 4);
        errdefer allocator.free(rgba);
        try ra8_render.png.fromArgb(argb, rgba);
        return .{ .width = width, .height = height, .rgba = rgba };
    }

    fn pumpLoopback(self: *RpcLink) !void {
        const lb = &self.backend.loopback;
        _ = try lb.host.poll(self.tx);
        if (lb.slot.context.session_change_pending) {
            if (lb.slot.context.lifecycle) |lc| lc.commitFn(lc.context);
        }
    }

    fn waitReady(self: *RpcLink) !void {
        const deadline = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + 10_000;
        while (std.Io.Timestamp.now(self.io, .awake).toMilliseconds() < deadline) {
            if (try self.client.poll(self.tx)) |inc| {
                if (inc == .ready) return;
            }
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.ServerSilent;
    }

    fn decodeReply(self: *RpcLink, comptime Reply: type, result: Env.Result) !Reply {
        return switch (result) {
            .ok => |bytes| try proto.decode(Reply, bytes),
            .err => |code| {
                self.last_refused = @backingInt(code);
                return error.RpcRefused;
            },
        };
    }

    fn waitReply(self: *RpcLink, comptime Reply: type) !Reply {
        const deadline = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + 30_000;
        while (std.Io.Timestamp.now(self.io, .awake).toMilliseconds() < deadline) {
            const incoming = (try self.client.poll(self.tx)) orelse {
                if (self.backend == .loopback) return error.NoResponse;
                try self.io.sleep(.fromMilliseconds(1), .awake);
                continue;
            };
            switch (incoming) {
                .response => |resp| return try self.decodeReply(Reply, resp.result),
                .event => |ev| self.recordEvent(ev.topic, ev.payload),
                .ready => {},
            }
        }
        return error.ServerSilent;
    }

    fn decodeTopic(raw_topic: u16) ?proto.Topic {
        return switch (raw_topic) {
            0x0100 => .stop,
            0x0101 => .uart,
            0x0102 => .speed,
            0x0103 => .lcd_dirty,
            0x0104 => .trace,
            0x0105 => .session,
            0x0106 => .transport,
            else => null,
        };
    }

    fn recordEvent(self: *RpcLink, raw_topic: u16, payload: []const u8) void {
        const topic = decodeTopic(raw_topic) orelse return;
        if (topic == .stop) {
            self.last_stop = proto.decode(proto.Stopped, payload) catch null;
        } else if (topic == .uart) {
            const decoded = proto.decode(proto.Uart, payload) catch null;
            if (decoded) |u| {
                const cap = 64 * 1024;
                if (self.uart_ring.items.len + u.bytes.len > cap) {
                    self.uart_ring.clearRetainingCapacity();
                }
                const ok: bool = if (self.uart_ring.appendSlice(self.gpa, u.bytes)) true else |_| false;
                _ = ok;
            }
        }
        const pushed = self.subs.push(topic, payload) catch false;
        _ = pushed;
    }
};

test "RpcLink.openAttach closes backend socket and frees buffers on handshake failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const BadPeer = struct {
        fn run(srv: *std.Io.net.Server, thread_io: std.Io) void {
            const conn = srv.accept(thread_io) catch return;
            defer conn.close(thread_io);
            // Send an invalid frame (bad magic/version) so client.poll fails immediately.
            var wbuf: [32]u8 = undefined;
            var sw = conn.writer(thread_io, &wbuf);
            const junk: [16]u8 = @splat(0xFF);
            sw.interface.writeAll(&junk) catch return;
            sw.interface.flush() catch return;
        }
    };
    const th = try std.Thread.spawn(.{}, BadPeer.run, .{ &listener, io });
    defer th.join();

    var subs = subscriptions.SubscriptionManager.init(gpa, io);
    defer subs.deinit();
    var target_buf: [64]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "tcp:127.0.0.1:{d}", .{port});
    const res = RpcLink.openAttach(gpa, io, target, null, false, &subs);
    try std.testing.expect(std.meta.isError(res));
}
