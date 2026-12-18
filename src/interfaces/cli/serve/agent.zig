//! Authenticated probe-host adapter (`RA8PH2` per-frame HMAC-SHA256): connects
//! over TCP or a `ra8_host.profiles` (`local` / `ssh`) `probe-agent --stdio`
//! session, mirrors remote target presence into `Registry`, streams chunked
//! ELF images and progress/UART frames, and calls `Registry.disconnect(host_id)`
//! whenever the agent link fails or disconnects.
const std = @import("std");

const agent_link = @import("agent_link.zig");
const host = @import("ra8_host");
const probe_agent = @import("../probe_agent.zig");
const ra8_host = @import("ra8_host");

const auth = host.probe_host.auth;
const elf_image = host.jlink.elf_image;
const model = host.targets;
const wire = host.probe_host.wire;

pub const Host = struct {
    io: std.Io,
    host_id: []const u8,
    spec: agent_link.Spec,
    secret_file: []const u8,
    key: auth.Key,
    link: agent_link.Link = .closed,
    lost: bool = false,
    chunks_seen: usize = 0,

    pub fn close(self: *Host) void {
        self.link.close(self.io);
    }

    pub fn request(
        self: *Host,
        allocator: std.mem.Allocator,
        req: wire.Request,
        scratch: []u8,
    ) !std.json.Parsed(wire.Reply) {
        try self.link.connect(self.io, self.spec, self.host_id, self.key);
        return self.exchange(allocator, req, scratch) catch |err| {
            self.lost = true;
            self.close();
            return err;
        };
    }

    fn exchange(
        self: *Host,
        allocator: std.mem.Allocator,
        req: wire.Request,
        scratch: []u8,
    ) !std.json.Parsed(wire.Reply) {
        try self.link.send(self.io, req);
        var chunks: usize = 0;
        while (true) {
            const parsed = try self.link.receive(allocator, self.io, scratch, 60_000);
            if (!parsed.value.chunk) {
                self.chunks_seen += chunks;
                return parsed;
            }
            parsed.deinit();
            chunks += 1;
            if (chunks > wire.max_chunks) return error.TooManyChunks;
        }
    }
};

pub const Target = struct {
    descriptor: model.Descriptor,
    peer: *Host,
    token: u64 = 0,
    uart: [2][64]u8 = undefined,
    ops: [7]model.Action = undefined,

    pub fn provider(self: *Target) model.Provider {
        return .{
            .context = self,
            .performFn = perform,
            .flashFn = flash,
            .claimFn = claim,
            .releaseFn = release,
        };
    }

    fn claim(context: *anyopaque) !void {
        const self: *Target = @ptrCast(@alignCast(context));
        var scratch: [wire.max_line]u8 = undefined;
        const parsed = try self.peer.request(std.heap.page_allocator, .{
            .op = .claim,
            .probe_id = self.descriptor.probe_id,
            .board_id = self.descriptor.board_id,
        }, &scratch);
        defer parsed.deinit();
        if (!parsed.value.ok) return wire.mapError(parsed.value.err);
        if (parsed.value.token == 0) return error.BadLease;
        self.token = parsed.value.token;
    }

    fn release(context: *anyopaque) void {
        const self: *Target = @ptrCast(@alignCast(context));
        const token = self.token;
        self.token = 0;
        if (token == 0 or !self.peer.link.isOpen()) return;
        var scratch: [4096]u8 = undefined;
        const parsed = self.peer.request(std.heap.page_allocator, .{
            .op = .release,
            .probe_id = self.descriptor.probe_id,
            .board_id = self.descriptor.board_id,
            .token = token,
        }, &scratch) catch return;
        parsed.deinit();
    }

    fn flash(context: *anyopaque, elf: []const u8, out: []u8) ![]const u8 {
        const self: *Target = @ptrCast(@alignCast(context));
        if (self.token == 0) return error.NotReserved;
        if (elf.len == 0 or elf.len > wire.max_flash_elf) return error.InvalidElf;
        const sha = elf_image.sha256Hex(elf);
        try self.stageRemoteElf(elf, &sha);
        var scratch: [wire.max_line]u8 = undefined;
        const commit = try self.peer.request(std.heap.page_allocator, .{
            .op = .flash_commit,
            .probe_id = self.descriptor.probe_id,
            .board_id = self.descriptor.board_id,
            .token = self.token,
        }, &scratch);
        defer commit.deinit();
        if (!commit.value.ok) return wire.mapError(commit.value.err);
        if (commit.value.json.len > out.len) return error.TooLarge;
        @memcpy(out[0..commit.value.json.len], commit.value.json);
        return out[0..commit.value.json.len];
    }

    fn stageRemoteElf(self: *Target, elf: []const u8, sha: *const [64]u8) !void {
        var scratch: [wire.max_line]u8 = undefined;
        const begin = try self.peer.request(std.heap.page_allocator, .{
            .op = .flash_begin,
            .probe_id = self.descriptor.probe_id,
            .board_id = self.descriptor.board_id,
            .token = self.token,
            .total_len = @intCast(elf.len),
            .sha256 = sha,
        }, &scratch);
        defer begin.deinit();
        if (!begin.value.ok) return wire.mapError(begin.value.err);

        var offset: usize = 0;
        var hex_buf: [wire.raw_chunk_bytes * 2]u8 = undefined;
        while (offset < elf.len) {
            const take: usize = @min(wire.raw_chunk_bytes, elf.len - offset);
            encodeHex(elf[offset..][0..take], hex_buf[0 .. take * 2]);
            const ack = try self.peer.request(std.heap.page_allocator, .{
                .op = .flash_chunk,
                .probe_id = self.descriptor.probe_id,
                .board_id = self.descriptor.board_id,
                .token = self.token,
                .offset = @intCast(offset),
                .hex = hex_buf[0 .. take * 2],
            }, &scratch);
            defer ack.deinit();
            if (!ack.value.ok) return wire.mapError(ack.value.err);
            offset += take;
        }
    }

    fn perform(context: *anyopaque, action: model.Action, out: []u8) ![]const u8 {
        const self: *Target = @ptrCast(@alignCast(context));
        if (self.token == 0) return error.NotReserved;
        var scratch: [wire.max_line]u8 = undefined;
        const parsed = try self.peer.request(std.heap.page_allocator, .{
            .op = .perform,
            .probe_id = self.descriptor.probe_id,
            .board_id = self.descriptor.board_id,
            .token = self.token,
            .action = action,
        }, &scratch);
        defer parsed.deinit();
        if (!parsed.value.ok) return wire.mapError(parsed.value.err);
        if (parsed.value.json.len > out.len) return error.TooLarge;
        @memcpy(out[0..parsed.value.json.len], parsed.value.json);
        return out[0..parsed.value.json.len];
    }

    fn savePort(self: *Target, current: []const u8, port: []const u8) []const u8 {
        if (port.len == 0 or port.len > self.uart[0].len) return "";
        const side: usize = if (current.len != 0 and @intFromPtr(current.ptr) == @intFromPtr(&self.uart[0])) 1 else 0;
        @memcpy(self.uart[side][0..port.len], port);
        return self.uart[side][0..port.len];
    }
};

