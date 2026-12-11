//! Loopback HTTP/1.1 test double speaking the exact bench custodian wire protocol.
const std = @import("std");

const ra8 = @import("ra8");

const protocol = ra8.host.custodian.protocol;
const sock_ready = ra8.host.sock.ready;

pub const FaultMode = enum {
    none,
    status_500,
    status_503,
    malformed_json,
    zero_generation,
    quarantined,
    take_conflict,
    enqueue_only,
};

pub const MockServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,

    board_id: []const u8 = "ek-ra8d2",
    phase_buf: [32]u8 = undefined,
    phase_len: usize = 0,
    generation: u64 = 0,
    version: u64 = 1,
    has_lease: bool = false,
    lease_id: [36]u8 = @splat('0'),
    waiter_id: [36]u8 = @splat('0'),
    holder: []const u8 = "operator-a",
    expires_at: []const u8 = "2030-01-01T00:00:00Z",

    challenge_id: [36]u8 = @splat('0'),
    challenge_active: bool = false,

    require_token: ?[]const u8 = null,
    pending_polls: usize = 0,
    fault: FaultMode = .none,

    take_calls: usize = 0,
    heartbeat_calls: usize = 0,
    challenge_calls: usize = 0,
    free_calls: usize = 0,
    cancel_calls: usize = 0,
    last_receipt_len: usize = 0,

    pub fn start(io: std.Io, board_id: []const u8) !*MockServer {
        const self = try std.testing.allocator.create(MockServer);
        errdefer std.testing.allocator.destroy(self);
        const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        const server = try addr.listen(io, .{ .reuse_address = true });
        self.* = .{
            .io = io,
            .server = server,
            .port = server.socket.address.getPort(),
            .board_id = board_id,
        };
        self.setPhase("ready");
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn stop(self: *MockServer) void {
        self.stopping.store(true, .release);
        if (self.thread) |t| t.join();
        self.server.deinit(self.io);
        std.testing.allocator.destroy(self);
    }

    pub fn url(self: *const MockServer, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.port});
    }

    pub fn forceSuperseded(self: *MockServer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.generation += 1;
        self.version += 1;
        self.lease_id = protocol.generateUuidV7(self.io);
        self.waiter_id = protocol.generateUuidV7(self.io);
        self.has_lease = true;
        self.setPhase("active");
    }

    pub fn forceYieldRequested(self: *MockServer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.version += 1;
        self.setPhase("yield_requested");
    }

    fn setPhase(self: *MockServer, name: []const u8) void {
        @memcpy(self.phase_buf[0..name.len], name);
        self.phase_len = name.len;
    }

    fn phase(self: *const MockServer) []const u8 {
        return self.phase_buf[0..self.phase_len];
    }

    fn serveLoop(self: *MockServer) void {
        while (!self.stopping.load(.acquire)) {
            const ready = sock_ready.wait(self.io, self.server.socket.handle, 20) catch continue;
            if (!ready.any()) continue;
            var stream = self.server.accept(self.io) catch continue;
            defer stream.close(self.io);
            self.handleConnection(&stream);
        }
    }

    fn handleConnection(self: *MockServer, stream: *std.Io.net.Stream) void {
        var in_buf: [16384]u8 = undefined;
        var out_buf: [16384]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = http_server.receiveHead() catch return;

        var target_copy: [512]u8 = undefined;
        if (req.head.target.len > target_copy.len) return;
        @memcpy(target_copy[0..req.head.target.len], req.head.target);
        const target = target_copy[0..req.head.target.len];
        const method = req.head.method;
        const auth_ok = self.checkAuth(&req);

        var body_buf: [16384]u8 = undefined;
        const body = readBody(&req, &body_buf);

        if (!auth_ok) {
            replyJson(&req, .unauthorized, "{\"code\":\"denied\",\"detail\":\"unauthorized\"}");
            return;
        }
        self.dispatch(&req, method, target, body);
    }

    fn checkAuth(self: *MockServer, req: *const std.http.Server.Request) bool {
        const expected = self.require_token orelse return true;
        var expected_buf: [256]u8 = undefined;
        const want = std.fmt.bufPrint(&expected_buf, "Bearer {s}", .{expected}) catch return false;
        var it = req.iterateHeaders();
        while (it.next()) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) {
                return std.mem.eql(u8, hdr.value, want);
            }
        }
        return false;
    }

    fn dispatch(
        self: *MockServer,
        req: *std.http.Server.Request,
        method: std.http.Method,
        target: []const u8,
        body: []const u8,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (std.mem.eql(u8, target, "/health/live")) {
            replyJson(req, .ok, "{\"status\":\"alive\"}");
            return;
        }
        if (self.handleFault(req)) return;

        var prefix_buf: [160]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "/v1/boards/{s}", .{self.board_id}) catch return;
        if (!std.mem.startsWith(u8, target, prefix)) {
            replyJson(req, .not_found, "{\"code\":\"denied\",\"detail\":\"board not found\"}");
            return;
        }
        const suffix = target[prefix.len..];
        if (method == .GET and suffix.len == 0) {
            self.handleStatus(req);
        } else if (method == .POST and std.mem.eql(u8, suffix, "/take")) {
            self.handleTake(req, body);
        } else if (method == .POST and std.mem.endsWith(u8, suffix, "/cancel")) {
            self.cancel_calls += 1;
            self.version += 1;
            self.respondCommand(req);
        } else if (method == .POST and std.mem.endsWith(u8, suffix, "/heartbeat")) {
            self.handleHeartbeat(req, body);
        } else if (method == .POST and std.mem.eql(u8, suffix, "/neutral-challenge")) {
            self.handleChallenge(req);
        } else if (method == .POST and std.mem.endsWith(u8, suffix, "/free")) {
            self.handleFree(req, body);
        } else {
            replyJson(req, .not_found, "{\"code\":\"not_found\",\"detail\":\"unknown route\"}");
        }
    }

    fn handleFault(self: *MockServer, req: *std.http.Server.Request) bool {
        switch (self.fault) {
            .status_500 => {
                replyJson(req, .internal_server_error, "{\"code\":\"unavailable\",\"detail\":\"boom\"}");
                return true;
            },
            .status_503 => {
                replyJson(req, .service_unavailable, "{\"code\":\"unavailable\",\"detail\":\"down\"}");
                return true;
            },
            .malformed_json => {
                replyJson(req, .ok, "{not-valid-json");
                return true;
            },
            else => return false,
        }
    }

    fn handleStatus(self: *MockServer, req: *std.http.Server.Request) void {
        if (self.fault == .quarantined) {
            self.setPhase("quarantined");
        } else if (std.mem.eql(u8, self.phase(), "grant_pending")) {
            if (self.pending_polls > 0) {
                self.pending_polls -= 1;
            }
            if (self.pending_polls == 0) {
                self.setPhase("active");
                self.version += 1;
            }
        }
        var buf: [2048]u8 = undefined;
        const json = self.formatSnapshot(&buf) catch return;
        replyJson(req, .ok, json);
    }

    fn handleTake(self: *MockServer, req: *std.http.Server.Request, body: []const u8) void {
        self.take_calls += 1;
        if (self.fault == .take_conflict) {
            replyJson(req, .conflict, "{\"code\":\"conflict\",\"detail\":\"version conflict\"}");
            return;
        }
        const parsed = protocol.parseJson(protocol.TakeRequest, std.testing.allocator, body) catch {
            replyJson(req, .bad_request, "{\"code\":\"invalid_argument\",\"detail\":\"bad take\"}");
            return;
        };
        defer parsed.deinit();
        const tr = parsed.value;
        if (!protocol.validUuidV7(tr.request_id) or !protocol.validUuidV7(tr.lease_id)) {
            replyJson(req, .bad_request, "{\"code\":\"invalid_argument\",\"detail\":\"bad uuid\"}");
            return;
        }
        if (self.fault == .enqueue_only or self.has_lease) {
            var buf: [2048]u8 = undefined;
            const json = std.fmt.bufPrint(
                &buf,
                "{{\"snapshot\":{{\"BoardID\":\"{s}\",\"Phase\":\"active\",\"Generation\":{d}," ++
                    "\"AgentHighWater\":{d},\"Version\":{d},\"Lease\":{{\"ID\":\"{s}\"," ++
                    "\"WaiterID\":\"{s}\",\"Holder\":\"other\",\"Generation\":{d}," ++
                    "\"ExpiresAt\":\"{s}\"}},\"Queue\":[{{\"ID\":\"{s}\",\"LeaseID\":\"{s}\"," ++
                    "\"Holder\":\"{s}\"}}]}},\"events\":[]}}",
                .{
                    self.board_id,  self.generation, self.generation, self.version,
                    &self.lease_id, &self.waiter_id, self.generation, self.expires_at,
                    tr.request_id,  tr.lease_id,     self.holder,
                },
            ) catch return;
            replyJson(req, .ok, json);
            return;
        }
        self.version += 1;
        self.generation = if (self.fault == .zero_generation) 0 else self.generation + 1;
        @memcpy(&self.lease_id, tr.lease_id[0..36]);
        @memcpy(&self.waiter_id, tr.request_id[0..36]);
        self.has_lease = true;
        self.setPhase(if (self.pending_polls > 0) "grant_pending" else "active");
        self.respondCommand(req);
    }

    fn handleHeartbeat(self: *MockServer, req: *std.http.Server.Request, body: []const u8) void {
        self.heartbeat_calls += 1;
        const parsed = protocol.parseJson(protocol.HeartbeatRequest, std.testing.allocator, body) catch {
            replyJson(req, .bad_request, "{\"code\":\"invalid_argument\",\"detail\":\"bad beat\"}");
            return;
        };
        defer parsed.deinit();
        if (!self.has_lease or parsed.value.generation != self.generation) {
            replyJson(req, .conflict, "{\"code\":\"stale_generation\",\"detail\":\"stale\"}");
            return;
        }
        self.version += 1;
        var snap_buf: [1024]u8 = undefined;
        const snap = self.formatSnapshot(&snap_buf) catch return;
        var out_buf: [2048]u8 = undefined;
        const json = std.fmt.bufPrint(
            &out_buf,
            "{{\"snapshot\":{s},\"events\":[],\"liveness\":{{\"held\":true,\"lease_id\":\"{s}\"}}}}",
            .{ snap, &self.lease_id },
        ) catch return;
        replyJson(req, .ok, json);
    }

    fn handleChallenge(self: *MockServer, req: *std.http.Server.Request) void {
        self.challenge_calls += 1;
        if (!self.has_lease) {
            replyJson(req, .conflict, "{\"code\":\"conflict\",\"detail\":\"no active lease\"}");
            return;
        }
        self.challenge_id = protocol.generateUuidV7(self.io);
        self.challenge_active = true;
        var buf: [1024]u8 = undefined;
        const json = std.fmt.bufPrint(
            &buf,
            "{{\"id\":\"{s}\",\"nonce\":\"deadbeef\",\"board_id\":\"{s}\",\"purpose\":\"release\"," ++
                "\"lease_id\":\"{s}\",\"generation\":{d},\"snapshot_version\":{d}," ++
                "\"agent_high_water\":{d},\"fixture_revision\":\"rev-1\",\"profile_sha256\":\"aa\"," ++
                "\"restore_policy\":\"neutral\",\"issued_at\":\"2026-01-01T00:00:00Z\"," ++
                "\"expires_at\":\"2030-01-01T00:00:00Z\"}}",
            .{
                &self.challenge_id, self.board_id, &self.lease_id,
                self.generation,    self.version,  self.generation,
            },
        ) catch return;
        replyJson(req, .created, json);
    }

    fn handleFree(self: *MockServer, req: *std.http.Server.Request, body: []const u8) void {
        self.free_calls += 1;
        const parsed = protocol.parseJson(protocol.FreeRequest, std.testing.allocator, body) catch {
            replyJson(req, .bad_request, "{\"code\":\"invalid_argument\",\"detail\":\"bad free\"}");
            return;
        };
        defer parsed.deinit();
        const fr = parsed.value;
        if (!self.has_lease or !self.challenge_active or fr.generation != self.generation or
            !std.mem.eql(u8, fr.challenge_id, &self.challenge_id) or fr.receipt.len == 0)
        {
            replyJson(req, .conflict, "{\"code\":\"stale_generation\",\"detail\":\"invalid free\"}");
            return;
        }
        self.last_receipt_len = fr.receipt.len;
        self.has_lease = false;
        self.challenge_active = false;
        self.setPhase("ready");
        self.version += 1;
        self.respondCommand(req);
    }

    fn respondCommand(self: *const MockServer, req: *std.http.Server.Request) void {
        var snap_buf: [1024]u8 = undefined;
        const snap = self.formatSnapshot(&snap_buf) catch return;
        var out_buf: [2048]u8 = undefined;
        const json = std.fmt.bufPrint(&out_buf, "{{\"snapshot\":{s},\"events\":[]}}", .{snap}) catch return;
        replyJson(req, .ok, json);
    }

    fn formatSnapshot(self: *const MockServer, buf: []u8) ![]const u8 {
        if (!self.has_lease) {
            return std.fmt.bufPrint(
                buf,
                "{{\"BoardID\":\"{s}\",\"Phase\":\"{s}\",\"Generation\":{d}," ++
                    "\"AgentHighWater\":{d},\"Version\":{d},\"Lease\":null,\"Queue\":[]}}",
                .{ self.board_id, self.phase(), self.generation, self.generation, self.version },
            );
        }
        return std.fmt.bufPrint(
            buf,
            "{{\"BoardID\":\"{s}\",\"Phase\":\"{s}\",\"Generation\":{d}," ++
                "\"AgentHighWater\":{d},\"Version\":{d},\"Lease\":{{\"ID\":\"{s}\"," ++
                "\"WaiterID\":\"{s}\",\"Holder\":\"{s}\",\"Generation\":{d}," ++
                "\"ExpiresAt\":\"{s}\"}},\"Queue\":[]}}",
            .{
                self.board_id,   self.phase(),    self.generation, self.generation,
                self.version,    &self.lease_id,  &self.waiter_id, self.holder,
                self.generation, self.expires_at,
            },
        );
    }
};

fn readBody(req: *std.http.Server.Request, out: []u8) []const u8 {
    if (!req.head.method.requestHasBody()) return out[0..0];
    var transfer: [2048]u8 = undefined;
    const reader = req.readerExpectNone(&transfer);
    var used: usize = 0;
    while (used < out.len) {
        const n = reader.readSliceShort(out[used..]) catch break;
        if (n == 0) break;
        used += n;
    }
    return out[0..used];
}

fn replyJson(req: *std.http.Server.Request, status: std.http.Status, json: []const u8) void {
    req.respond(json, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
    }) catch {};
}
