//! Loopback HTTP integration tests for the bench custodian adapter and RPC wiring.
const builtin = @import("builtin");
const std = @import("std");

const mock_server = @import("mock_server.zig");
const ra8 = @import("ra8");

const custodian = ra8.host.custodian;
const model = ra8.host.targets;
const rpc_targets = ra8.rpc.targets;
const served = ra8.rpc.session.server;
const wire = ra8.rpc.targets_wire;

const DummyProvider = struct {
    calls: usize = 0,
    claim_calls: usize = 0,
    release_calls: usize = 0,
    fail_claim: bool = false,

    fn perform(ctx: *anyopaque, _: model.Action, _: []u8) anyerror![]const u8 {
        const self: *DummyProvider = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return "{\"ok\":true}";
    }

    fn claim(ctx: *anyopaque) anyerror!void {
        const self: *DummyProvider = @ptrCast(@alignCast(ctx));
        self.claim_calls += 1;
        if (self.fail_claim) return error.TargetBusy;
    }

    fn release(ctx: *anyopaque) void {
        const self: *DummyProvider = @ptrCast(@alignCast(ctx));
        self.release_calls += 1;
    }

    fn provider(self: *DummyProvider) model.Provider {
        return .{
            .context = self,
            .performFn = perform,
            .claimFn = claim,
            .releaseFn = release,
        };
    }
};

fn signReceipt(_: *anyopaque, allocator: std.mem.Allocator, challenge_json: []const u8) anyerror![]u8 {
    return std.fmt.allocPrint(allocator, "signed:{d}", .{challenge_json.len});
}

fn testProducer() custodian.NeutralProducer {
    var dummy: u8 = 0;
    return .{ .context = &dummy, .produceFn = signReceipt };
}

fn managedDescriptor(board_id: []const u8) model.Descriptor {
    return .{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = board_id,
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = true,
        .operations = &.{ .registers, .halt },
        .capabilities = .{ .hardware_debug = true },
    };
}

test "custodian HTTP adapter grants fenced leases verifies heartbeats and releases cleanly" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();
    server.require_token = "bench-secret-token";
    server.pending_polls = 1;

    var url_buf: [64]u8 = undefined;
    var client = try custodian.Client.init(alloc, io, .{
        .url = try server.url(&url_buf),
        .token = "bench-secret-token",
        .poll_interval_ms = 5,
        .grant_wait_ms = 2000,
    });
    defer client.deinit();
    client.neutral_producer = testProducer();
    try client.healthCheck();

    var registry: model.Registry = .{ .custodian = client.custodian() };
    var prov: DummyProvider = .{};
    const gen = try registry.add(managedDescriptor("ek-ra8d2"), prov.provider());
    const sel: model.Selection = .{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
    };

    var owner: u8 = 0;
    try registry.reserve(&owner, sel);
    const lease = client.activeLease("ek-ra8d2").?;
    try std.testing.expectEqual(@as(u64, 1), lease.fencing_token);
    try std.testing.expect(custodian.protocol.validUuidV7(lease.lease_id));
    try std.testing.expectEqualStrings("2030-01-01T00:00:00Z", lease.expires_at);

    _ = try registry.perform(&owner, sel, .registers, &.{});
    try std.testing.expectEqual(@as(usize, 1), prov.calls);
    try std.testing.expectEqual(@as(usize, 1), server.heartbeat_calls);

    registry.release(&owner);
    try std.testing.expect(client.activeLease("ek-ra8d2") == null);
    try std.testing.expectEqual(@as(usize, 1), server.challenge_calls);
    try std.testing.expectEqual(@as(usize, 1), server.free_calls);
    try std.testing.expect(server.last_receipt_len > 0);
    try std.testing.expect(!server.has_lease);
}

