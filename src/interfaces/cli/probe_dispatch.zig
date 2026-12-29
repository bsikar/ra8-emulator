//! Request dispatch for `probe-agent` peers: inventory snapshots, claim/release
//! lease tokens, bounded action execution, and chunked ELF flash commit.
const builtin = @import("builtin");
const std = @import("std");

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

const host = @import("ra8_host");
const probe_agent = @import("probe_agent.zig");
const ra8_host = @import("ra8_host");

const lease_token = host.probe_host.lease_token;
const model = host.targets;
const target_lease = host.target_lease;
const wire = host.probe_host.wire;

const TargetSlot = struct {
    slot: usize,
    serial: []const u8,
    sel: model.Selection,
};

pub fn execute(
    state: anytype,
    peer: anytype,
    req: wire.Request,
    snaps: *[32]wire.Snapshot,
    out: []u8,
) !wire.Reply {
    return switch (req.op) {
        .list => .{ .ok = true, .targets = listTargets(state, snaps) },
        .claim => claimTarget(state, peer, req),
        .release => releaseTarget(state, peer, req),
        .perform => performTarget(state, peer, req, out),
        .flash_begin => beginFlash(state, peer, req),
        .flash_chunk => chunkFlash(state, peer, req),
        .flash_commit => commitFlash(state, peer, req, out),
    };
}

fn beginFlash(state: anytype, peer: anytype, req: wire.Request) !wire.Reply {
    try checkActiveLease(state, peer, req);
    try peer.stage.begin(heap, req.total_len, req.sha256);
    return .{ .ok = true };
}

fn chunkFlash(state: anytype, peer: anytype, req: wire.Request) !wire.Reply {
    try checkActiveLease(state, peer, req);
    try peer.stage.chunk(req.offset, req.hex);
    return .{ .ok = true };
}

fn commitFlash(state: anytype, peer: anytype, req: wire.Request, out: []u8) !wire.Reply {
    try checkActiveLease(state, peer, req);
    const elf = try peer.stage.finish();
    defer heap.free(elf);
    const target = try findSlot(state.registry, state.host_id, req.probe_id, req.board_id);
    const json = try state.registry.flash(&peer.owner, target.sel, elf, out);
    return .{ .ok = true, .json = json };
}

fn listTargets(state: anytype, snaps: *[32]wire.Snapshot) []const wire.Snapshot {
    state.registry.refresh();
    var count: usize = 0;
    for (state.registry.entries) |slot| {
        if (count >= snaps.len) break;
        const entry = slot orelse continue;
        if (!std.mem.eql(u8, entry.target.host_id, state.host_id)) continue;
        snaps[count] = snapshot(entry.target);
        count += 1;
    }
    return snaps[0..count];
}

fn claimTarget(state: anytype, peer: anytype, req: wire.Request) !wire.Reply {
    state.registry.refresh();
    const target = try findSlot(state.registry, state.host_id, req.probe_id, req.board_id);
    var next_fence = state.lease_fences[target.slot];
    const verified = try verifyClaimLease(state, req, target.serial, &next_fence);
    try state.registry.reserve(&peer.owner, target.sel);
    if (verified) |tok| {
        state.lease_fences[target.slot] = next_fence;
        peer.lease_slot = target.slot;
        peer.lease_generation = tok.generation;
        peer.lease_expires_unix = tok.expires_unix;
        peer.lease_active = true;
    }
    state.next_token = if (state.next_token == std.math.maxInt(u64)) 1 else state.next_token + 1;
    peer.token = state.next_token;
    return .{ .ok = true, .token = peer.token };
}

fn releaseTarget(state: anytype, peer: anytype, req: wire.Request) !wire.Reply {
    if (req.token == 0 or peer.token != req.token) return error.StaleLease;
    peer.stage.drop();
    state.registry.release(&peer.owner);
    peer.token = 0;
    peer.lease_active = false;
    peer.lease_generation = 0;
    peer.lease_expires_unix = 0;
    return .{ .ok = true };
}

fn performTarget(state: anytype, peer: anytype, req: wire.Request, out: []u8) !wire.Reply {
    try checkActiveLease(state, peer, req);
    const target = try findSlot(state.registry, state.host_id, req.probe_id, req.board_id);
    const json = try state.registry.perform(&peer.owner, target.sel, req.action, out);
    return .{ .ok = true, .json = json };
}

fn verifyClaimLease(
    state: anytype,
    req: wire.Request,
    serial: []const u8,
    fence: *target_lease.Fence,
) !?lease_token.Token {
    const key = state.lease_key orelse return null;
    const raw = if (req.lease_token.len != 0)
        req.lease_token
    else
        state.default_lease_token orelse return error.MalformedLeaseToken;
    const now = state.now_unix orelse lease_token.nowUnix(state.io);
    return try lease_token.verify(raw, key, req.board_id, serial, now, fence);
}