fn encodeHex(src: []const u8, dst: []u8) void {
    const digits = "0123456789abcdef";
    for (src, 0..) |byte, i| {
        dst[i * 2] = digits[byte >> 4];
        dst[i * 2 + 1] = digits[byte & 0x0f];
    }
}

pub fn scanHosts(hosts: []Host, targets: []Target, registry: *model.Registry) void {
    for (hosts) |*peer| {
        if (peer.lost) {
            peer.lost = false;
            registry.disconnect(peer.host_id);
        }
        syncHost(peer, targets, registry) catch {
            peer.lost = false;
            peer.close();
            registry.disconnect(peer.host_id);
        };
    }
}

fn syncHost(peer: *Host, targets: []Target, registry: *model.Registry) !void {
    var scratch: [wire.max_line]u8 = undefined;
    const parsed = try peer.request(std.heap.page_allocator, .{ .op = .list }, &scratch);
    defer parsed.deinit();
    if (!parsed.value.ok) return error.ProbeHostFailed;
    for (targets) |*item| {
        if (item.peer != peer) continue;
        const snap = findSnapshot(parsed.value.targets, item.descriptor);
        try applySnapshot(registry, item, snap);
    }
}

fn findSnapshot(list: []const wire.Snapshot, target: model.Descriptor) ?wire.Snapshot {
    for (list) |snap| {
        if (!std.mem.eql(u8, snap.probe_id, target.probe_id)) continue;
        if (!std.mem.eql(u8, snap.board_id, target.board_id)) continue;
        if (target.probe_serial.len != 0 and !std.mem.eql(u8, snap.probe_serial, target.probe_serial)) continue;
        return snap;
    }
    return null;
}

fn applySnapshot(registry: *model.Registry, item: *Target, maybe: ?wire.Snapshot) !void {
    const entry = findEntry(registry, item) orelse blk: {
        var initial = item.descriptor;
        initial.connection = .disconnected;
        initial.identity_verified = false;
        _ = try registry.add(initial, item.provider());
        break :blk findEntry(registry, item) orelse return;
    };
    const snap = maybe orelse {
        try registry.present(entry, false, "");
        return;
    };
    if (snap.operations.len > item.ops.len) return error.InvalidCapabilities;
    @memcpy(item.ops[0..snap.operations.len], snap.operations);
    entry.target.operations = item.ops[0..snap.operations.len];
    entry.target.capabilities = snap.capabilities;
    const port = if (snap.connected) item.savePort(entry.target.uart, snap.uart) else "";
    try registry.present(entry, snap.connected, port);
    if (!snap.identity_verified) entry.target.identity_verified = false;
}