test "custodian adapter refuses competing reservations and cancels raced waiters" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    const base_url = try server.url(&url_buf);
    var client_a = try custodian.Client.init(alloc, io, .{ .url = base_url });
    defer client_a.deinit();
    client_a.neutral_producer = testProducer();

    var client_b = try custodian.Client.init(alloc, io, .{ .url = base_url });
    defer client_b.deinit();
    client_b.neutral_producer = testProducer();

    const lease_a = try client_a.acquireLease("ek-ra8d2");
    try std.testing.expectEqual(@as(u64, 1), lease_a.fencing_token);

    // Competing client sees held board and gets TargetBusy.
    try std.testing.expectError(error.TargetBusy, client_b.acquireLease("ek-ra8d2"));

    // After client A releases, test a race where /take returns 409 Conflict.
    try client_a.releaseLease("ek-ra8d2", lease_a.fencing_token);
    server.fault = .take_conflict;
    try std.testing.expectError(error.TargetBusy, client_b.acquireLease("ek-ra8d2"));

    // Race where /take enqueues waiter instead of granting -> cancels waiter and returns TargetBusy.
    server.fault = .enqueue_only;
    try std.testing.expectError(error.TargetBusy, client_b.acquireLease("ek-ra8d2"));
    try std.testing.expectEqual(@as(usize, 1), server.cancel_calls);

    // Once fault clears, client B acquires the next fencing generation.
    server.fault = .none;
    const lease_b = try client_b.acquireLease("ek-ra8d2");
    try std.testing.expectEqual(@as(u64, 2), lease_b.fencing_token);
    try client_b.releaseLease("ek-ra8d2", lease_b.fencing_token);
}

test "custodian adapter rejects stale or superseded fencing tokens before hardware runs" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    var client = try custodian.Client.init(alloc, io, .{ .url = try server.url(&url_buf) });
    defer client.deinit();
    client.neutral_producer = testProducer();

    var registry: model.Registry = .{ .custodian = client.custodian() };
    var prov: DummyProvider = .{};
    const gen = try registry.add(managedDescriptor("ek-ra8d2"), prov.provider());
    const sel: model.Selection = .{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
    };
    var owner: u8 = 0;
    try registry.reserve(&owner, sel);

    // Direct stale or zero token check fails before touching server or hardware.
    try std.testing.expectError(error.StaleLease, client.verifyLease("ek-ra8d2", 0));
    try std.testing.expectError(error.StaleLease, client.verifyLease("ek-ra8d2", 999));

    // Custodian supersedes the active lease generation; subsequent perform fails closed.
    server.forceSuperseded();
    try std.testing.expectError(error.StaleLease, registry.perform(&owner, sel, .registers, &.{}));
    try std.testing.expectEqual(@as(usize, 0), prov.calls);
    try std.testing.expect(registry.entries[0].?.owner == null);
    try std.testing.expect(client.activeLease("ek-ra8d2") == null);
}

test "custodian adapter releases lease on provider claim failure and RPC disconnect" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    var client = try custodian.Client.init(alloc, io, .{ .url = try server.url(&url_buf) });
    defer client.deinit();
    client.neutral_producer = testProducer();

    var registry: model.Registry = .{ .custodian = client.custodian() };
    var prov: DummyProvider = .{ .fail_claim = true };
    const gen = try registry.add(managedDescriptor("ek-ra8d2"), prov.provider());
    const sel: wire.Selection = .{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
        .disambiguation = "",
    };

    var scratch: [8192]u8 = undefined;
    var ctx: served.Context = .{ .session = undefined, .scratch = &scratch, .targets = &registry };

    // Local claim failure unwinds custodian lease immediately and surfaces busy (0x193).
    try std.testing.expectEqual(wire.codes.busy, @backingInt(rpc_targets.reserve(&ctx, sel).err));
    try std.testing.expectEqual(@as(usize, 1), server.free_calls);
    try std.testing.expect(!server.has_lease);

    // Succeed reservation over RPC, operate, then disconnect via served.forget -> releases custodian lease.
    prov.fail_claim = false;
    try std.testing.expectEqual(@as(u8, 1), rpc_targets.reserve(&ctx, sel).ok.accepted);
    try std.testing.expect(server.has_lease);
    const res = rpc_targets.perform(&ctx, wire.operation(sel, .halt));
    try std.testing.expect(res == .ok);
    served.forget(&ctx);
    try std.testing.expectEqual(@as(usize, 2), server.free_calls);
    try std.testing.expect(!server.has_lease);
}

