const std = @import("std");

const cli = @import("cli_app");
const ra8 = @import("ra8");

const lease_token = ra8.host.probe_host.lease_token;
const model = ra8.host.targets;
const probe_agent = cli.probe_agent;
const wire = ra8.host.probe_host.wire;

fn noop(_: *anyopaque, _: model.Action, _: []u8) ![]const u8 {
    return "{\"ok\":true}";
}

test "probe-agent CLI supports matrix stdio and tcp modes and rejects invalid flag combinations" {
    const mat = try probe_agent.parse(&.{ "emu", "probe-agent", "--matrix" });
    try std.testing.expect(mat == .matrix);

    const tcp_mode = try probe_agent.parse(&.{
        "emu",           "probe-agent",
        "--targets",     "t.json",
        "--secret-file", "s.key",
        "--host-id",     "bench-a",
        "--listen",      "tcp:127.0.0.1:0",
    });
    try std.testing.expectEqualStrings("bench-a", tcp_mode.serve.host_id);
    try std.testing.expect(tcp_mode.serve.where == .tcp);

    const stdio_mode = try probe_agent.parse(&.{
        "emu",           "probe-agent",
        "--targets",     "t.json",
        "--secret-file", "s.key",
        "--host-id",     "bench-stdio",
        "--stdio",
    });
    try std.testing.expectEqualStrings("bench-stdio", stdio_mode.serve.host_id);
    try std.testing.expect(stdio_mode.serve.where == .stdio);

    try std.testing.expectError(error.BadArguments, probe_agent.parse(&.{
        "emu",             "probe-agent",
        "--targets",       "t.json",
        "--secret-file",   "s.key",
        "--host-id",       "bench-a",
        "--stdio",         "--listen",
        "tcp:127.0.0.1:0",
    }));
    try std.testing.expectError(error.BadArguments, probe_agent.parse(&.{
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

    var state: probe_agent.State = .{ .io = std.testing.io, .host_id = "bench-a", .registry = &registry };
    var one: probe_agent.Peer = .{};
    var two: probe_agent.Peer = .{};
    var snaps: [32]wire.Snapshot = undefined;
    var out: [256]u8 = undefined;

    const listed = try probe_agent.dispatch(&state, &one, .{ .op = .list }, &snaps, &out);
    try std.testing.expectEqual(@as(usize, 1), listed.targets.len);
    const c1 = try probe_agent.dispatch(&state, &one, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out);
    try std.testing.expectEqual(@as(u64, 1), c1.token);
    try std.testing.expectError(error.TargetBusy, probe_agent.dispatch(&state, &two, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out));
    _ = try probe_agent.dispatch(&state, &one, .{ .op = .release, .token = c1.token }, &snaps, &out);
    const c2 = try probe_agent.dispatch(&state, &two, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out);
    try std.testing.expectEqual(@as(u64, 2), c2.token);
    try std.testing.expectError(error.StaleLease, probe_agent.dispatch(&state, &one, .{
        .op = .perform,
        .probe_id = "probe-a",
        .board_id = "board-a",
        .token = c1.token,
        .action = .registers,
    }, &snaps, &out));
}

test "probe-agent parse accepts optional lease-key-file and lease-token flags" {
    const mode = try probe_agent.parse(&.{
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

    try std.testing.expectError(error.BadArguments, probe_agent.parse(&.{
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
    var state: probe_agent.State = .{
        .io = std.testing.io,
        .host_id = "bench-a",
        .registry = &registry,
        .lease_key = key,
        .now_unix = 1000,
    };
    var peer: probe_agent.Peer = .{};
    var snaps: [32]wire.Snapshot = undefined;
    var out: [256]u8 = undefined;

    try std.testing.expectError(error.MalformedLeaseToken, probe_agent.dispatch(&state, &peer, .{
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
    const claimed = try probe_agent.dispatch(&state, &peer, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .lease_token = tok2,
    }, &snaps, &out);

    _ = try probe_agent.dispatch(&state, &peer, .{
        .op = .perform,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .token = claimed.token,
        .action = .registers,
    }, &snaps, &out);

    // Expiring mid-session blocks subsequent operations before touching hardware.
    state.now_unix = 1500;
    try std.testing.expectError(error.LeaseExpired, probe_agent.dispatch(&state, &peer, .{
        .op = .perform,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .token = claimed.token,
        .action = .registers,
    }, &snaps, &out));

    _ = try probe_agent.dispatch(&state, &peer, .{ .op = .release, .token = claimed.token }, &snaps, &out);

    state.now_unix = 1000;
    var tok1_buf: [256]u8 = undefined;
    const tok1 = try lease_token.format(key, .{
        .board_id = "ek-ra8d2",
        .serial = "001086567198",
        .generation = 1,
        .expires_unix = 1500,
    }, &tok1_buf);
    try std.testing.expectError(error.StaleLeaseGeneration, probe_agent.dispatch(&state, &peer, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "ek-ra8d2",
        .lease_token = tok1,
    }, &snaps, &out));
}
