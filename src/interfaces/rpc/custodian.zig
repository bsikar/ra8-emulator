//! Custodian RPC handlers, Pong-gated lease heartbeats, and disconnect auto-handback.
const std = @import("std");

const Ack = @import("session/rpc.zig").Ack;
const Context = @import("session/handlers.zig").Context;
const host = @import("ra8_host");
const rpc = @import("ra8_rpc_wire");
const targets_model = @import("ra8_host").targets;
const wire = @import("custodian_wire.zig");

const heartbeat_ns: i96 = 30 * std.time.ns_per_s;
const idle_grace_ns: i96 = 300 * std.time.ns_per_s;
const contended_grace_ns: i96 = 60 * std.time.ns_per_s;

pub const PendingEvent = struct {
    kind: u8 = 0,
    board_id: [128]u8 = undefined,
    board_len: usize = 0,
    json: [4096]u8 = undefined,
    json_len: usize = 0,
    active: bool = false,
};

pub const Bridge = struct {
    client: *host.custodian.Client,
    registry: ?*targets_model.Registry = null,
    io: std.Io,
    default_boards: []const u8 = "",
    active_board_buf: [128]u8 = undefined,
    active_board_len: usize = 0,
    active_token: u64 = 0,
    last_heartbeat_ns: i96 = 0,
    last_pong_ns: i96 = 0,
    disconnected_since_ns: ?i96 = null,
    contended: bool = false,
    pending: PendingEvent = .{},
    reply_buf: [65_536]u8 = undefined,

    pub fn noteControllerAlive(self: *Bridge, pong_fresh: bool) void {
        self.disconnected_since_ns = null;
        if (pong_fresh) self.last_pong_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
    }

    pub fn noteControllerDisconnected(self: *Bridge) void {
        if (self.active_board_len == 0) return;
        if (self.disconnected_since_ns == null) {
            self.disconnected_since_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        }
    }

    pub fn setActiveLease(self: *Bridge, board_id: []const u8, token: u64) void {
        const n = @min(board_id.len, self.active_board_buf.len);
        @memcpy(self.active_board_buf[0..n], board_id[0..n]);
        self.active_board_len = n;
        self.active_token = token;
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        self.last_heartbeat_ns = now;
        self.last_pong_ns = now;
        self.disconnected_since_ns = null;
    }

    pub fn clearActiveLease(self: *Bridge) void {
        self.active_board_len = 0;
        self.active_token = 0;
        self.disconnected_since_ns = null;
        self.contended = false;
    }

    pub fn queueEvent(self: *Bridge, kind: u8, board_id: []const u8, json: []const u8) void {
        const b_len = @min(board_id.len, self.pending.board_id.len);
        const j_len = @min(json.len, self.pending.json.len);
        @memcpy(self.pending.board_id[0..b_len], board_id[0..b_len]);
        @memcpy(self.pending.json[0..j_len], json[0..j_len]);
        self.pending.kind = kind;
        self.pending.board_len = b_len;
        self.pending.json_len = j_len;
        self.pending.active = true;
    }

    fn copyReply(self: *Bridge, text: []const u8) ![]const u8 {
        if (text.len > self.reply_buf.len) return error.CustodianUnavailable;
        @memcpy(self.reply_buf[0..text.len], text);
        return self.reply_buf[0..text.len];
    }
};

pub const routes = .{
    .{ @backingInt(wire.Method.overview), overview },
    .{ @backingInt(wire.Method.take), take },
    .{ @backingInt(wire.Method.extend), extend },
    .{ @backingInt(wire.Method.release), release },
    .{ @backingInt(wire.Method.cancel_wait), cancelWait },
};

pub fn overview(context: *Context, args: wire.OverviewArgs) rpc.Outcome(wire.JsonText) {
    const bridge = context.custodian orelse return refuse(wire.JsonText, error.Unavailable);
    var out: std.Io.Writer.Allocating = .init(bridge.client.allocator);
    defer out.deinit();
    writeOverviewJson(bridge, args.board_id, &out.writer) catch |err| return refuse(wire.JsonText, err);
    const stable = bridge.copyReply(out.written()) catch |err| return refuse(wire.JsonText, err);
    return .{ .ok = .{ .json = stable } };
}

pub fn take(context: *Context, args: wire.TakeArgs) rpc.Outcome(wire.JsonText) {
    const bridge = context.custodian orelse return refuse(wire.JsonText, error.Unavailable);
    const lease = host.custodian.lease_ops.takeBoardWithReason(
        bridge.client,
        args.board_id,
        args.duration_seconds,
        args.why,
        args.halt_preserved_human != 0,
    ) catch |err| return refuse(wire.JsonText, err);
    bridge.setActiveLease(args.board_id, lease.fencing_token);
    const msg = std.fmt.bufPrint(
        &bridge.reply_buf,
        "{{\"board_id\":\"{s}\",\"lease_id\":\"{s}\",\"generation\":{d},\"expires_at\":\"{s}\"}}",
        .{ lease.board_id, lease.lease_id, lease.fencing_token, lease.expires_at },
    ) catch return refuse(wire.JsonText, error.CustodianUnavailable);
    bridge.queueEvent(1, args.board_id, msg);
    return .{ .ok = .{ .json = msg } };
}

