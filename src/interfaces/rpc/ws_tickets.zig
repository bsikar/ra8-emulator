//! Short-lived, single-use WebSocket ticket store (`POST /auth/ws-ticket`, RA8EMU-1503).
//! Lets browser clients exchange an `Authorization: Bearer` header over HTTP for a 15s
//! single-use ticket without putting long-lived bearer secrets into WebSocket query URLs.
const std = @import("std");

pub const PeerRole = enum {
    observer,
    controller,
};

pub const ttl_ns: i96 = 15 * std.time.ns_per_s;
pub const raw_bytes: usize = 16;
pub const ticket_hex_len: usize = raw_bytes * 2;
pub const max_tickets: usize = 64;

const Entry = struct {
    active: bool = false,
    token: [ticket_hex_len]u8 = @splat(0),
    role: PeerRole = .observer,
    expires_ns: i96 = 0,
};

pub const Store = struct {
    entries: [max_tickets]Entry = @splat(.{}),

    /// Mint a new 128-bit single-use hex ticket valid for `ttl_ns` from `now_ns`.
    pub fn issue(self: *Store, io: std.Io, role: PeerRole, now_ns: i96) [ticket_hex_len]u8 {
        var entropy: [raw_bytes]u8 = undefined;
        io.random(&entropy);
        const hex = std.fmt.bytesToHex(entropy, .lower);
        const slot = self.pickSlot(now_ns);
        self.entries[slot] = .{
            .active = true,
            .token = hex,
            .role = role,
            .expires_ns = now_ns + ttl_ns,
        };
        return hex;
    }

    /// Redeem `ticket` once if active and unexpired at `now_ns`.
    /// Uses constant-time comparison across entries and immediately erases on match.
    pub fn redeem(self: *Store, ticket: []const u8, now_ns: i96) ?PeerRole {
        if (ticket.len != ticket_hex_len) return null;
        var candidate: [ticket_hex_len]u8 = undefined;
        @memcpy(&candidate, ticket);
        var matched_idx: ?usize = null;
        for (&self.entries, 0..) |*entry, i| {
            if (!entry.active) continue;
            if (now_ns >= entry.expires_ns) {
                clearEntry(entry);
                continue;
            }
            if (std.crypto.timing_safe.eql([ticket_hex_len]u8, entry.token, candidate)) {
                matched_idx = i;
            }
        }
        const idx = matched_idx orelse return null;
        const role = self.entries[idx].role;
        clearEntry(&self.entries[idx]);
        return role;
    }

    fn pickSlot(self: *Store, now_ns: i96) usize {
        var oldest_idx: usize = 0;
        var oldest_exp: i96 = std.math.maxInt(i96);
        for (&self.entries, 0..) |*entry, i| {
            if (!entry.active or now_ns >= entry.expires_ns) {
                clearEntry(entry);
                return i;
            }
            if (entry.expires_ns < oldest_exp) {
                oldest_exp = entry.expires_ns;
                oldest_idx = i;
            }
        }
        clearEntry(&self.entries[oldest_idx]);
        return oldest_idx;
    }
};

fn clearEntry(entry: *Entry) void {
    std.crypto.secureZero(u8, &entry.token);
    entry.* = .{};
}

test "ws_tickets issues single-use tickets with 15s TTL and rejects replay or expiry" {
    var store: Store = .{};
    const t0: i96 = 1_000_000_000;
    const ctrl_tok = store.issue(std.testing.io, .controller, t0);
    const obs_tok = store.issue(std.testing.io, .observer, t0);

    try std.testing.expectEqual(@as(?PeerRole, .controller), store.redeem(&ctrl_tok, t0 + 1_000));
    try std.testing.expectEqual(@as(?PeerRole, null), store.redeem(&ctrl_tok, t0 + 2_000));
    try std.testing.expectEqual(@as(?PeerRole, null), store.redeem(&obs_tok, t0 + ttl_ns));
    try std.testing.expectEqual(@as(?PeerRole, null), store.redeem("short", t0 + 1));
}
