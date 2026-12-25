//! Bounded SSE replay ring, `Mcp-Session-Id` table, keepalive cadence tracker,
//! and HTTP/1.1 response writers for Streamable HTTP MCP (RA8EMU-1509).
const std = @import("std");

pub const keepalive_frame: []const u8 = ": keepalive\n\n";
pub const default_keepalive_ms: u64 = 20_000;
pub const min_keepalive_ms: u64 = 20_000;
pub const max_keepalive_ms: u64 = 25_000;

pub const max_replay_events: usize = 128;
pub const max_event_type_len: usize = 64;
pub const max_event_payload: usize = 4_096;
pub const max_sessions: usize = 32;
pub const session_id_hex_len: usize = 32;

pub const StreamError = error{
    SessionLimitReached,
    InvalidEventType,
    EventPayloadTooLarge,
};

/// Bounded ring buffer retaining recent SSE events for `Last-Event-ID` replay.
pub const EventRing = struct {
    slots: [max_replay_events]Slot = @splat(.{}),
    next_id: u64 = 1,
    oldest_id: u64 = 0,
    count: usize = 0,
    dropped: u64 = 0,

    const Slot = struct {
        id: u64 = 0,
        event_type: [max_event_type_len]u8 = undefined,
        event_type_len: usize = 0,
        payload: [max_event_payload]u8 = undefined,
        payload_len: usize = 0,
    };

    pub const ReplayResult = struct {
        replayed: usize = 0,
        gap_detected: bool = false,
    };

    pub fn push(self: *EventRing, event_type: []const u8, payload: []const u8) StreamError!u64 {
        if (!isCleanHeaderValue(event_type) or event_type.len > max_event_type_len) {
            return StreamError.InvalidEventType;
        }
        if (payload.len > max_event_payload) return StreamError.EventPayloadTooLarge;

        const id = self.next_id;
        self.next_id += 1;
        const idx: usize = @intCast((id - 1) % max_replay_events);
        const slot = &self.slots[idx];
        slot.id = id;
        @memcpy(slot.event_type[0..event_type.len], event_type);
        slot.event_type_len = event_type.len;
        @memcpy(slot.payload[0..payload.len], payload);
        slot.payload_len = payload.len;

        if (self.count < max_replay_events) {
            if (self.count == 0) self.oldest_id = id;
            self.count += 1;
        } else {
            self.dropped += 1;
            self.oldest_id = id - max_replay_events + 1;
        }
        return id;
    }

    pub fn replayAfter(self: *const EventRing, last_event_id: u64, writer: anytype) !ReplayResult {
        if (self.count == 0) return .{};
        const gap = last_event_id > 0 and last_event_id + 1 < self.oldest_id;
        const first_id = @max(self.oldest_id, last_event_id + 1);
        var result: ReplayResult = .{ .gap_detected = gap };
        var id = first_id;
        while (id < self.next_id) : (id += 1) {
            const idx: usize = @intCast((id - 1) % max_replay_events);
            const slot = &self.slots[idx];
            if (slot.id != id) continue;
            try writeSseEvent(
                writer,
                slot.id,
                slot.event_type[0..slot.event_type_len],
                slot.payload[0..slot.payload_len],
            );
            result.replayed += 1;
        }
        return result;
    }
};

/// Bounded `Mcp-Session-Id` table with explicit creation and `DELETE` revocation.
pub const SessionStore = struct {
    entries: [max_sessions]Entry = @splat(.{}),

    const Entry = struct {
        active: bool = false,
        id: [session_id_hex_len]u8 = undefined,
        created_ms: u64 = 0,
        last_seen_ms: u64 = 0,
    };

    pub fn create(self: *SessionStore, entropy: [16]u8, now_ms: u64) StreamError![]const u8 {
        for (&self.entries) |*entry| {
            if (entry.active) continue;
            entry.id = std.fmt.bytesToHex(entropy, .lower);
            entry.active = true;
            entry.created_ms = now_ms;
            entry.last_seen_ms = now_ms;
            return entry.id[0..];
        }
        return StreamError.SessionLimitReached;
    }

    pub fn touch(self: *SessionStore, session_id: []const u8, now_ms: u64) bool {
        for (&self.entries) |*entry| {
            if (entry.active and std.mem.eql(u8, &entry.id, session_id)) {
                entry.last_seen_ms = now_ms;
                return true;
            }
        }
        return false;
    }

    pub fn terminate(self: *SessionStore, session_id: []const u8) bool {
        for (&self.entries) |*entry| {
            if (entry.active and std.mem.eql(u8, &entry.id, session_id)) {
                entry.active = false;
                return true;
            }
        }
        return false;
    }

    pub fn activeCount(self: *const SessionStore) usize {
        var n: usize = 0;
        for (self.entries) |entry| {
            if (entry.active) n += 1;
        }
        return n;
    }
};

