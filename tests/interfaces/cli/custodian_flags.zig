//! CLI flag parsing, environment precedence, and probe-agent/serve custodian wiring tests.
const std = @import("std");

const cli = @import("cli_app");
const mock_server = @import("../../host/custodian/mock_server.zig");
const ra8 = @import("ra8");

const custodian_flags = cli.custodian_flags;
const probe_agent = cli.probe_agent;
const serve_main = cli.serve.main;
const wire = ra8.host.probe_host.wire;

test "serve parses custodian flags and rejects invalid URLs duplicates or conflicting auth" {
    const valid = serve_main.parse(&.{
        "emu",                        "serve",
        "--targets",                  "targets.json",
        "--custodian-url",            "https://plane.example.internal:8443",
        "--custodian-token-file",     "/etc/ra8/custodian.tok",
        "--custodian-ca",             "/etc/ra8/ca.pem",
        "--custodian-cert",           "/etc/ra8/client.pem",
        "--custodian-key",            "/etc/ra8/client.key",
        "--custodian-neutral-helper", "/usr/local/libexec/ra8-custodian-sign-neutral",
        "--stdio",
    }).?;
    try std.testing.expectEqualStrings("https://plane.example.internal:8443", valid.custodian.url.?);
    try std.testing.expectEqualStrings("/etc/ra8/custodian.tok", valid.custodian.token_file.?);
    try std.testing.expectEqualStrings("/etc/ra8/ca.pem", valid.custodian.ca_file.?);
    try std.testing.expectEqualStrings("/etc/ra8/client.pem", valid.custodian.cert_file.?);
    try std.testing.expectEqualStrings("/etc/ra8/client.key", valid.custodian.key_file.?);
    try std.testing.expectEqualStrings(
        "/usr/local/libexec/ra8-custodian-sign-neutral",
        valid.custodian.neutral_helper.?,
    );

    // Reject conflicting token + token-file.
    try std.testing.expect(serve_main.parse(&.{
        "emu",                    "serve",
        "--custodian-url",        "http://127.0.0.1:8080",
        "--custodian-token",      "abc",
        "--custodian-token-file", "/tmp/tok",
        "--stdio",
    }) == null);

    // Reject partial mTLS cert without key.
    try std.testing.expect(serve_main.parse(&.{
        "emu",              "serve",
        "--custodian-url",  "https://plane.example.internal:8443",
        "--custodian-cert", "/etc/ra8/client.pem",
        "--stdio",
    }) == null);

    // Reject invalid URL scheme and duplicate flags.
    try std.testing.expect(serve_main.parse(&.{
        "emu",             "serve",
        "--custodian-url", "ftp://127.0.0.1:8080",
        "--stdio",
    }) == null);
    try std.testing.expect(serve_main.parse(&.{
        "emu",             "serve",
        "--custodian-url", "http://127.0.0.1:8080",
        "--custodian-url", "http://127.0.0.1:8081",
        "--stdio",
    }) == null);
}

