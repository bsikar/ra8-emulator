//! Native probe-host agent (`ra8_emulator probe-agent`): supports TCP listener
//! mode (`--listen tcp:HOST:PORT`), host-profile spawned pipe mode (`--stdio`),
//! and OS/probe/transport matrix inspection (`--matrix`). Every frame after the
//! `RA8PH2` handshake carries a directional HMAC-SHA256 and monotonic sequence
//! number, flash/debug operations stream progress chunks before the finite
//! reply, and peer disconnect drops reservations and staged images immediately.
const builtin = @import("builtin");
const std = @import("std");

const custodian_flags = @import("custodian_flags.zig");
const host = @import("ra8_host");
const listen = @import("serve/listen.zig");
const loop = @import("serve/loop.zig");
const probe_dispatch = @import("probe_dispatch.zig");
const probe_stage = @import("probe_stage.zig");
const ra8_host = @import("ra8_host");
const target_bindings = @import("serve/targets.zig");

const auth = host.probe_host.auth;
const lease_token = host.probe_host.lease_token;
const matrix = host.probe_host.matrix;
const model = host.targets;
const sock_ready = host.sock.ready;
const target_lease = host.target_lease;
const win32 = host.win32;
const wire = host.probe_host.wire;

pub const Mode = union(enum) {
    matrix,
    serve: struct {
        targets: []const u8,
        secret_file: []const u8,
        host_id: []const u8,
        where: union(enum) { stdio, tcp: std.Io.net.IpAddress },
        lease_key_file: ?[]const u8 = null,
        lease_token: ?[]const u8 = null,
        custodian: custodian_flags.Args = .{},
    },
};

pub const Peer = struct {
    stream: std.Io.net.Stream = undefined,
    session: auth.Session = .{ .tx_key = @splat(0), .rx_key = @splat(0) },
    owner: u8 = 0,
    token: u64 = 0,
    lease_slot: usize = 0,
    lease_generation: u64 = 0,
    lease_expires_unix: u64 = 0,
    lease_active: bool = false,
    stage: probe_stage.Stage = .{},
};

const RawFlags = struct {
    targets: ?[]const u8 = null,
    secret: ?[]const u8 = null,
    host_id: ?[]const u8 = null,
    spec: ?listen.Spec = null,
    stdio: bool = false,
    lease_key_file: ?[]const u8 = null,
    lease_token: ?[]const u8 = null,
    custodian: custodian_flags.Args = .{},
};

pub fn parse(argv: []const []const u8) !Mode {
    if (argv.len < 3 or !std.mem.eql(u8, argv[1], "probe-agent")) return error.BadArguments;
    if (argv.len == 3 and std.mem.eql(u8, argv[2], "--matrix")) return .matrix;
    var raw: RawFlags = .{};
    var index: usize = 2;
    while (index < argv.len) {
        if (std.mem.eql(u8, argv[index], "--stdio") and !raw.stdio) {
            raw.stdio = true;
            index += 1;
            continue;
        }
        if (index + 1 >= argv.len) return error.BadArguments;
        try applyFlag(&raw, argv[index], argv[index + 1]);
        index += 2;
    }
    return finishParse(raw);
}

fn finishParse(raw: RawFlags) !Mode {
    if (raw.stdio == (raw.spec != null) or !raw.custodian.consistent()) return error.BadArguments;
    const id = raw.host_id orelse return error.BadArguments;
    if (id.len == 0) return error.BadArguments;
    return .{ .serve = .{
        .targets = raw.targets orelse return error.BadArguments,
        .secret_file = raw.secret orelse return error.BadArguments,
        .host_id = id,
        .where = if (raw.stdio) .stdio else .{ .tcp = switch (raw.spec.?) {
            .tcp => |addr| addr,
            .unix => return error.BadArguments,
        } },
        .lease_key_file = raw.lease_key_file,
        .lease_token = raw.lease_token,
        .custodian = raw.custodian,
    } };
}