test "custodian adapter fails closed with 0x196 when unconfigured unreachable 5xx unauthorized or malformed" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var registry: model.Registry = .{};
    var prov: DummyProvider = .{};
    const gen = try registry.add(managedDescriptor("ek-ra8d2"), prov.provider());
    const sel: wire.Selection = .{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
        .disambiguation = "",
    };
    var scratch: [8192]u8 = undefined;
    var ctx: served.Context = .{ .session = undefined, .scratch = &scratch, .targets = &registry };

    // Unconfigured custodian fails closed with 0x196.
    try std.testing.expectEqual(wire.codes.custodian, @backingInt(rpc_targets.reserve(&ctx, sel).err));

    // HTTP 500, 503, malformed JSON, zero generation, quarantined, unauthorized all fail closed with 0x196.
    var url_buf: [64]u8 = undefined;
    var client = try custodian.Client.init(alloc, io, .{ .url = try server.url(&url_buf) });
    defer client.deinit();
    registry.custodian = client.custodian();

    for ([_]mock_server.FaultMode{
        .status_500, .status_503, .malformed_json, .zero_generation, .quarantined,
    }) |fault| {
        server.fault = fault;
        server.has_lease = false;
        try std.testing.expectEqual(wire.codes.custodian, @backingInt(rpc_targets.reserve(&ctx, sel).err));
    }

    server.fault = .none;
    server.require_token = "expected-secret";
    try std.testing.expectEqual(wire.codes.custodian, @backingInt(rpc_targets.reserve(&ctx, sel).err));

    // Unreachable loopback port fails closed with 0x196.
    var dead = try custodian.Client.init(alloc, io, .{ .url = "http://127.0.0.1:1", .timeout_ms = 500 });
    defer dead.deinit();
    registry.custodian = dead.custodian();
    try std.testing.expectEqual(wire.codes.custodian, @backingInt(rpc_targets.reserve(&ctx, sel).err));
    try std.testing.expectEqual(@as(usize, 0), prov.calls);
}

test "custodian adapter invokes external neutral receipt helper executable on release" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const script = "#!/bin/sh\ncat >/dev/null\nprintf 'neutral-receipt-ok'\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "sign.sh", .data = script });
    const helper_path = try tmp.dir.realPathFileAlloc(io, "sign.sh", alloc);
    defer alloc.free(helper_path);
    {
        const file = try tmp.dir.openFile(io, "sign.sh", .{ .mode = .read_write });
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    }

    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    var client = try custodian.Client.init(alloc, io, .{
        .url = try server.url(&url_buf),
        .neutral_helper = helper_path,
    });
    defer client.deinit();

    const lease = try client.acquireLease("ek-ra8d2");
    try client.releaseLease("ek-ra8d2", lease.fencing_token);
    try std.testing.expectEqual(@as(usize, 1), server.free_calls);
    try std.testing.expect(!server.has_lease);
}

test "custodian adapter halts new work and frees lease cleanly when board enters yield_requested" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const server = try mock_server.MockServer.start(io, "ek-ra8d2");
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    var client = try custodian.Client.init(alloc, io, .{ .url = try server.url(&url_buf) });
    defer client.deinit();
    client.neutral_producer = testProducer();

    var registry: model.Registry = .{ .custodian = client.custodian() };
    var prov: DummyProvider = .{};
    const gen = try registry.add(managedDescriptor("ek-ra8d2"), prov.provider());
    const sel: model.Selection = .{
        .host_id = "star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
    };
    var owner: u8 = 0;
    try registry.reserve(&owner, sel);

    server.forceYieldRequested();
    try std.testing.expectError(error.StaleLease, registry.perform(&owner, sel, .registers, &.{}));
    try std.testing.expectEqual(@as(usize, 0), prov.calls);
    try std.testing.expectEqual(@as(usize, 1), server.challenge_calls);
    try std.testing.expectEqual(@as(usize, 1), server.free_calls);
    try std.testing.expect(!server.has_lease);
    try std.testing.expect(client.activeLease("ek-ra8d2") == null);
}
