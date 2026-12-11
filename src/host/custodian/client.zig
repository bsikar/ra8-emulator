//! Concrete bench custodian adapter implementing the target reservation contract.
const std = @import("std");

const config = @import("config.zig");
const ops = @import("ops.zig");
const protocol = @import("protocol.zig");
const targets = @import("../targets.zig");
const transport = @import("transport.zig");

pub const NeutralProducer = struct {
    context: *anyopaque,
    produceFn: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror![]u8,
};

pub const LeaseView = struct {
    board_id: []const u8,
    request_id: []const u8,
    lease_id: []const u8,
    fencing_token: u64,
    version: u64,
    expires_at: []const u8,
};

const LeaseSlot = struct {
    board_id_buf: [protocol.max_board_id_len]u8 = undefined,
    board_id_len: usize = 0,
    request_id: [36]u8 = undefined,
    lease_id: [36]u8 = undefined,
    fencing_token: u64 = 0,
    version: u64 = 0,
    expires_at_buf: [64]u8 = undefined,
    expires_at_len: usize = 0,
    active: bool = false,

    fn boardId(self: *const LeaseSlot) []const u8 {
        return self.board_id_buf[0..self.board_id_len];
    }

    fn view(self: *const LeaseSlot) LeaseView {
        return .{
            .board_id = self.board_id_buf[0..self.board_id_len],
            .request_id = &self.request_id,
            .lease_id = &self.lease_id,
            .fencing_token = self.fencing_token,
            .version = self.version,
            .expires_at = self.expires_at_buf[0..self.expires_at_len],
        };
    }

    fn clear(self: *LeaseSlot) void {
        self.active = false;
        self.board_id_len = 0;
        self.fencing_token = 0;
        self.version = 0;
        self.expires_at_len = 0;
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    owned_url: []u8,
    owned_token: ?[]u8 = null,
    owned_ca: ?[]u8 = null,
    owned_cert: ?[]u8 = null,
    owned_key: ?[]u8 = null,
    owned_helper: ?[]u8 = null,
    owned_class: []u8,
    owned_why: []u8,
    neutral_producer: ?NeutralProducer = null,
    leases: [32]LeaseSlot = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, cfg: config.Config) !Client {
        try config.validate(cfg);
        const owned_url = try allocator.dupe(u8, cfg.url);
        errdefer allocator.free(owned_url);
        const owned_token = try dupeOpt(allocator, cfg.token);
        errdefer freeOpt(allocator, owned_token);
        const owned_ca = try dupeOpt(allocator, cfg.ca_file);
        errdefer freeOpt(allocator, owned_ca);
        const owned_cert = try dupeOpt(allocator, cfg.cert_file);
        errdefer freeOpt(allocator, owned_cert);
        const owned_key = try dupeOpt(allocator, cfg.key_file);
        errdefer freeOpt(allocator, owned_key);
        const owned_helper = try dupeOpt(allocator, cfg.neutral_helper);
        errdefer freeOpt(allocator, owned_helper);
        const owned_class = try allocator.dupe(u8, cfg.class);
        errdefer allocator.free(owned_class);
        const owned_why = try allocator.dupe(u8, cfg.why);
        errdefer allocator.free(owned_why);

        var owned_cfg = cfg;
        owned_cfg.url = owned_url;
        owned_cfg.token = owned_token;
        owned_cfg.ca_file = owned_ca;
        owned_cfg.cert_file = owned_cert;
        owned_cfg.key_file = owned_key;
        owned_cfg.neutral_helper = owned_helper;
        owned_cfg.class = owned_class;
        owned_cfg.why = owned_why;

        return .{
            .allocator = allocator,
            .io = io,
            .cfg = owned_cfg,
            .owned_url = owned_url,
            .owned_token = owned_token,
            .owned_ca = owned_ca,
            .owned_cert = owned_cert,
            .owned_key = owned_key,
            .owned_helper = owned_helper,
            .owned_class = owned_class,
            .owned_why = owned_why,
        };
    }

    pub fn deinit(self: *Client) void {
        for (&self.leases) |*slot| {
            if (!slot.active) continue;
            self.releaseLease(slot.boardId(), slot.fencing_token) catch |err| {
                std.log.warn("custodian: release on deinit failed for {s}: {s}", .{
                    slot.boardId(),
                    @errorName(err),
                });
            };
            slot.clear();
        }
        self.allocator.free(self.owned_url);
        freeOpt(self.allocator, self.owned_token);
        freeOpt(self.allocator, self.owned_ca);
        freeOpt(self.allocator, self.owned_cert);
        freeOpt(self.allocator, self.owned_key);
        freeOpt(self.allocator, self.owned_helper);
        self.allocator.free(self.owned_class);
        self.allocator.free(self.owned_why);
    }

    pub fn custodian(self: *Client) targets.Custodian {
        return .{
            .context = self,
            .authorizeFn = authorizeHook,
            .verifyFn = verifyHook,
            .releaseFn = releaseHook,
        };
    }

    pub fn activeLease(self: *const Client, board_id: []const u8) ?LeaseView {
        for (&self.leases) |*slot| {
            if (slot.active and std.mem.eql(u8, slot.boardId(), board_id)) {
                return slot.view();
            }
        }
        return null;
    }

    pub fn healthCheck(self: *Client) !void {
        var resp = try transport.send(self.allocator, self.io, self.cfg, .get, "/health/live", null);
        defer resp.deinit(self.allocator);
        if (resp.status != 200) return error.CustodianUnavailable;
    }

    pub fn acquireLease(self: *Client, board_id: []const u8) !LeaseView {
        if (!protocol.validBoardId(board_id)) return error.CustodianUnavailable;
        if (self.findSlot(board_id) != null) return error.TargetBusy;
        const expected_version = try ops.checkBoardReady(self.allocator, self.io, self.cfg, board_id);
        const request_id = protocol.generateUuidV7(self.io);
        const lease_id = protocol.generateUuidV7(self.io);
        const granted = try ops.submitTake(
            self.allocator,
            self.io,
            self.cfg,
            board_id,
            expected_version,
            &request_id,
            &lease_id,
        );
        const active = if (std.mem.eql(u8, granted.phase, "active"))
            granted
        else
            try ops.waitForActiveGrant(self.allocator, self.io, self.cfg, board_id, &request_id, &lease_id);
        const slot = try self.storeLease(board_id, request_id, lease_id, active);
        return slot.view();
    }

    pub fn verifyLease(self: *Client, board_id: []const u8, fencing_token: u64) !void {
        if (!protocol.validBoardId(board_id) or fencing_token == 0) return error.StaleLease;
        const slot = self.findSlot(board_id) orelse return error.StaleLease;
        if (slot.fencing_token != fencing_token) return error.StaleLease;
        try self.verifyAndHeartbeat(slot, board_id, fencing_token);
    }

    pub fn releaseLease(self: *Client, board_id: []const u8, fencing_token: u64) !void {
        const slot = self.findSlot(board_id) orelse return;
        if (fencing_token != 0 and slot.fencing_token != fencing_token) return;
        const saved = slot.*;
        slot.clear();
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            self.releaseOnce(board_id, &saved) catch |err| switch (err) {
                error.VersionConflict => continue,
                error.StaleLease => return,
                else => return err,
            };
            return;
        }
        return error.CustodianUnavailable;
    }

    fn releaseOnce(self: *Client, board_id: []const u8, saved: *const LeaseSlot) !void {
        const version = try ops.readVersionForLease(
            self.allocator,
            self.io,
            self.cfg,
            board_id,
            &saved.lease_id,
            saved.fencing_token,
            true,
        );
        const challenge_raw = try ops.requestReleaseChallenge(self.allocator, self.io, self.cfg, board_id, version);
        defer self.allocator.free(challenge_raw);
        const parsed = try protocol.parseJson(protocol.NeutralChallenge, self.allocator, challenge_raw);
        defer parsed.deinit();
        try ops.validateChallenge(parsed.value, board_id, &saved.lease_id, saved.fencing_token, version);
        const receipt = try self.produceNeutralReceipt(challenge_raw);
        defer self.allocator.free(receipt);
        try ops.submitFree(
            self.allocator,
            self.io,
            self.cfg,
            board_id,
            version,
            &saved.lease_id,
            saved.fencing_token,
            parsed.value.id,
            receipt,
        );
    }

    fn authorizeHook(ctx: *anyopaque, target: targets.Descriptor, _: u64) anyerror!u64 {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const lease = try self.acquireLease(target.board_id);
        return lease.fencing_token;
    }

    fn verifyHook(ctx: *anyopaque, target: targets.Descriptor, token: u64) anyerror!void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        try self.verifyLease(target.board_id, token);
    }

    fn releaseHook(ctx: *anyopaque, target: targets.Descriptor, token: u64) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.releaseLease(target.board_id, token) catch |err| {
            std.log.warn("custodian: release failed for {s}: {s}", .{
                target.board_id,
                @errorName(err),
            });
        };
    }

    fn verifyAndHeartbeat(
        self: *Client,
        slot: *LeaseSlot,
        board_id: []const u8,
        fencing_token: u64,
    ) !void {
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            const version = ops.readVersionForLease(
                self.allocator,
                self.io,
                self.cfg,
                board_id,
                &slot.lease_id,
                fencing_token,
                false,
            ) catch |err| {
                if (err == error.YieldRequested) return error.StaleLease;
                if (err == error.StaleLease) slot.clear();
                return err;
            };
            const outcome = try ops.sendHeartbeat(
                self.allocator,
                self.io,
                self.cfg,
                board_id,
                &slot.lease_id,
                version,
                fencing_token,
            );
            switch (outcome) {
                .ok => |new_version| {
                    slot.version = new_version;
                    return;
                },
                .stale => {
                    slot.clear();
                    return error.StaleLease;
                },
                .retry => continue,
            }
        }
        slot.clear();
        return error.StaleLease;
    }

    fn produceNeutralReceipt(self: *Client, challenge_json: []const u8) ![]u8 {
        if (self.neutral_producer) |producer| {
            return producer.produceFn(producer.context, self.allocator, challenge_json) catch
                return error.CustodianUnavailable;
        }
        const helper = self.cfg.neutral_helper orelse return error.CustodianUnavailable;
        return transport.runNeutralHelper(self.allocator, self.io, helper, challenge_json);
    }

    fn findSlot(self: *Client, board_id: []const u8) ?*LeaseSlot {
        for (&self.leases) |*slot| {
            if (slot.active and std.mem.eql(u8, slot.boardId(), board_id)) return slot;
        }
        return null;
    }

    fn storeLease(
        self: *Client,
        board_id: []const u8,
        request_id: [36]u8,
        lease_id: [36]u8,
        grant: ops.GrantInfo,
    ) !*LeaseSlot {
        for (&self.leases) |*slot| {
            if (slot.active) continue;
            @memcpy(slot.board_id_buf[0..board_id.len], board_id);
            slot.board_id_len = board_id.len;
            slot.request_id = request_id;
            slot.lease_id = lease_id;
            slot.fencing_token = grant.generation;
            slot.version = grant.version;
            @memcpy(slot.expires_at_buf[0..grant.expires_at_len], grant.expires_at_buf[0..grant.expires_at_len]);
            slot.expires_at_len = grant.expires_at_len;
            slot.active = true;
            return slot;
        }
        return error.CustodianUnavailable;
    }
};

fn dupeOpt(allocator: std.mem.Allocator, value: ?[]const u8) !?[]u8 {
    const slice = value orelse return null;
    return try allocator.dupe(u8, slice);
}

fn freeOpt(allocator: std.mem.Allocator, value: ?[]u8) void {
    if (value) |slice| allocator.free(slice);
}