fn applyFlag(raw: *RawFlags, flag: []const u8, value: []const u8) !void {
    const slots = [_]struct { name: []const u8, slot: *?[]const u8, non_empty: bool }{
        .{ .name = "--targets", .slot = &raw.targets, .non_empty = false },
        .{ .name = "--secret-file", .slot = &raw.secret, .non_empty = false },
        .{ .name = "--host-id", .slot = &raw.host_id, .non_empty = false },
        .{ .name = "--lease-key-file", .slot = &raw.lease_key_file, .non_empty = true },
        .{ .name = "--lease-token", .slot = &raw.lease_token, .non_empty = true },
    };
    for (slots) |entry| {
        if (!std.mem.eql(u8, flag, entry.name)) continue;
        if (entry.slot.* != null) return error.BadArguments;
        if (entry.non_empty and value.len == 0) return error.BadArguments;
        entry.slot.* = value;
        return;
    }
    if (try custodian_flags.applyFlag(&raw.custodian, flag, value)) return;
    if (std.mem.eql(u8, flag, "--listen") and raw.spec == null) {
        raw.spec = try listen.Spec.parse(value);
        return;
    }
    return error.BadArguments;
}

const LeaseConfig = struct {
    key: ?lease_token.Key = null,
    default_token: ?[]const u8 = null,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    return runWithEnv(allocator, io, null, argv);
}

pub fn runWithEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const mode = parse(argv) catch |err| {
        std.debug.print("probe-agent: {s}\n", .{@errorName(err)});
        return 2;
    };
    switch (mode) {
        .matrix => {
            var buf: [4096]u8 = undefined;
            var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
            try matrix.writeJson(&stdout.interface);
            try stdout.interface.writeByte('\n');
            try stdout.interface.flush();
            return 0;
        },
        .serve => |args| return runAgent(allocator, io, env, args),
    }
}

fn envLeaseToken(env: ?*const std.process.Environ.Map) ?[]const u8 {
    const map = env orelse return null;
    const val = map.get("RA8_LEASE_TOKEN") orelse return null;
    return if (val.len != 0) val else null;
}

