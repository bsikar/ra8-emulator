//! `ra8_emulator token mint` CLI for signing `ra8t1.*` capability tokens (RA8EMU-1504).
//! Usage:
//!   ra8_emulator token mint --role <role> --ttl <dur> --key-file <file>
//!     [--alg hs256|ed25519] [--sub <principal>] [--aud <audience>] [--kid <kid>]
const std = @import("std");

const auth = @import("ra8_rpc").auth;
const caps = @import("ra8_rpc").session.capabilities;
const secret_file = @import("ra8_host").secret_file;

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const usage =
    "usage: ra8_emulator token mint --role <role> --ttl <dur> --key-file <file> " ++
    "[--alg hs256|ed25519] [--sub <id>] [--aud <aud>] [--kid <kid>]\n";

pub const MintArgs = struct {
    role: caps.PrincipalKind,
    ttl_s: i64,
    key_file: []const u8,
    alg: auth.Algorithm = .hs256,
    sub: []const u8 = "agent",
    aud: []const u8 = "ra8-emu",
    kid: []const u8 = "k1",
};

pub fn parse(argv: []const []const u8) ?MintArgs {
    if (argv.len < 3 or !std.mem.eql(u8, argv[1], "token") or !std.mem.eql(u8, argv[2], "mint")) {
        return null;
    }
    var state: ParseState = .{};
    var at: usize = 3;
    while (at < argv.len) : (at += 1) {
        if (!parseFlag(&state, argv, &at)) return null;
    }
    return .{
        .role = state.role orelse return null,
        .ttl_s = state.ttl_s orelse return null,
        .key_file = state.key_file orelse return null,
        .alg = state.alg,
        .sub = state.sub,
        .aud = state.aud,
        .kid = state.kid,
    };
}

const ParseState = struct {
    role: ?caps.PrincipalKind = null,
    ttl_s: ?i64 = null,
    key_file: ?[]const u8 = null,
    alg: auth.Algorithm = .hs256,
    sub: []const u8 = "agent",
    aud: []const u8 = "ra8-emu",
    kid: []const u8 = "k1",
};

fn parseFlag(state: *ParseState, argv: []const []const u8, at: *usize) bool {
    const idx = at.*;
    if (idx + 1 >= argv.len) return false;
    const flag = argv[idx];
    const val = argv[idx + 1];
    if (val.len == 0) return false;
    at.* += 1;
    if (std.mem.eql(u8, flag, "--role")) {
        state.role = caps.PrincipalKind.parse(val) orelse return false;
        return true;
    }
    if (std.mem.eql(u8, flag, "--ttl")) {
        state.ttl_s = parseDurationSeconds(val) orelse return false;
        return true;
    }
    if (std.mem.eql(u8, flag, "--key-file")) {
        state.key_file = val;
        return true;
    }
    return parseMetaFlag(state, flag, val);
}

fn parseMetaFlag(state: *ParseState, flag: []const u8, val: []const u8) bool {
    if (std.mem.eql(u8, flag, "--alg")) {
        if (std.mem.eql(u8, val, "hs256")) {
            state.alg = .hs256;
            return true;
        }
        if (std.mem.eql(u8, val, "ed25519")) {
            state.alg = .ed25519;
            return true;
        }
        return false;
    }
    if (std.mem.eql(u8, flag, "--sub")) {
        state.sub = val;
        return true;
    }
    if (std.mem.eql(u8, flag, "--aud")) {
        state.aud = val;
        return true;
    }
    if (std.mem.eql(u8, flag, "--kid")) {
        state.kid = val;
        return true;
    }
    return false;
}

/// Parse a positive duration string (`30s`, `15m`, `4h`, `7d`) into seconds.
pub fn parseDurationSeconds(text: []const u8) ?i64 {
    if (text.len < 2) return null;
    const unit = text[text.len - 1];
    const mult: i64 = switch (unit) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        else => return null,
    };
    const n = std.fmt.parseInt(i64, text[0 .. text.len - 1], 10) catch return null;
    if (n <= 0) return null;
    return std.math.mul(i64, n, mult) catch null;
}

