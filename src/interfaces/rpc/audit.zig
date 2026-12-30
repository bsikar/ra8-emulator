//! Per-principal quota enforcement and non-blocking SHA-256 hash-chained JSONL
//! audit logging (`--audit-log`, `--audit-strict`, RFC 0001 section 6.4, RA8EMU-1504).
const std = @import("std");

const caps = @import("session/capabilities.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const genesis_hash: [64]u8 = @splat('0');
pub const ring_capacity: usize = 256;
pub const max_line_bytes: usize = 512;

pub const QuotaError = error{
    RateLimitExceeded,
    MemoryQuotaExceeded,
    UnboundedRunRejected,
    DisasmLimitExceeded,
    StackLimitExceeded,
};

/// Sliding-window & token-bucket per-principal quota tracker.
pub const QuotaTracker = struct {
    tokens: f64 = 120.0,
    last_refill_ns: u64 = 0,
    read_window_start_ns: u64 = 0,
    read_window_bytes: u64 = 0,

    pub fn consumeRequest(self: *QuotaTracker, quotas: caps.Quotas, now_ns: u64) QuotaError!void {
        const burst: f64 = @floatFromInt(quotas.burst_req);
        if (self.last_refill_ns == 0) {
            self.tokens = burst;
            self.last_refill_ns = now_ns;
        } else if (now_ns > self.last_refill_ns) {
            const dt_s = @as(f64, @floatFromInt(now_ns - self.last_refill_ns)) / @as(f64, std.time.ns_per_s);
            self.tokens = @min(burst, self.tokens + dt_s * @as(f64, @floatFromInt(quotas.max_req_per_sec)));
            self.last_refill_ns = now_ns;
        }
        if (self.tokens < 1.0) return error.RateLimitExceeded;
        self.tokens -= 1.0;
    }

    pub fn checkMemoryRead(self: *QuotaTracker, quotas: caps.Quotas, length: u32, now_ns: u64) QuotaError!void {
        if (length > quotas.max_read_memory_bytes) return error.MemoryQuotaExceeded;
        if (self.read_window_start_ns == 0 or now_ns < self.read_window_start_ns or
            now_ns - self.read_window_start_ns >= std.time.ns_per_s)
        {
            self.read_window_start_ns = now_ns;
            self.read_window_bytes = 0;
        }
        if (self.read_window_bytes + length > quotas.max_read_bytes_per_sec) {
            return error.MemoryQuotaExceeded;
        }
        self.read_window_bytes += length;
    }

    pub fn checkRunBudget(principal: caps.Principal, budget: u64) QuotaError!void {
        if (principal.is_mcp or principal.kind.isMcp()) {
            if (budget == 0 or budget > principal.quotas.default_run_budget) {
                return error.UnboundedRunRejected;
            }
        }
    }

    pub fn checkAdvanceBudget(principal: caps.Principal, ns: u64) QuotaError!void {
        if (principal.is_mcp or principal.kind.isMcp()) {
            if (ns == 0 or ns > principal.quotas.max_advance_ns) {
                return error.UnboundedRunRejected;
            }
        }
    }

    pub fn checkDisasmCount(quotas: caps.Quotas, count: u32) QuotaError!void {
        if (count > quotas.max_disasm_insns) return error.DisasmLimitExceeded;
    }

    pub fn checkStackDepth(quotas: caps.Quotas, depth: u32) QuotaError!void {
        if (depth > quotas.max_stack_frames) return error.StackLimitExceeded;
    }
};

pub const EventKind = enum {
    auth_ok,
    auth_fail,
    rpc_ok,
    rpc_denied,
    lease_acquire,
    lease_release,
    lease_preempt,
    quota_exceeded,
};

pub const RecordInput = struct {
    ts_ns: u64,
    principal: []const u8,
    kind: caps.PrincipalKind,
    event: EventKind,
    method: u16,
    outcome: []const u8,
    /// Raw argument bytes hashed with SHA-256 before logging (never logged verbatim).
    args_bytes: []const u8 = &.{},
};

pub const Entry = struct {
    line: [max_line_bytes]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Entry) []const u8 {
        return self.line[0..self.len];
    }
};

pub const AuditError = error{
    AuditSinkFailed,
    AuditOverflow,
    InvalidChain,
};

pub const Sink = struct {
    context: *anyopaque,
    writeFn: *const fn (*anyopaque, []const u8) anyerror!void,
};