fn findEntry(registry: *model.Registry, item: *Target) ?*model.Entry {
    for (&registry.entries) |*slot| if (slot.*) |*entry| {
        if (entry.provider.context == @as(*anyopaque, item)) return entry;
    };
    return null;
}

const LogProvider = struct {
    calls: usize = 0,
    flashes: usize = 0,
    fn perform(ctx: *anyopaque, _: model.Action, _: []u8) ![]const u8 {
        const self: *LogProvider = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return "{\"pc\":1234}";
    }
    fn flash(ctx: *anyopaque, elf: []const u8, out: []u8) ![]const u8 {
        const self: *LogProvider = @ptrCast(@alignCast(ctx));
        self.flashes += 1;
        return std.fmt.bufPrint(out, "{{\"flashed\":true,\"verified\":true,\"bytes\":{d}}}", .{elf.len});
    }
};

fn serveSession(
    io: std.Io,
    server: *std.Io.net.Server,
    host_id: []const u8,
    key: auth.Key,
    state: *probe_agent.State,
    max_requests: usize,
) anyerror!void {
    var stream = try server.accept(io);
    // Stop listening once connected so dropping the session also refuses reconnects.
    server.deinit(io);
    defer stream.close(io);
    var rx: [2048]u8 = undefined;
    var tx: [2048]u8 = undefined;
    var reader = stream.reader(io, &rx);
    var writer = stream.writer(io, &tx);
    var peer: probe_agent.Peer = .{
        .stream = stream,
        .session = try auth.authenticateAgent(io, &reader.interface, &writer.interface, host_id, key),
    };
    defer state.registry.release(&peer.owner);
    var count: usize = 0;
    while (count < max_requests) : (count += 1) {
        var scratch: [wire.max_line]u8 = undefined;
        const parsed = wire.receive(
            wire.Request,
            std.heap.page_allocator,
            &reader.interface,
            &peer.session,
            &scratch,
        ) catch return;
        defer parsed.deinit();
        if (parsed.value.op == .perform) {
            try wire.send(&writer.interface, &peer.session, wire.Reply{
                .ok = true,
                .chunk = true,
                .stream = @tagName(parsed.value.action),
            });
        } else if (parsed.value.op == .flash_commit) {
            try wire.send(&writer.interface, &peer.session, wire.Reply{
                .ok = true,
                .chunk = true,
                .stream = "flash:program_verify",
            });
        }
        var out: [4096]u8 = undefined;
        var snaps: [32]wire.Snapshot = undefined;
        const reply = probe_agent.dispatch(state, &peer, parsed.value, &snaps, &out) catch |err| wire.Reply{
            .ok = false,
            .err = @errorName(err),
        };
        try wire.send(&writer.interface, &peer.session, reply);
    }
}

test "authenticated probe-host adapter syncs claims streams chunks and disconnects on agent loss" {
    const io = std.testing.io;
    const key: auth.Key = @splat(0x42);
    var remote_reg: model.Registry = .{};
    var log: LogProvider = .{};
    _ = try remote_reg.add(.{
        .host_id = "agent-host",
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .probe_serial = "001083322193",
        .transport = "jlink-usb",
        .connection = .connected,
        .uart = "COM13",
        .identity_verified = true,
        .managed = false,
        .operations = &.{ .registers, .halt, .flash },
        .capabilities = .{ .hardware_debug = true, .flash = true },
    }, .{ .context = &log, .performFn = LogProvider.perform, .flashFn = LogProvider.flash });
    var agent_state: probe_agent.State = .{ .io = io, .host_id = "agent-host", .registry = &remote_reg };

    var bind = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try bind.listen(io, .{ .reuse_address = true });
    const port = server.socket.address.ip4.port;

    var hosts = [1]Host{.{
        .io = io,
        .host_id = "agent-host",
        .spec = .{ .tcp = .{ .address = "127.0.0.1", .port = port } },
        .secret_file = "/secret",
        .key = key,
    }};
    defer hosts[0].close();
    var targets = [1]Target{.{ .descriptor = .{
        .host_id = "agent-host",
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .probe_serial = "001083322193",
        .transport = "jlink-usb",
        .managed = false,
    }, .peer = &hosts[0] }};
    var local_reg: model.Registry = .{};

    const Run = union(enum) { server: anyerror!void, client: anyerror!void };
    var res: [2]Run = undefined;
    var sel: std.Io.Select(Run) = .init(io, &res);
    defer _ = sel.cancel();
    // Serve 6 requests (list, claim, perform, flash_begin, flash_chunk, flash_commit), then close.
    try sel.concurrent(.server, serveSession, .{ io, &server, "agent-host", key, &agent_state, 6 });
    try sel.concurrent(.client, clientFlow, .{ &hosts, &targets, &local_reg });
    try (switch (try sel.await()) {
        .server => |r| r,
        .client => |r| r,
    });
    try (switch (try sel.await()) {
        .server => |r| r,
        .client => |r| r,
    });
    try std.testing.expectEqual(@as(usize, 1), log.calls);
    try std.testing.expectEqual(@as(usize, 1), log.flashes);
    try std.testing.expectEqual(@as(usize, 2), hosts[0].chunks_seen);
}