pub fn extend(context: *Context, args: wire.ExtendArgs) rpc.Outcome(wire.JsonText) {
    const bridge = context.custodian orelse return refuse(wire.JsonText, error.Unavailable);
    const raw = host.custodian.lease_ops.extendLease(bridge.client, args.board_id, args.duration_seconds) catch |err|
        return refuse(wire.JsonText, err);
    defer bridge.client.allocator.free(raw);
    const stable = bridge.copyReply(raw) catch |err| return refuse(wire.JsonText, err);
    bridge.queueEvent(2, args.board_id, stable);
    return .{ .ok = .{ .json = stable } };
}

pub fn release(context: *Context, args: wire.ReleaseArgs) rpc.Outcome(Ack) {
    const bridge = context.custodian orelse return refuse(Ack, error.Unavailable);
    bridge.client.releaseLease(args.board_id, 0) catch |err| return refuse(Ack, err);
    if (bridge.active_board_len > 0 and
        std.mem.eql(u8, bridge.active_board_buf[0..bridge.active_board_len], args.board_id))
    {
        bridge.clearActiveLease();
    }
    bridge.queueEvent(3, args.board_id, "{\"released\":true}");
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn cancelWait(context: *Context, args: wire.CancelWaitArgs) rpc.Outcome(Ack) {
    const bridge = context.custodian orelse return refuse(Ack, error.Unavailable);
    host.custodian.lease_ops.cancelWaiter(
        bridge.client.allocator,
        bridge.io,
        bridge.client.cfg,
        args.board_id,
        args.waiter_id,
        args.expected_version,
    ) catch |err| return refuse(Ack, err);
    bridge.queueEvent(4, args.board_id, "{\"wait_canceled\":true}");
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    const bridge = context.custodian orelse return;
    if (bridge.pending.active) {
        try server.emit(wire.Event, wire.event_topic, .{
            .kind = bridge.pending.kind,
            .board_id = bridge.pending.board_id[0..bridge.pending.board_len],
            .json = bridge.pending.json[0..bridge.pending.json_len],
        }, tx);
        bridge.pending.active = false;
    }
    tickLease(bridge);
}

fn tickLease(bridge: *Bridge) void {
    if (bridge.active_board_len == 0) return;
    const board_id = bridge.active_board_buf[0..bridge.active_board_len];
    const now = std.Io.Clock.awake.now(bridge.io).nanoseconds;
    if (bridge.disconnected_since_ns) |since| {
        const limit = if (bridge.contended) contended_grace_ns else idle_grace_ns;
        if (now - since >= limit) {
            bridge.client.releaseLease(board_id, bridge.active_token) catch |err| {
                std.log.warn("custodian: grace release failed: {s}", .{@errorName(err)});
            };
            bridge.clearActiveLease();
        }
        return;
    }
    if (now - bridge.last_heartbeat_ns < heartbeat_ns) return;
    if (now - bridge.last_pong_ns > heartbeat_ns * 2) return;
    bridge.last_heartbeat_ns = now;
    bridge.client.verifyLease(board_id, bridge.active_token) catch |err| {
        bridge.contended = (err == error.StaleLease);
        if (err == error.StaleLease) bridge.clearActiveLease();
    };
}

fn writeOverviewJson(bridge: *Bridge, board_filter: []const u8, writer: *std.Io.Writer) !void {
    try writer.writeAll("{\"boards\":[");
    var first = true;
    if (board_filter.len > 0) {
        try appendSnapshot(bridge, board_filter, writer, &first);
    } else if (bridge.registry) |reg| {
        for (reg.entries) |entry_opt| {
            const entry = entry_opt orelse continue;
            appendSnapshot(bridge, entry.descriptor.board_id, writer, &first) catch continue;
        }
    }
    if (first and bridge.default_boards.len > 0 and board_filter.len == 0) {
        var it = std.mem.tokenizeAny(u8, bridge.default_boards, ", ");
        while (it.next()) |board_id| {
            appendSnapshot(bridge, board_id, writer, &first) catch continue;
        }
    }
    try writer.writeAll("]}");
}

fn appendSnapshot(bridge: *Bridge, board_id: []const u8, writer: *std.Io.Writer, first: *bool) !void {
    const raw = try host.custodian.lease_ops.fetchBoardSnapshotRaw(
        bridge.client.allocator,
        bridge.io,
        bridge.client.cfg,
        board_id,
    );
    defer bridge.client.allocator.free(raw);
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try writer.writeAll(raw);
}

fn refuse(comptime T: type, err: anyerror) rpc.Outcome(T) {
    const code: u16 = switch (err) {
        error.TargetBusy => wire.codes.busy,
        error.StaleLease => wire.codes.stale,
        else => wire.codes.unavailable,
    };
    return .{ .err = @fromBackingInt(code) };
}