/// Non-blocking ring-buffered JSONL audit log with SHA-256 hash chaining.
pub const Log = struct {
    seq: u64 = 0,
    prev_hash: [64]u8 = genesis_hash,
    ring: [ring_capacity]Entry = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    dropped: u64 = 0,
    strict: bool = false,
    sink: ?Sink = null,

    pub fn record(self: *Log, input: RecordInput) AuditError!void {
        var args_digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(input.args_bytes, &args_digest, .{});
        const args_hex = std.fmt.bytesToHex(args_digest, .lower);

        const next_seq = self.seq + 1;
        var core_buf: [320]u8 = undefined;
        const core = std.fmt.bufPrint(
            &core_buf,
            "{{\"seq\":{d},\"ts_ns\":{d},\"principal\":\"{s}\",\"kind\":\"{s}\"," ++
                "\"event\":\"{s}\",\"method\":{d},\"outcome\":\"{s}\",\"args_sha256\":\"{s}\",\"prev_hash\":\"{s}\"",
            .{
                next_seq,
                input.ts_ns,
                sanitizeField(input.principal),
                @tagName(input.kind),
                @tagName(input.event),
                input.method,
                sanitizeField(input.outcome),
                &args_hex,
                &self.prev_hash,
            },
        ) catch return error.AuditOverflow;

        const entry_hash = computeEntryHash(core);
        var line_buf: [max_line_bytes]u8 = undefined;
        const line = std.fmt.bufPrint(
            &line_buf,
            "{s},\"entry_hash\":\"{s}\"}}\n",
            .{ core, &entry_hash },
        ) catch return error.AuditOverflow;

        if (self.sink) |sink| {
            sink.writeFn(sink.context, line) catch {
                self.dropped += 1;
                if (self.strict) return error.AuditSinkFailed;
            };
        }
        self.pushRing(line);
        self.seq = next_seq;
        self.prev_hash = entry_hash;
    }

    fn pushRing(self: *Log, line: []const u8) void {
        const slot = if (self.count == ring_capacity) blk: {
            const idx = self.head;
            self.head = (self.head + 1) % ring_capacity;
            break :blk idx;
        } else blk: {
            const idx = (self.head + self.count) % ring_capacity;
            self.count += 1;
            break :blk idx;
        };
        @memcpy(self.ring[slot].line[0..line.len], line);
        self.ring[slot].len = line.len;
    }

    /// Write all buffered JSONL records into `out` and return the slice.
    pub fn snapshotJsonl(self: *const Log, out: []u8) ![]const u8 {
        var pos: usize = 0;
        for (0..self.count) |i| {
            const entry = &self.ring[(self.head + i) % ring_capacity];
            if (pos + entry.len > out.len) return error.BufferTooSmall;
            @memcpy(out[pos..][0..entry.len], entry.slice());
            pos += entry.len;
        }
        return out[0..pos];
    }
};

fn computeEntryHash(core_prefix: []const u8) [64]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(core_prefix, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn sanitizeField(val: []const u8) []const u8 {
    const capped = val[0..@min(val.len, 48)];
    for (capped) |c| {
        if (c == '"' or c == '\\' or c < 0x20) return "sanitized";
    }
    return capped;
}

/// Verify SHA-256 hash chain continuity across every JSONL line in `jsonl`.
pub fn verifyChain(jsonl: []const u8) AuditError!usize {
    var expected_prev: [64]u8 = genesis_hash;
    var verified: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, jsonl, '\n');
    while (lines.next()) |line| {
        const prev_marker = "\"prev_hash\":\"";
        const hash_marker = ",\"entry_hash\":\"";
        const prev_pos = std.mem.indexOf(u8, line, prev_marker) orelse return error.InvalidChain;
        const hash_pos = std.mem.indexOf(u8, line, hash_marker) orelse return error.InvalidChain;
        if (prev_pos + prev_marker.len + 64 > hash_pos) return error.InvalidChain;
        const got_prev = line[prev_pos + prev_marker.len ..][0..64];
        if (!std.mem.eql(u8, got_prev, &expected_prev)) return error.InvalidChain;

        const hash_start = hash_pos + hash_marker.len;
        if (hash_start + 64 > line.len) return error.InvalidChain;
        const got_hash = line[hash_start..][0..64];
        const recomputed = computeEntryHash(line[0..hash_pos]);
        if (!std.mem.eql(u8, got_hash, &recomputed)) return error.InvalidChain;

        @memcpy(&expected_prev, got_hash);
        verified += 1;
    }
    return verified;
}