fn checkActiveLease(state: anytype, peer: anytype, req: wire.Request) !void {
    if (req.token == 0 or peer.token != req.token) return error.StaleLease;
    if (state.lease_key == null) return;
    if (!peer.lease_active) return error.StaleLease;
    const now = state.now_unix orelse lease_token.nowUnix(state.io);
    if (peer.lease_expires_unix <= now) return error.LeaseExpired;
    if (peer.lease_generation == 0 or peer.lease_generation < state.lease_fences[peer.lease_slot].newest) {
        return error.StaleLeaseGeneration;
    }
}

fn findSlot(
    registry: *model.Registry,
    host_id: []const u8,
    probe_id: []const u8,
    board_id: []const u8,
) !TargetSlot {
    for (registry.entries, 0..) |maybe_entry, idx| {
        const entry = maybe_entry orelse continue;
        const t = entry.target;
        if (!std.mem.eql(u8, t.host_id, host_id)) continue;
        if (!std.mem.eql(u8, t.probe_id, probe_id) or !std.mem.eql(u8, t.board_id, board_id)) continue;
        const serial = if (t.probe_serial.len != 0)
            t.probe_serial
        else if (t.board_serial.len != 0)
            t.board_serial
        else
            t.probe_id;
        return .{
            .slot = idx,
            .serial = serial,
            .sel = .{
                .host_id = t.host_id,
                .probe_id = t.probe_id,
                .board_id = t.board_id,
                .generation = entry.generation,
                .disambiguation = t.disambiguation,
            },
        };
    }
    return error.StaleSelection;
}

fn snapshot(t: model.Descriptor) wire.Snapshot {
    return .{
        .probe_id = t.probe_id,
        .board_id = t.board_id,
        .probe_serial = t.probe_serial,
        .board_serial = t.board_serial,
        .vendor = t.vendor,
        .model = t.model,
        .cores = t.cores,
        .transport = t.transport,
        .connected = t.connection != .disconnected,
        .uart = t.uart,
        .disambiguation = t.disambiguation,
        .identity_verified = t.identity_verified,
        .managed = t.managed,
        .operations = t.operations,
        .capabilities = t.capabilities,
    };
}

const elf_image = ra8_host.jlink.elf_image;

const DummyFlash = struct {
    seen_len: usize = 0,
    fn perform(_: *anyopaque, _: model.Action, _: []u8) ![]const u8 {
        return "{\"ok\":true}";
    }
    fn flash(ctx: *anyopaque, elf: []const u8, out: []u8) ![]const u8 {
        const self: *DummyFlash = @ptrCast(@alignCast(ctx));
        self.seen_len = elf.len;
        return std.fmt.bufPrint(out, "{{\"flashed\":true,\"bytes\":{d}}}", .{elf.len});
    }
};

test "probe_dispatch executes chunked flash commit only for active lease owner" {
    var registry: model.Registry = .{};
    var dummy: DummyFlash = .{};
    _ = try registry.add(.{
        .host_id = "bench-a",
        .probe_id = "probe-a",
        .board_id = "board-a",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = false,
        .operations = &.{ .registers, .flash },
        .capabilities = .{ .hardware_debug = true, .flash = true },
    }, .{ .context = &dummy, .performFn = DummyFlash.perform, .flashFn = DummyFlash.flash });

    var state: probe_agent.State = .{ .io = std.testing.io, .host_id = "bench-a", .registry = &registry };
    var peer: probe_agent.Peer = .{};
    defer peer.stage.drop();
    var snaps: [32]wire.Snapshot = undefined;
    var out: [256]u8 = undefined;

    const claimed = try execute(&state, &peer, .{
        .op = .claim,
        .probe_id = "probe-a",
        .board_id = "board-a",
    }, &snaps, &out);
    const payload = "test-elf-payload";
    const sha = elf_image.sha256Hex(payload);
    const hex = std.fmt.bytesToHex(payload, .lower);

    _ = try execute(&state, &peer, .{
        .op = .flash_begin,
        .token = claimed.token,
        .total_len = payload.len,
        .sha256 = &sha,
    }, &snaps, &out);
    _ = try execute(&state, &peer, .{
        .op = .flash_chunk,
        .token = claimed.token,
        .offset = 0,
        .hex = &hex,
    }, &snaps, &out);
    const committed = try execute(&state, &peer, .{
        .op = .flash_commit,
        .probe_id = "probe-a",
        .board_id = "board-a",
        .token = claimed.token,
    }, &snaps, &out);
    try std.testing.expectEqual(@as(usize, payload.len), dummy.seen_len);
    try std.testing.expect(std.mem.indexOf(u8, committed.json, "\"flashed\":true") != null);
}