/// Derive a 32-byte key from a 64-char hex secret or SHA-256 of raw secret bytes.
pub fn deriveKey32(raw_secret: []const u8) [32]u8 {
    if (decodeHex32(raw_secret)) |key| return key;
    var out: [32]u8 = undefined;
    Sha256.hash(raw_secret, &out, .{});
    return out;
}

fn decodeHex32(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return null;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

pub fn mintWithSecret(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: MintArgs,
    raw_secret: []const u8,
    now_s: i64,
    out: []u8,
) ![]const u8 {
    var tid_bytes: [16]u8 = undefined;
    io.random(&tid_bytes);
    const tid_hex = std.fmt.bytesToHex(tid_bytes, .lower);
    const role_caps = if (args.role.isMcp())
        args.role.defaultCaps().intersect(caps.mcp_hard_ceiling)
    else
        args.role.defaultCaps();
    const claims: auth.Claims = .{
        .kid = args.kid,
        .tid = &tid_hex,
        .sub = args.sub,
        .kind = @tagName(args.role),
        .caps = role_caps.toInt(),
        .iat = now_s,
        .exp = now_s + args.ttl_s,
        .aud = args.aud,
    };
    const key32 = deriveKey32(raw_secret);
    return switch (args.alg) {
        .hs256 => auth.mintHmac(allocator, claims, key32, out),
        .ed25519 => blk: {
            const kp = try Ed25519.KeyPair.generateDeterministic(key32);
            break :blk auth.mintEd25519(allocator, claims, kp, out);
        },
    };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    const args = parse(argv) orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    const raw_secret = secret_file.readOwnerOnlyToken(io, allocator, args.key_file) catch |err| {
        std.debug.print("token: cannot load key file {s}: {s}\n", .{ args.key_file, @errorName(err) });
        return 1;
    };
    defer {
        std.crypto.secureZero(u8, raw_secret);
        allocator.free(raw_secret);
    }
    const now_s: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    var buf: [2048]u8 = undefined;
    const tok = try mintWithSecret(allocator, io, args, raw_secret, now_s, &buf);
    var out_buf: [2060]u8 = undefined;
    const line = try std.fmt.bufPrint(&out_buf, "{s}\n", .{tok});
    try std.Io.File.stdout().writeStreamingAll(io, line);
    return 0;
}

test "token_cli parses mint flags, durations, and mints verifiable ra8t1 tokens" {
    try std.testing.expectEqual(@as(?i64, 14400), parseDurationSeconds("4h"));
    try std.testing.expectEqual(@as(?i64, 60), parseDurationSeconds("60s"));
    try std.testing.expectEqual(@as(?i64, null), parseDurationSeconds("0h"));
    try std.testing.expectEqual(@as(?i64, null), parseDurationSeconds("bad"));

    const parsed = parse(&.{
        "ra8_emulator", "token", "mint",       "--role", "mcp_analyst",
        "--ttl",        "4h",    "--key-file", "k.key",  "--sub",
        "antigravity",  "--aud", "ra8-emu",    "--kid",  "k9",
    }).?;
    try std.testing.expectEqual(caps.PrincipalKind.mcp_analyst, parsed.role);
    try std.testing.expectEqual(@as(i64, 14400), parsed.ttl_s);

    var tok_buf: [1024]u8 = undefined;
    const tok = try mintWithSecret(std.testing.allocator, std.testing.io, parsed, "test-signing-secret", 1_750_000_000, &tok_buf);
    var ring: auth.KeyRing = .{};
    try ring.addHmac("k9", deriveKey32("test-signing-secret"));
    const verified = try auth.verify(std.testing.allocator, tok, &ring, null, "ra8-emu", 1_750_000_100);
    try std.testing.expectEqualStrings("antigravity", verified.sub());
    try std.testing.expectEqual(caps.PrincipalKind.mcp_analyst, verified.kind);
    try std.testing.expect(verified.caps.emu_speculative_fork);
    try std.testing.expect(!verified.caps.hw_targets_control);
}