/// Per-connection SSE keepalive cadence tracker (20-25s pings for Cloudflare).
pub const SseStream = struct {
    keepalive_ms: u64 = default_keepalive_ms,
    last_tx_ms: u64 = 0,
    keepalives_sent: u64 = 0,

    pub fn initMs(keepalive_ms: u64, now_ms: u64) SseStream {
        return .{ .keepalive_ms = keepalive_ms, .last_tx_ms = now_ms };
    }

    pub fn keepaliveDue(self: *const SseStream, now_ms: u64) bool {
        return now_ms -| self.last_tx_ms >= self.keepalive_ms;
    }

    pub fn writeKeepaliveIfDue(self: *SseStream, now_ms: u64, writer: anytype) !bool {
        if (!self.keepaliveDue(now_ms)) return false;
        try writer.writeAll(keepalive_frame);
        self.last_tx_ms = now_ms;
        self.keepalives_sent += 1;
        return true;
    }

    pub fn writeEvent(
        self: *SseStream,
        id: u64,
        event_type: []const u8,
        payload: []const u8,
        now_ms: u64,
        writer: anytype,
    ) !void {
        try writeSseEvent(writer, id, event_type, payload);
        self.last_tx_ms = now_ms;
    }
};

/// Write SSE response headers with proxy-buffering disabled (`Cache-Control` + `X-Accel-Buffering`).
pub fn writeSseHeaders(writer: anytype, session_id: ?[]const u8) !void {
    try writer.writeAll(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream\r\n" ++
            "Cache-Control: no-cache\r\n" ++
            "X-Accel-Buffering: no\r\n" ++
            "Connection: keep-alive\r\n",
    );
    if (session_id) |sid| {
        try writer.print("Mcp-Session-Id: {s}\r\n", .{sid});
    }
    try writer.writeAll("\r\n");
}

/// Write a single SSE event frame, prefixing every payload line with `data: `.
pub fn writeSseEvent(writer: anytype, id: u64, event_type: []const u8, payload: []const u8) !void {
    try writer.print("id: {d}\n", .{id});
    if (event_type.len > 0) {
        try writer.print("event: {s}\n", .{event_type});
    }
    var lines = std.mem.splitScalar(u8, payload, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        try writer.print("data: {s}\n", .{line});
    }
    try writer.writeByte('\n');
}

/// Write a standard JSON HTTP/1.1 response.
pub fn writeJsonResponse(writer: anytype, status_line: []const u8, session_id: ?[]const u8, body: []const u8) !void {
    try writer.print(
        "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {d}\r\n",
        .{ status_line, body.len },
    );
    if (session_id) |sid| {
        try writer.print("Mcp-Session-Id: {s}\r\n", .{sid});
    }
    try writer.writeAll("\r\n");
    try writer.writeAll(body);
}

/// Write an HTTP/1.1 error response with optional `WWW-Authenticate` header (RFC 9728).
pub fn writeErrorResponse(
    writer: anytype,
    status_line: []const u8,
    www_authenticate: ?[]const u8,
    body: []const u8,
) !void {
    try writer.print(
        "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {d}\r\n",
        .{ status_line, body.len },
    );
    if (www_authenticate) |auth| {
        try writer.print("WWW-Authenticate: {s}\r\n", .{auth});
    }
    try writer.writeAll("\r\n");
    try writer.writeAll(body);
}

fn isCleanHeaderValue(text: []const u8) bool {
    for (text) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}
