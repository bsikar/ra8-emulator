//! Additional custodian lease lifecycle helpers for Phase 3 UI workflows.
const std = @import("std");

const client_mod = @import("client.zig");
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

/// Fetch raw JSON board snapshot from `GET /v1/boards/{board_id}`. Caller frees slice.
pub fn fetchBoardSnapshotRaw(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
) ![]u8 {
    if (!protocol.validBoardId(board_id)) return error.CustodianUnavailable;
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/v1/boards/{s}", .{board_id}) catch
        return error.CustodianUnavailable;
    var resp = try transport.send(allocator, io, cfg, .get, path, null);
    errdefer resp.deinit(allocator);
    if (resp.status != 200) {
        resp.deinit(allocator);
        return error.CustodianUnavailable;
    }
    return resp.body;
}

/// Acquire a lease using temporary reason/duration override on `client`.
pub fn takeBoardWithReason(
    client: *client_mod.Client,
    board_id: []const u8,
    duration_seconds: i64,
    why_text: []const u8,
    halt_preserved_human: bool,
) !client_mod.LeaseView {
    const saved_why = client.cfg.why;
    const saved_class = client.cfg.class;
    const saved_dur = client.cfg.duration_seconds;
    defer {
        client.cfg.why = saved_why;
        client.cfg.class = saved_class;
        client.cfg.duration_seconds = saved_dur;
    }
    if (why_text.len > 0) client.cfg.why = why_text;
    client.cfg.class = if (halt_preserved_human) "human_inspect" else "human";
    client.cfg.duration_seconds = if (duration_seconds > 0) duration_seconds else 1200;
    return client.acquireLease(board_id);
}

/// Extend an active lease via `POST /v1/boards/{board_id}/leases/{lease_id}/extend`.
pub fn extendLease(
    client: *client_mod.Client,
    board_id: []const u8,
    duration_seconds: i64,
) ![]u8 {
    if (!protocol.validBoardId(board_id)) return error.CustodianUnavailable;
    const view = client.activeLease(board_id) orelse return error.StaleLease;
    if (!protocol.validBoardId(view.lease_id)) return error.CustodianUnavailable;
    var path_buf: [320]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/v1/boards/{s}/leases/{s}/extend", .{
        board_id,
        view.lease_id,
    }) catch return error.CustodianUnavailable;
    const body = try protocol.encodeJsonAlloc(client.allocator, protocol.ExtendRequest{
        .expected_version = view.version,
        .generation = view.fencing_token,
        .duration_seconds = if (duration_seconds > 0) duration_seconds else 1200,
    });
    defer client.allocator.free(body);

    var resp = try transport.send(client.allocator, client.io, client.cfg, .post, path, body);
    errdefer resp.deinit(client.allocator);
    if (resp.status == 409) {
        resp.deinit(client.allocator);
        return error.TargetBusy;
    }
    if (resp.status != 200) {
        resp.deinit(client.allocator);
        return error.CustodianUnavailable;
    }
    return resp.body;
}

/// Cancel a queued waiter via `POST /v1/boards/{board_id}/waiters/{waiter_id}/cancel`.
pub fn cancelWaiter(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    waiter_id: []const u8,
    expected_version: u64,
) !void {
    if (!protocol.validBoardId(board_id) or !protocol.validBoardId(waiter_id)) return error.CustodianUnavailable;
    var path_buf: [320]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/v1/boards/{s}/waiters/{s}/cancel", .{
        board_id,
        waiter_id,
    }) catch return error.CustodianUnavailable;
    const body = try protocol.encodeJsonAlloc(allocator, protocol.VersionRequest{
        .expected_version = expected_version,
    });
    defer allocator.free(body);
    var resp = try transport.send(allocator, io, cfg, .post, path, body);
    defer resp.deinit(allocator);
    if (resp.status != 200) return error.CustodianUnavailable;
}

test "cancelWaiter rejects traversal waiter_id and board_id before issuing HTTP request" {
    const cfg: config.Config = .{ .url = "http://127.0.0.1:1" };
    try std.testing.expectError(
        error.CustodianUnavailable,
        cancelWaiter(std.testing.allocator, std.testing.io, cfg, "ek-ra8d2", "../../admin", 1),
    );
    try std.testing.expectError(
        error.CustodianUnavailable,
        cancelWaiter(std.testing.allocator, std.testing.io, cfg, "..", "waiter-1", 1),
    );
}