fn runAgent(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    args: anytype,
) !u8 {
    const key = auth.readKey(io, args.secret_file) catch |err| {
        std.debug.print("probe-agent: secret: {s}\n", .{@errorName(err)});
        return 1;
    };
    const lease_key: ?lease_token.Key = if (args.lease_key_file) |path| auth.readKey(io, path) catch |err| {
        std.debug.print("probe-agent: lease-key: {s}\n", .{@errorName(err)});
        return 1;
    } else null;
    const lease: LeaseConfig = .{
        .key = lease_key,
        .default_token = args.lease_token orelse envLeaseToken(env),
    };
    var inventory: target_bindings.Inventory = .{};
    defer inventory.close();
    inventory.attachCustodian(allocator, io, args.custodian, env) catch |err| {
        std.debug.print("probe-agent: custodian: {s}\n", .{@errorName(err)});
        return 1;
    };
    inventory.open(allocator, io, args.targets, null) catch |err| {
        std.debug.print("probe-agent: targets: {s}\n", .{@errorName(err)});
        return 1;
    };
    const outcome = switch (args.where) {
        .stdio => serveStdio(allocator, io, args.host_id, key, lease, &inventory.registry),
        .tcp => |addr| serveTcp(allocator, io, args.host_id, addr, key, lease, &inventory.registry),
    };
    outcome catch |err| {
        std.debug.print("probe-agent: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

pub const State = struct {
    io: std.Io,
    host_id: []const u8,
    registry: *model.Registry,
    next_token: u64 = 0,
    peers: [8]?Peer = @splat(null),
    lease_key: ?lease_token.Key = null,
    default_lease_token: ?[]const u8 = null,
    now_unix: ?u64 = null,
    lease_fences: [32]target_lease.Fence = @splat(.{}),

    fn closeAll(self: *State) void {
        for (&self.peers) |*slot| if (slot.*) |*peer| {
            peer.stage.drop();
            self.registry.release(&peer.owner);
            peer.stream.close(self.io);
            slot.* = null;
        };
    }
};

fn serveStdio(
    allocator: std.mem.Allocator,
    io: std.Io,
    host_id: []const u8,
    key: auth.Key,
    lease: LeaseConfig,
    registry: *model.Registry,
) !void {
    const stdin = std.Io.File.stdin();
    var tx: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &tx);
    var peer: Peer = .{
        .session = try auth.authenticateAgentFrom(io, .{ .pipe = .{ .file = stdin } }, &writer.interface, host_id, key),
    };
    var state: State = .{
        .io = io,
        .host_id = host_id,
        .registry = registry,
        .lease_key = lease.key,
        .default_lease_token = lease.default_token,
    };
    defer {
        peer.stage.drop();
        state.registry.release(&peer.owner);
    }
    while (true) {
        var scratch: [wire.max_line]u8 = undefined;
        const parsed = wire.receivePipe(
            wire.Request,
            allocator,
            io,
            stdin,
            &peer.session,
            &scratch,
            300_000,
        ) catch |err| {
            if (err == error.AgentDisconnected) return;
            return err;
        };
        defer parsed.deinit();
        try answerPeer(&state, &peer, parsed.value, &writer.interface);
    }
}

fn serveTcp(
    allocator: std.mem.Allocator,
    io: std.Io,
    host_id: []const u8,
    address: std.Io.net.IpAddress,
    key: auth.Key,
    lease: LeaseConfig,
    registry: *model.Registry,
) !void {
    var addr = address;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    catchStops();
    std.debug.print("probe-agent: listening on tcp:{f}\n", .{server.socket.address});
    var state: State = .{
        .io = io,
        .host_id = host_id,
        .registry = registry,
        .lease_key = lease.key,
        .default_lease_token = lease.default_token,
    };
    defer state.closeAll();
    while (!loop.stopping.load(.acquire)) {
        if ((try sock_ready.wait(io, server.socket.handle, 10)).any()) {
            acceptOne(io, &server, host_id, key, &state);
        }
        stepPeers(allocator, &state);
    }
}

fn acceptOne(io: std.Io, server: *std.Io.net.Server, host_id: []const u8, key: auth.Key, state: *State) void {
    var client = server.accept(io) catch return;
    for (&state.peers) |*slot| if (slot.* == null) {
        var tx: [1024]u8 = undefined;
        var writer = client.writer(io, &tx);
        const session = auth.authenticateAgentFrom(
            io,
            .{ .socket = .{ .handle = client.socket.handle } },
            &writer.interface,
            host_id,
            key,
        ) catch {
            client.close(io);
            return;
        };
        slot.* = .{ .stream = client, .session = session };
        return;
    };
    client.close(io);
}

fn stepPeers(allocator: std.mem.Allocator, state: *State) void {
    for (&state.peers) |*slot| if (slot.*) |*peer| {
        const ready = sock_ready.wait(state.io, peer.stream.socket.handle, 1) catch {
            dropPeer(state, slot);
            continue;
        };
        if (!ready.any()) continue;
        handleOne(allocator, state, peer) catch dropPeer(state, slot);
    };
}

fn dropPeer(state: *State, slot: *?Peer) void {
    if (slot.*) |*peer| {
        peer.stage.drop();
        state.registry.release(&peer.owner);
        peer.stream.close(state.io);
        slot.* = null;
    }
}

fn handleOne(allocator: std.mem.Allocator, state: *State, peer: *Peer) !void {
    var tx: [4096]u8 = undefined;
    var scratch: [wire.max_line]u8 = undefined;
    var writer = peer.stream.writer(state.io, &tx);
    const parsed = try wire.receiveSocket(
        wire.Request,
        allocator,
        state.io,
        peer.stream.socket.handle,
        &peer.session,
        &scratch,
        10_000,
    );
    defer parsed.deinit();
    try answerPeer(state, peer, parsed.value, &writer.interface);
}

fn answerPeer(state: *State, peer: *Peer, req: wire.Request, writer: *std.Io.Writer) !void {
    if (req.op == .perform) {
        try wire.send(writer, &peer.session, wire.Reply{ .ok = true, .chunk = true, .stream = @tagName(req.action) });
    } else if (req.op == .flash_commit) {
        try wire.send(writer, &peer.session, wire.Reply{ .ok = true, .chunk = true, .stream = "flash:program_verify" });
    }
    var out: [16384]u8 = undefined;
    var snaps: [32]wire.Snapshot = undefined;
    const reply = dispatch(state, peer, req, &snaps, &out) catch |err| wire.Reply{
        .ok = false,
        .err = @errorName(err),
    };
    try wire.send(writer, &peer.session, reply);
}

pub fn dispatch(
    state: *State,
    peer: *Peer,
    req: wire.Request,
    snaps: *[32]wire.Snapshot,
    out: []u8,
) !wire.Reply {
    return probe_dispatch.execute(state, peer, req, snaps, out);
}

fn catchStops() void {
    if (builtin.os.tag == .windows) {
        _ = win32.SetConsoleCtrlHandler(onConsoleStop, .TRUE);
        return;
    }
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onStop },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
    std.posix.sigaction(std.posix.SIG.HUP, &action, null);
    std.posix.sigaction(std.posix.SIG.QUIT, &action, null);
}

fn onStop(_: std.posix.SIG) callconv(.c) void {
    loop.stopping.store(true, .release);
}

fn onConsoleStop(_: win32.DWORD) callconv(.winapi) win32.BOOL {
    loop.stopping.store(true, .release);
    return .TRUE;
}

fn noop(_: *anyopaque, _: model.Action, _: []u8) ![]const u8 {
    return "{\"ok\":true}";
}

test "probe-agent CLI supports matrix stdio and tcp modes and rejects invalid flag combinations" {
    const mat = try parse(&.{ "emu", "probe-agent", "--matrix" });
    try std.testing.expect(mat == .matrix);

    const tcp_mode = try parse(&.{
        "emu",           "probe-agent",
        "--targets",     "t.json",
        "--secret-file", "s.key",
        "--host-id",     "bench-a",
        "--listen",      "tcp:127.0.0.1:0",
    });
    try std.testing.expectEqualStrings("bench-a", tcp_mode.serve.host_id);
    try std.testing.expect(tcp_mode.serve.where == .tcp);

    const stdio_mode = try parse(&.{
        "emu",           "probe-agent",
        "--targets",     "t.json",
        "--secret-file", "s.key",
        "--host-id",     "bench-stdio",
        "--stdio",
    });
    try std.testing.expectEqualStrings("bench-stdio", stdio_mode.serve.host_id);
    try std.testing.expect(stdio_mode.serve.where == .stdio);

    try std.testing.expectError(error.BadArguments, parse(&.{
        "emu",             "probe-agent",
        "--targets",       "t.json",
        "--secret-file",   "s.key",
        "--host-id",       "bench-a",
        "--stdio",         "--listen",
        "tcp:127.0.0.1:0",
    }));
    try std.testing.expectError(error.BadArguments, parse(&.{
        "emu",           "probe-agent",
        "--targets",     "t.json",
        "--secret-file", "s.key",
        "--host-id",     "bench-a",
        "--listen",      "unix:/tmp/a.sock",
    }));
}

test "probe-agent dispatch enforces competing reservations and stale lease tokens" {
    var registry: model.Registry = .{};
    var dummy: u8 = 0;
    _ = try registry.add(.{
        .host_id = "bench-a",
        .probe_id = "probe-a",
        .board_id = "board-a",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = false,
        .operations = &.{.registers},
        .capabilities = .{ .hardware_debug = true },
    }, .{ .context = &dummy, .performFn = noop });

    var state: State = .{ .io = std.testing.io, .host_id = "bench-a", .registry = &registry };
    var one: Peer = .{};
    var two: Peer = .{};
    var snaps: [32]wire.Snapshot = undefined;
    var out: [256]u8 = undefined;

    const listed = try dispatch(&state, &one, .{ .op = .list }, &snaps, &out);
    try std.testing.expectEqual(@as(usize, 1), listed.targets.len);
    const c1 = try dispatch(&state, &one, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out);
    try std.testing.expectEqual(@as(u64, 1), c1.token);
    try std.testing.expectError(error.TargetBusy, dispatch(&state, &two, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out));
    _ = try dispatch(&state, &one, .{ .op = .release, .token = c1.token }, &snaps, &out);
    const c2 = try dispatch(&state, &two, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out);
    try std.testing.expectEqual(@as(u64, 2), c2.token);
    try std.testing.expectError(error.StaleLease, dispatch(&state, &one, .{
        .op = .perform,
        .probe_id = "probe-a",
        .board_id = "board-a",
        .token = c1.token,
        .action = .registers,
    }, &snaps, &out));
}

test "probe-agent parse accepts optional lease-key-file and lease-token flags" {
    const mode = try parse(&.{
        "emu",
        "probe-agent",
        "--targets",
        "t.json",
        "--secret-file",
        "s.key",
        "--host-id",
        "bench-a",
        "--stdio",
        "--lease-key-file",
        "lease.key",
        "--lease-token",
        "tok-123",
    });
    try std.testing.expectEqualStrings("lease.key", mode.serve.lease_key_file.?);
    try std.testing.expectEqualStrings("tok-123", mode.serve.lease_token.?);

    try std.testing.expectError(error.BadArguments, parse(&.{
        "emu",
        "probe-agent",
        "--targets",
        "t.json",
        "--secret-file",
        "s.key",
        "--host-id",
        "bench-a",
        "--stdio",
        "--lease-key-file",
        "",
    }));
}

test "probe-agent dispatch enforces external lease tokens and fencing when lease_key is configured" {
    var registry: model.Registry = .{};
    var dummy: u8 = 0;
    _ = try registry.add(.{
        .host_id = "bench-a",
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .probe_serial = "001086567198",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = false,
        .operations = &.{.registers},
        .capabilities = .{ .hardware_debug = true },
    }, .{ .context = &dummy, .performFn = noop });

    const key: lease_token.Key = @splat(0x33);
    var state: State = .{
        .io = std.testing.io,
        .host_id = "bench-a",
        .registry = &registry,
        .lease_key = key,
        .now_unix = 1000,
    };
    var peer: Peer = .{};
    var snaps: [32]wire.Snapshot = undefined;
    var out: [256]u8 = undefined;

    try std.testing.expectError(error.MalformedLeaseToken, dispatch(&state, &peer, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
    }, &snaps, &out));

    var tok2_buf: [256]u8 = undefined;
    const tok2 = try lease_token.format(key, .{
        .board_id = "ek-ra8d2",
        .serial = "001086567198",
        .generation = 2,
        .expires_unix = 1500,
    }, &tok2_buf);
    const claimed = try dispatch(&state, &peer, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .lease_token = tok2,
    }, &snaps, &out);

    _ = try dispatch(&state, &peer, .{
        .op = .perform,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .token = claimed.token,
        .action = .registers,
    }, &snaps, &out);

    // Expiring mid-session blocks subsequent operations before touching hardware.
    state.now_unix = 1500;
    try std.testing.expectError(error.LeaseExpired, dispatch(&state, &peer, .{
        .op = .perform,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .token = claimed.token,
        .action = .registers,
    }, &snaps, &out));

    _ = try dispatch(&state, &peer, .{ .op = .release, .token = claimed.token }, &snaps, &out);

    state.now_unix = 1000;
    var tok1_buf: [256]u8 = undefined;
    const tok1 = try lease_token.format(key, .{
        .board_id = "ek-ra8d2",
        .serial = "001086567198",
        .generation = 1,
        .expires_unix = 1500,
    }, &tok1_buf);
    try std.testing.expectError(error.StaleLeaseGeneration, dispatch(&state, &peer, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .lease_token = tok1,
    }, &snaps, &out));
}