fn clientFlow(hosts: *[1]Host, targets: *[1]Target, registry: *model.Registry) anyerror!void {
    scanHosts(hosts, targets, registry);
    const first_gen = registry.entries[0].?.generation;
    try std.testing.expectEqualStrings("COM13", registry.entries[0].?.target.uart);
    var owner: u8 = 0;
    const chosen: model.Selection = .{
        .host_id = "agent-host",
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .generation = first_gen,
    };
    try registry.reserve(&owner, chosen);
    var out: [256]u8 = undefined;
    const reply = try registry.perform(&owner, chosen, .registers, &out);
    try std.testing.expectEqualStrings("{\"pc\":1234}", reply);
    const flashed = try registry.flash(&owner, chosen, "remote-elf-bytes", &out);
    try std.testing.expectEqualStrings("{\"flashed\":true,\"verified\":true,\"bytes\":16}", flashed);
    // Next perform hits EOF because the agent dropped after 6 requests.
    try std.testing.expectError(error.AgentDisconnected, registry.perform(&owner, chosen, .halt, &out));
    // Next scan disconnects agent-host and removes the stale entry.
    scanHosts(hosts, targets, registry);
    try std.testing.expect(registry.entries[0] == null);
}

test "authenticated probe-host adapter stages multi-chunk ELF payloads without integer narrowing overflow" {
    const io = std.testing.io;
    const key: auth.Key = @splat(0x24);
    var remote_reg: model.Registry = .{};
    var log: LogProvider = .{};
    _ = try remote_reg.add(.{
        .host_id = "agent-host",
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .probe_serial = "001083322193",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = false,
        .operations = &.{ .registers, .flash },
        .capabilities = .{ .hardware_debug = true, .flash = true },
    }, .{ .context = &log, .performFn = LogProvider.perform, .flashFn = LogProvider.flash });
    var agent_state: probe_agent.State = .{ .io = io, .host_id = "agent-host", .registry = &remote_reg };

    var bind = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try bind.listen(io, .{ .reuse_address = true });
    const port = server.socket.address.ip4.port;

    var hosts = [1]Host{.{
        .io = io,
        .host_id = "agent-host",
        .spec = .{ .tcp = .{ .address = "127.0.0.1", .port = port } },
        .secret_file = "/secret",
        .key = key,
    }};
    defer hosts[0].close();
    var targets = [1]Target{.{ .descriptor = .{
        .host_id = "agent-host",
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .probe_serial = "001083322193",
        .transport = "jlink-usb",
        .managed = false,
    }, .peer = &hosts[0] }};
    var local_reg: model.Registry = .{};

    const Run = union(enum) { server: anyerror!void, client: anyerror!void };
    var res: [2]Run = undefined;
    var sel: std.Io.Select(Run) = .init(io, &res);
    defer _ = sel.cancel();
    // Serve 6 requests (list, claim, flash_begin, 2x flash_chunk, flash_commit).
    try sel.concurrent(.server, serveSession, .{ io, &server, "agent-host", key, &agent_state, 6 });
    try sel.concurrent(.client, struct {
        fn run(h: *[1]Host, t: *[1]Target, reg: *model.Registry) anyerror!void {
            scanHosts(h, t, reg);
            var owner: u8 = 0;
            const chosen: model.Selection = .{
                .host_id = "agent-host",
                .probe_id = "jlink-a",
                .board_id = "fpb-ra8e1",
                .generation = reg.entries[0].?.generation,
            };
            try reg.reserve(&owner, chosen);
            var big: [wire.raw_chunk_bytes + 3548]u8 = @splat(0x5a);
            var out: [256]u8 = undefined;
            const reply = try reg.flash(&owner, chosen, &big, &out);
            try std.testing.expectEqualStrings("{\"flashed\":true,\"verified\":true,\"bytes\":19932}", reply);
            reg.release(&owner);
        }
    }.run, .{ &hosts, &targets, &local_reg });
    try (switch (try sel.await()) {
        .server => |r| r,
        .client => |r| r,
    });
    try (switch (try sel.await()) {
        .server => |r| r,
        .client => |r| r,
    });
    try std.testing.expectEqual(@as(usize, 1), log.flashes);
}