test "QuotaTracker enforces 60 req/s burst 120, finite AI budget, 64 KiB + 4 MiB/s memory, 256 disasm, 64 stack" {
    var qt: QuotaTracker = .{};
    const quotas: caps.Quotas = .{};
    const t0: u64 = 1_000_000_000;

    for (0..120) |_| {
        try qt.consumeRequest(quotas, t0);
    }
    try std.testing.expectError(error.RateLimitExceeded, qt.consumeRequest(quotas, t0));
    try qt.consumeRequest(quotas, t0 + std.time.ns_per_s);

    const ai: caps.Principal = .{ .id = "ai", .kind = .mcp_live_debugger, .is_mcp = true };
    try std.testing.expectError(error.UnboundedRunRejected, QuotaTracker.checkRunBudget(ai, 0));
    try std.testing.expectError(error.UnboundedRunRejected, QuotaTracker.checkRunBudget(ai, 10_000_001));
    try QuotaTracker.checkRunBudget(ai, 1_000_000);
    try std.testing.expectError(error.UnboundedRunRejected, QuotaTracker.checkAdvanceBudget(ai, 0));
    try std.testing.expectError(error.UnboundedRunRejected, QuotaTracker.checkAdvanceBudget(ai, 100_000_001));
    try QuotaTracker.checkAdvanceBudget(ai, 10_000_000);

    try std.testing.expectError(error.MemoryQuotaExceeded, qt.checkMemoryRead(quotas, 64 * 1024 + 1, t0));
    for (0..64) |_| {
        try qt.checkMemoryRead(quotas, 64 * 1024, t0);
    }
    try std.testing.expectError(error.MemoryQuotaExceeded, qt.checkMemoryRead(quotas, 1, t0));

    try std.testing.expectError(error.DisasmLimitExceeded, QuotaTracker.checkDisasmCount(quotas, 257));
    try QuotaTracker.checkDisasmCount(quotas, 256);
    try std.testing.expectError(error.StackLimitExceeded, QuotaTracker.checkStackDepth(quotas, 65));
    try QuotaTracker.checkStackDepth(quotas, 64);
}

test "AuditLog produces tamper-evident SHA-256 hash chain with zero raw secret leakage" {
    var log: Log = .{};
    try log.record(.{
        .ts_ns = 100,
        .principal = "mcp-1",
        .kind = .mcp_analyst,
        .event = .auth_fail,
        .method = 0,
        .outcome = "unauthorized",
        .args_bytes = "Bearer top-secret-token-never-logged",
    });
    try log.record(.{
        .ts_ns = 200,
        .principal = "mcp-1",
        .kind = .mcp_analyst,
        .event = .rpc_denied,
        .method = 0x01B0,
        .outcome = "forbidden",
        .args_bytes = "shell_open",
    });
    try log.record(.{
        .ts_ns = 300,
        .principal = "human-1",
        .kind = .human_workbench,
        .event = .lease_preempt,
        .method = 0x0108,
        .outcome = "ok",
        .args_bytes = "write_memory",
    });

    var buf: [4096]u8 = undefined;
    const jsonl = try log.snapshotJsonl(&buf);
    try std.testing.expect(std.mem.indexOf(u8, jsonl, "top-secret-token") == null);
    try std.testing.expectEqual(@as(usize, 3), try verifyChain(jsonl));

    // Tampering a single byte breaks the SHA-256 chain.
    var tampered: [4096]u8 = undefined;
    @memcpy(tampered[0..jsonl.len], jsonl);
    const pos = std.mem.indexOf(u8, tampered[0..jsonl.len], "forbidden").?;
    tampered[pos] = 'X';
    try std.testing.expectError(error.InvalidChain, verifyChain(tampered[0..jsonl.len]));
}

test "AuditLog strict mode fails closed when sink write fails" {
    const BadSink = struct {
        fn write(_: *anyopaque, _: []const u8) anyerror!void {
            return error.DiskFull;
        }
    };
    var dummy: u8 = 0;
    var log: Log = .{
        .strict = true,
        .sink = .{ .context = &dummy, .writeFn = BadSink.write },
    };
    try std.testing.expectError(
        error.AuditSinkFailed,
        log.record(.{
            .ts_ns = 1,
            .principal = "ai",
            .kind = .mcp_analyst,
            .event = .rpc_ok,
            .method = 0x0105,
            .outcome = "ok",
        }),
    );
}
