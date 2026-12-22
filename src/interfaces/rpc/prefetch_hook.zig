//! Drives a served session's prefetch pool from the transport: every
//! command cancels what the pool has queued or running, and a planned seek
//! asks for the checkpoints the cursor is most likely to be moved to next,
//! the one just behind the seek's base and the one just past its target.
//! The base itself is not asked for: the seek restores it at once.

const std = @import("std");

const history_bridge = @import("history_bridge.zig");
const ObjectId = @import("ra8_session").history_object_id.ObjectId;
const pool_mod = @import("prefetch_pool.zig");
const prefetch = @import("ra8_session").history_prefetch;
const scrub_cache = @import("ra8_session").history_scrub_cache;
const seek_engine = @import("ra8_session").history_seek_engine;
const session_api = @import("ra8_session").api;
const transport = @import("ra8_session").transport;

pub const Hook = struct {
    pool: *pool_mod.Pool,
    session: *session_api.Session,
    bridge: ?*history_bridge.Bridge = null,

    pub fn hook(self: *Hook) transport.Hook {
        return .{
            .context = self,
            .commandFn = &onCommand,
            .plannedFn = &onPlanned,
            .warmSeekFn = &isWarmSeek,
        };
    }

    fn isWarmSeek(context: *anyopaque, plan: seek_engine.Plan, facts: seek_engine.Facts) bool {
        _ = facts;
        const self: *Hook = @ptrCast(@alignCast(context));
        switch (plan.base) {
            .window => return true,
            .current => return plan.replay_rounds <= scrub_cache.default_delta_radius,
            .checkpoint => |c| {
                if (self.pool.hasReady(.{ .bytes = c.object })) return true;
                if (self.bridge) |bridge| {
                    if (bridge.hasCachedObject(c.object) or bridge.isWarm(plan.target)) return true;
                }
                return false;
            },
        }
    }

    fn onCommand(context: *anyopaque) void {
        const self: *Hook = @ptrCast(@alignCast(context));
        self.pool.cancel(self.session);
    }

    fn onPlanned(context: *anyopaque, plan: seek_engine.Plan, facts: seek_engine.Facts) void {
        const self: *Hook = @ptrCast(@alignCast(context));
        const neighbors = findNeighbors(plan, facts.checkpoints);
        for (neighbors) |maybe| {
            const c = maybe orelse continue;
            self.enqueueIfCold(c);
        }
    }

    fn enqueueIfCold(self: *Hook, c: seek_engine.Checkpoint) void {
        const oid = ObjectId{ .bytes = c.object };
        if (self.pool.hasReady(oid)) return;
        if (self.bridge) |bridge| if (bridge.hasCachedObject(c.object)) return;
        const req: prefetch.Request = .{ .id = c.id, .object = oid };
        self.pool.request(self.session, req) catch |err| {
            std.log.debug("prefetch_hook: request skipped: {s}", .{@errorName(err)});
        };
    }
};

fn findNeighbors(plan: seek_engine.Plan, checkpoints: []const seek_engine.Checkpoint) [2]?seek_engine.Checkpoint {
    const base_r: u64 = switch (plan.base) {
        .checkpoint => |c| c.position.r,
        else => plan.target.r,
    };
    var behind: ?seek_engine.Checkpoint = null;
    var ahead: ?seek_engine.Checkpoint = null;
    for (checkpoints) |c| {
        if (c.position.branch != plan.target.branch) continue;
        if (c.position.r < base_r) behind = closerBehind(behind, c);
        if (c.position.r > plan.target.r) ahead = closerAhead(ahead, c);
    }
    return .{ behind, ahead };
}

fn closerBehind(current: ?seek_engine.Checkpoint, candidate: seek_engine.Checkpoint) seek_engine.Checkpoint {
    const held = current orelse return candidate;
    return if (candidate.position.r > held.position.r) candidate else held;
}

fn closerAhead(current: ?seek_engine.Checkpoint, candidate: seek_engine.Checkpoint) seek_engine.Checkpoint {
    const held = current orelse return candidate;
    return if (candidate.position.r < held.position.r) candidate else held;
}
