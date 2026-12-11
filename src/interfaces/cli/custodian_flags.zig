//! Shared CLI flag parsing and environment resolution for bench custodian settings.
const std = @import("std");

const host = @import("ra8_host");

const custodian = host.custodian;

pub const Args = struct {
    url: ?[]const u8 = null,
    token: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    cert_file: ?[]const u8 = null,
    key_file: ?[]const u8 = null,
    neutral_helper: ?[]const u8 = null,

    pub fn hasExplicitOptions(self: Args) bool {
        return self.url != null or self.token != null or self.token_file != null or
            self.ca_file != null or self.cert_file != null or self.key_file != null or
            self.neutral_helper != null;
    }

    pub fn consistent(self: Args) bool {
        if (self.token != null and self.token_file != null) return false;
        if ((self.cert_file == null) != (self.key_file == null)) return false;
        return true;
    }
};

pub const Step = enum { taken, stop, bad };

pub fn parseServeFlag(args: *Args, argv: []const []const u8, at: *usize) Step {
    const idx = at.*;
    const flag = argv[idx];
    if (!isCustodianFlag(flag)) return .stop;
    if (idx + 1 >= argv.len) return .bad;
    const value = argv[idx + 1];
    const applied = applyFlag(args, flag, value) catch return .bad;
    if (!applied) return .stop;
    at.* += 1;
    return .taken;
}

pub fn applyFlag(args: *Args, flag: []const u8, value: []const u8) !bool {
    const slots = [_]struct { name: []const u8, slot: *?[]const u8 }{
        .{ .name = "--custodian-url", .slot = &args.url },
        .{ .name = "--custodian-token", .slot = &args.token },
        .{ .name = "--custodian-token-file", .slot = &args.token_file },
        .{ .name = "--custodian-ca", .slot = &args.ca_file },
        .{ .name = "--custodian-cert", .slot = &args.cert_file },
        .{ .name = "--custodian-key", .slot = &args.key_file },
        .{ .name = "--custodian-neutral-helper", .slot = &args.neutral_helper },
    };
    for (slots) |entry| {
        if (!std.mem.eql(u8, flag, entry.name)) continue;
        if (entry.slot.* != null or value.len == 0) return error.BadArguments;
        if (std.mem.eql(u8, flag, "--custodian-url")) {
            custodian.config.validate(.{ .url = value }) catch return error.BadArguments;
        }
        entry.slot.* = value;
        return true;
    }
    return false;
}

fn isCustodianFlag(flag: []const u8) bool {
    return std.mem.startsWith(u8, flag, "--custodian-");
}

pub const Resolved = struct {
    allocator: std.mem.Allocator,
    config: custodian.Config,
    owned_token: ?[]u8 = null,

    pub fn deinit(self: *Resolved) void {
        if (self.owned_token) |tok| self.allocator.free(tok);
        self.owned_token = null;
    }
};

pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: Args,
    env: ?*const std.process.Environ.Map,
) !?Resolved {
    if (!args.consistent()) return error.InvalidCustodianConfig;
    const url = args.url orelse envFirst(env, &.{ "RA8_CUSTODIAN_URL", "RA8_CI_SERVER_URL" });
    if (url == null) {
        if (args.hasExplicitOptions()) return error.InvalidCustodianConfig;
        return null;
    }
    var owned_token: ?[]u8 = null;
    errdefer if (owned_token) |tok| allocator.free(tok);
    const token = try resolveToken(allocator, io, args, env, &owned_token);

    const ca_file = args.ca_file orelse envFirst(env, &.{ "RA8_CUSTODIAN_CA", "RA8_CI_SERVER_CA" });
    const cert_file = args.cert_file orelse envFirst(env, &.{ "RA8_CUSTODIAN_CERT", "RA8_CI_CLIENT_CERT" });
    const key_file = args.key_file orelse envFirst(env, &.{ "RA8_CUSTODIAN_KEY", "RA8_CI_CLIENT_KEY" });
    const helper = args.neutral_helper orelse envFirst(env, &.{"RA8_CUSTODIAN_NEUTRAL_HELPER"});
    const class = envFirst(env, &.{"RA8_CUSTODIAN_CLASS"}) orelse custodian.config.default_class;
    const duration = try resolveDuration(env);

    const cfg: custodian.Config = .{
        .url = url.?,
        .token = token,
        .ca_file = ca_file,
        .cert_file = cert_file,
        .key_file = key_file,
        .neutral_helper = helper,
        .class = class,
        .duration_seconds = duration,
    };
    try custodian.config.validate(cfg);
    return .{
        .allocator = allocator,
        .config = cfg,
        .owned_token = owned_token,
    };
}

fn resolveToken(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: Args,
    env: ?*const std.process.Environ.Map,
    owned_token: *?[]u8,
) !?[]const u8 {
    if (args.token) |tok| return tok;
    if (args.token_file) |path| {
        owned_token.* = try custodian.config.readTokenFile(io, allocator, path);
        return owned_token.*;
    }
    if (envFirst(env, &.{"RA8_CUSTODIAN_TOKEN_FILE"})) |path| {
        owned_token.* = try custodian.config.readTokenFile(io, allocator, path);
        return owned_token.*;
    }
    return envFirst(env, &.{"RA8_CUSTODIAN_TOKEN"});
}

fn resolveDuration(env: ?*const std.process.Environ.Map) !i64 {
    const raw = envFirst(env, &.{"RA8_CUSTODIAN_DURATION_SECONDS"}) orelse
        return custodian.config.default_duration_seconds;
    return std.fmt.parseInt(i64, raw, 10) catch return error.InvalidCustodianConfig;
}

fn envFirst(env: ?*const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    const map = env orelse return null;
    for (names) |name| {
        const val = map.get(name) orelse continue;
        const trimmed = std.mem.trim(u8, val, " \t\r\n");
        if (trimmed.len != 0) return trimmed;
    }
    return null;
}