test "probe-agent parses custodian flags and rejects invalid combinations" {
    const parsed = try probe_agent.parse(&.{
        "emu",                   "probe-agent",
        "--targets",             "t.json",
        "--secret-file",         "s.key",
        "--host-id",             "star",
        "--stdio",               "--custodian-url",
        "http://127.0.0.1:9000", "--custodian-token",
        "secret-tok",
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9000", parsed.serve.custodian.url.?);
    try std.testing.expectEqualStrings("secret-tok", parsed.serve.custodian.token.?);

    try std.testing.expectError(error.BadArguments, probe_agent.parse(&.{
        "emu",           "probe-agent",
        "--targets",     "t.json",
        "--secret-file", "s.key",
        "--host-id",     "star",
        "--stdio",       "--custodian-url",
        "not-a-url",
    }));
    try std.testing.expectError(error.BadArguments, probe_agent.parse(&.{
        "emu",                   "probe-agent",
        "--targets",             "t.json",
        "--secret-file",         "s.key",
        "--host-id",             "star",
        "--stdio",               "--custodian-url",
        "http://127.0.0.1:9000", "--custodian-token",
        "a",                     "--custodian-token-file",
        "b",
    }));
}

test "custodian_flags resolves CLI over RA8_CUSTODIAN and RA8_CI environment variables" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var empty_env = std.process.Environ.Map.init(alloc);
    defer empty_env.deinit();
    try std.testing.expect((try custodian_flags.resolve(alloc, io, .{}, &empty_env)) == null);
    try std.testing.expectError(
        error.InvalidCustodianConfig,
        custodian_flags.resolve(alloc, io, .{ .token = "orphan" }, &empty_env),
    );

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("RA8_CI_SERVER_URL", "https://ci.example.internal:8443");
    try env.put("RA8_CI_SERVER_CA", "/etc/ra8/ci-ca.pem");
    try env.put("RA8_CI_CLIENT_CERT", "/etc/ra8/ci-client.pem");
    try env.put("RA8_CI_CLIENT_KEY", "/etc/ra8/ci-client.key");

    var from_ci = (try custodian_flags.resolve(alloc, io, .{}, &env)).?;
    defer from_ci.deinit();
    try std.testing.expectEqualStrings("https://ci.example.internal:8443", from_ci.config.url);
    try std.testing.expectEqualStrings("/etc/ra8/ci-ca.pem", from_ci.config.ca_file.?);
    try std.testing.expect(from_ci.config.usesMtls());

    try env.put("RA8_CUSTODIAN_URL", "http://127.0.0.1:9100");
    try env.put("RA8_CUSTODIAN_TOKEN", "env-token");
    var from_primary = (try custodian_flags.resolve(
        alloc,
        io,
        .{ .url = "http://127.0.0.1:9200", .token = "cli-token" },
        &env,
    )).?;
    defer from_primary.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:9200", from_primary.config.url);
    try std.testing.expectEqualStrings("cli-token", from_primary.config.token.?);
}

fn dummyPerform(_: *anyopaque, _: ra8.host.targets.Action, _: []u8) anyerror![]const u8 {
    return "{\"ok\":true}";
}

fn signStub(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8) anyerror![]u8 {
    return allocator.dupe(u8, "receipt-ok");
}

test "Inventory.attachCustodian wires managed targets for probe-agent dispatch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    var inventory: cli.target_bindings.Inventory = .{};
    defer inventory.close();
    try inventory.attachCustodian(alloc, io, .{ .url = try server.url(&url_buf) }, null);
    var dummy: u8 = 0;
    inventory.custodian_client.?.neutral_producer = .{ .context = &dummy, .produceFn = signStub };

    _ = try inventory.registry.add(.{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = true,
        .operations = &.{.registers},
        .capabilities = .{ .hardware_debug = true },
    }, .{ .context = &dummy, .performFn = dummyPerform });

    var state: probe_agent.State = .{ .io = io, .host_id = "star", .registry = &inventory.registry };
    var peer: probe_agent.Peer = .{};
    var snaps: [32]wire.Snapshot = undefined;
    var out: [256]u8 = undefined;

    const claimed = try probe_agent.dispatch(&state, &peer, .{
        .op = .claim,
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
    }, &snaps, &out);
    try std.testing.expect(server.has_lease);
    _ = try probe_agent.dispatch(&state, &peer, .{
        .op = .perform,
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .token = claimed.token,
        .action = .registers,
    }, &snaps, &out);
    try std.testing.expectEqual(@as(usize, 1), server.heartbeat_calls);
    _ = try probe_agent.dispatch(&state, &peer, .{ .op = .release, .token = claimed.token }, &snaps, &out);
    try std.testing.expect(!server.has_lease);
    try std.testing.expectEqual(@as(usize, 1), server.free_calls);
}
