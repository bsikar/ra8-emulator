//! Serve option parsing, separated from session ownership and transport setup.
const builtin = @import("builtin");
const std = @import("std");

const card_setup = @import("../card/setup.zig");
const custodian_flags = @import("../custodian_flags.zig");
const host = @import("ra8_host");
const listen = @import("listen.zig");
const machine_mod = @import("ra8_chip").core.machine;
const serve_main = @import("main.zig");
const source_spec = @import("ra8_host").camera.source_spec;

pub const Where = union(enum) { stdio, listen: listen.Spec };
pub const max_allow_hosts: usize = 8;

pub const SecurityOpts = struct {
    auth_policy: ?[]const u8 = null,
    audit_log: ?[]const u8 = null,
    audit_strict: bool = false,
};

pub const usage =
    "usage: ra8_emulator serve [--discover] [--profile-folded] [--read-only] [--cpu1 CPU1.elf] --stdio " ++
    "[firmware.elf]\n" ++
    "       ra8_emulator serve [--discover] [--profile-folded] [--read-only] [--cpu1 CPU1.elf] " ++
    "[--allow-state-files] [--auth-token-file FILE] [--allow-host FQDN] " ++
    "--listen unix:PATH|tcp:[HOST]:PORT [firmware.elf]\n" ++
    "       --read-only initializes the session in read-only observer posture (stdio and listen)\n" ++
    "       --auth-token-file FILE reads an owner-only (0600) bearer token; RA8_AUTH_TOKEN env is also supported\n" ++
    "       --allow-host FQDN permits proxied HTTP Host/Origin values (repeatable); " ++
    "--allow-legacy-query-token re-enables deprecated ?token= WS auth\n";

pub const ParsedFlags = struct {
    where: ?Where = null,
    elf: ?[]const u8 = null,
    targets: ?[]const u8 = null,
    custodian: custodian_flags.Args = .{},
    artifacts_root: ?[]const u8 = null,
    build_zig: ?[]const u8 = null,
    build_toolchain_cache: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    discover: bool = false,
    folded: bool = false,
    allow_state: bool = false,
    allow_shell: bool = false,
    read_only: bool = false,
    allow_legacy_query_token: bool = false,
    auth_token: ?[]const u8 = null,
    auth_token_file: ?[]const u8 = null,
    security: SecurityOpts = .{},
    allow_hosts: [max_allow_hosts][]const u8 = undefined,
    allow_host_count: usize = 0,
    cpu1: ?[]const u8 = null,
    machine: ?*const machine_mod.Machine = null,
    /// The machines `--part` and `--device` may name.
    catalog: []const *const machine_mod.Machine = &machine_mod.catalog.all,
    sdhi: card_setup.Sdhi = .{},
    history_root: ?[]const u8 = null,
    history_off: bool = false,
    kept: bool = false,
    reopen: ?[]const u8 = null,
    frame_hz: ?u32 = null,
    usbip: ?u16 = null,
    camera: ?source_spec.Spec = null,
    allow_webcam: bool = false,
    checkpoint_every: u32 = 64,
    history_budget: ?u64 = null,
    ram_budget: ?u64 = null,
    checkpoint_set: bool = false,
};

const FlagStep = enum { taken, stop, bad };

pub fn parseFlag(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    inline for (.{
        parseTransport, parseTargets,      parseCustodian, parseBuildCache,  parseAccess,
        parseAuthFlags, parseSecurityOpts, parseInputs,    parseCardHistory, parseCapture,
        parseHistory,   parseCameraBudget,
    }) |parseOne| {
        const step = parseOne(flags, argv, at);
        if (step != .stop) return step;
    }
    return .stop;
}

fn parseTransport(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    if (std.mem.eql(u8, argv[idx], "--stdio")) {
        if (flags.where != null) return .bad;
        flags.where = .stdio;
        return .taken;
    }
    if (std.mem.eql(u8, argv[idx], "--listen")) {
        if (flags.where != null or idx + 1 >= argv.len) return .bad;
        at.* += 1;
        const spec = listen.Spec.parse(argv[at.*]) catch return .bad;
        flags.where = .{ .listen = spec };
        return .taken;
    }
    return .stop;
}

fn parseAccess(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    if (std.mem.eql(u8, argv[idx], "--discover") and !flags.discover) {
        flags.discover = true;
    } else if (std.mem.eql(u8, argv[idx], "--profile-folded") and !flags.folded) {
        flags.folded = true;
    } else if (std.mem.eql(u8, argv[idx], "--allow-state-files") and !flags.allow_state) {
        flags.allow_state = true;
    } else if (std.mem.eql(u8, argv[idx], "--allow-shell") and !flags.allow_shell) {
        flags.allow_shell = true;
    } else if (std.mem.eql(u8, argv[idx], "--read-only") and !flags.read_only) {
        flags.read_only = true;
    } else if (std.mem.eql(u8, argv[idx], "--allow-legacy-query-token") and !flags.allow_legacy_query_token) {
        flags.allow_legacy_query_token = true;
    } else {
        return .stop;
    }
    return .taken;
}

fn parseAuthFlags(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    const is_token = std.mem.eql(u8, argv[idx], "--auth-token") or std.mem.eql(u8, argv[idx], "--token");
    if (is_token and flags.auth_token == null and valued) {
        at.* += 1;
        if (argv[at.*].len == 0) return .bad;
        flags.auth_token = argv[at.*];
        return .taken;
    }
    if (std.mem.eql(u8, argv[idx], "--auth-token-file") and flags.auth_token_file == null and valued) {
        at.* += 1;
        if (argv[at.*].len == 0) return .bad;
        flags.auth_token_file = argv[at.*];
        return .taken;
    }
    return parseHostOrArtifacts(flags, argv, at);
}

fn parseHostOrArtifacts(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--allow-host") and valued) {
        at.* += 1;
        if (argv[at.*].len == 0 or flags.allow_host_count >= max_allow_hosts) return .bad;
        flags.allow_hosts[flags.allow_host_count] = argv[at.*];
        flags.allow_host_count += 1;
        return .taken;
    }
    if (std.mem.eql(u8, argv[idx], "--artifacts-root") and flags.artifacts_root == null and valued) {
        at.* += 1;
        if (argv[at.*].len == 0) return .bad;
        flags.artifacts_root = argv[at.*];
        return .taken;
    }
    return .stop;
}

fn parseSecurityOpts(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--audit-strict") and !flags.security.audit_strict) {
        flags.security.audit_strict = true;
        return .taken;
    }
    if (std.mem.eql(u8, argv[idx], "--auth-policy") and flags.security.auth_policy == null and valued) {
        at.* += 1;
        if (argv[at.*].len == 0) return .bad;
        flags.security.auth_policy = argv[at.*];
        return .taken;
    }
    if (std.mem.eql(u8, argv[idx], "--audit-log") and flags.security.audit_log == null and valued) {
        at.* += 1;
        if (argv[at.*].len == 0) return .bad;
        flags.security.audit_log = argv[at.*];
        return .taken;
    }
    return .stop;
}

fn parseInputs(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--build-zig") and flags.build_zig == null and valued) {
        at.* += 1;
        host.build.Runner.validateCompiler(argv[at.*]) catch return .bad;
        flags.build_zig = argv[at.*];
    } else if (std.mem.eql(u8, argv[idx], "--workspace") and flags.workspace == null and valued) {
        at.* += 1;
        if (argv[at.*].len == 0) return .bad;
        flags.workspace = argv[at.*];
    } else if (std.mem.eql(u8, argv[idx], "--cpu1") and flags.cpu1 == null and valued) {
        at.* += 1;
        flags.cpu1 = argv[at.*];
    } else if ((std.mem.eql(u8, argv[idx], "--part") or std.mem.eql(u8, argv[idx], "--device")) and
        flags.machine == null and valued)
    {
        at.* += 1;
        flags.machine = machine_mod.catalog.findIn(flags.catalog, argv[at.*]) orelse return .bad;
    } else return .stop;
    return .taken;
}

fn parseCardHistory(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--sd-dir") and flags.sdhi.dir == null and valued) {
        at.* += 1;
        flags.sdhi.dir = argv[at.*];
    } else if (std.mem.eql(u8, argv[idx], "--app") and valued) {
        at.* += 1;
        flags.sdhi.addApp(argv[at.*]) catch return .bad;
    } else if (std.mem.eql(u8, argv[idx], "--history") and
        flags.history_root == null and
        !flags.history_off and
        valued)
    {
        at.* += 1;
        if (std.mem.eql(u8, argv[at.*], "off")) flags.history_off = true else flags.history_root = argv[at.*];
    } else return .stop;
    return .taken;
}

fn parseCapture(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--kept") and !flags.kept) {
        flags.kept = true;
    } else if (std.mem.eql(u8, argv[idx], "--frame-hz") and flags.frame_hz == null and valued) {
        at.* += 1;
        flags.frame_hz = std.fmt.parseInt(u32, argv[at.*], 10) catch return .bad;
    } else if (std.mem.eql(u8, argv[idx], "--usbip") and flags.usbip == null and valued) {
        at.* += 1;
        flags.usbip = std.fmt.parseInt(u16, argv[at.*], 10) catch return .bad;
    } else return .stop;
    return .taken;
}

fn parseHistory(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--reopen") and flags.reopen == null and valued) {
        at.* += 1;
        flags.reopen = argv[at.*];
    } else if (std.mem.eql(u8, argv[idx], "--checkpoint-every") and !flags.checkpoint_set and valued) {
        at.* += 1;
        flags.checkpoint_every = std.fmt.parseInt(u32, argv[at.*], 10) catch return .bad;
        flags.checkpoint_set = true;
    } else if (std.mem.eql(u8, argv[idx], "--history-budget") and flags.history_budget == null and valued) {
        at.* += 1;
        flags.history_budget = std.fmt.parseInt(u64, argv[at.*], 10) catch return .bad;
    } else return .stop;
    return .taken;
}

fn parseCameraBudget(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    const idx = at.*;
    const valued = idx + 1 < argv.len;
    if (std.mem.eql(u8, argv[idx], "--ram-budget") and flags.ram_budget == null and valued) {
        at.* += 1;
        flags.ram_budget = std.fmt.parseInt(u64, argv[at.*], 10) catch return .bad;
    } else if (std.mem.eql(u8, argv[idx], "--camera-source") and flags.camera == null and valued) {
        at.* += 1;
        flags.camera = source_spec.parse(argv[at.*]) catch return .bad;
    } else if (std.mem.eql(u8, argv[idx], "--allow-webcam") and !flags.allow_webcam) {
        flags.allow_webcam = true;
    } else return .stop;
    return .taken;
}

fn parseTargets(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    if (!std.mem.eql(u8, argv[at.*], "--targets")) return .stop;
    if (flags.targets != null or at.* + 1 == argv.len) return .bad;
    at.* += 1;
    if (argv[at.*].len == 0) return .bad;
    flags.targets = argv[at.*];
    return .taken;
}

fn parseCustodian(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    return switch (custodian_flags.parseServeFlag(&flags.custodian, argv, at)) {
        .taken => .taken,
        .stop => .stop,
        .bad => .bad,
    };
}

fn parseBuildCache(flags: *ParsedFlags, argv: []const []const u8, at: *usize) FlagStep {
    if (!std.mem.eql(u8, argv[at.*], "--build-toolchain-cache")) return .stop;
    if (flags.build_toolchain_cache != null or at.* + 1 >= argv.len) return .bad;
    at.* += 1;
    host.build.Runner.validateCompiler(argv[at.*]) catch return .bad;
    flags.build_toolchain_cache = argv[at.*];
    return .taken;
}

const cache = if (builtin.os.tag == .windows) "C:/managed cache" else "/managed cache";

test "managed builds require an absolute cache and compose without initial workspace" {
    const valid = &.{
        "emu",       "serve",         "--build-toolchain-cache", cache,    "--workspace", ".",
        "--targets", "bindings.json", "--stdio",                 "fw.elf",
    };
    const parsed = serve_main.parse(valid).?;
    try std.testing.expectEqualStrings(cache, parsed.build_toolchain_cache.?);
    try std.testing.expectEqualStrings("bindings.json", parsed.targets.?);
    try std.testing.expect(parsed.artifacts_root == null);
    const absent_workspace = &.{ "emu", "serve", "--build-toolchain-cache", cache, "--stdio", "fw.elf" };
    try std.testing.expectEqualStrings(cache, serve_main.parse(absent_workspace).?.build_toolchain_cache.?);
    const relative = &.{
        "emu", "serve", "--workspace", ".", "--build-toolchain-cache", "relative", "--stdio", "fw.elf",
    };
    try std.testing.expect(serve_main.parse(relative) == null);
}

test "managed cache preserves artifact serving and refuses duplicate options" {
    const valid = &.{
        "emu",                     "serve", "--artifacts-root", "spool",  "--workspace", ".",
        "--build-toolchain-cache", cache,   "--stdio",          "fw.elf",
    };
    try std.testing.expectEqualStrings("spool", serve_main.parse(valid).?.artifacts_root.?);
    const duplicate = &.{
        "emu",                     "serve", "--workspace", ".",      "--build-toolchain-cache", cache,
        "--build-toolchain-cache", cache,   "--stdio",     "fw.elf",
    };
    try std.testing.expect(serve_main.parse(duplicate) == null);
    try std.testing.expect(serve_main.parse(&.{ "emu", "serve", "--build-toolchain-cache" }) == null);
}

test "security flags parse --read-only, --auth-token-file, --allow-host, and --allow-legacy-query-token" {
    const ro = serve_main.parse(&.{ "emu", "serve", "--stdio", "--read-only", "fw.elf" }).?;
    try std.testing.expect(ro.read_only);
    try std.testing.expect(serve_main.parse(&.{ "emu", "serve", "--stdio", "--read-only", "--read-only" }) == null);

    const proxied = serve_main.parse(&.{
        "emu",                        "serve",
        "--listen",                   "tcp:127.0.0.1:4567",
        "--auth-token-file",          "/etc/ra8.tok",
        "--allow-host",               "emu.example.internal",
        "--allow-host",               "lab.example.internal",
        "--allow-legacy-query-token",
    }).?;
    try std.testing.expectEqualStrings("/etc/ra8.tok", proxied.auth_token_file.?);
    try std.testing.expect(proxied.allow_legacy_query_token);
    try std.testing.expectEqual(@as(usize, 2), proxied.allowHosts().len);
    try std.testing.expectEqualStrings("emu.example.internal", proxied.allowHosts()[0]);
    try std.testing.expectEqualStrings("lab.example.internal", proxied.allowHosts()[1]);

    // Mutually exclusive token sources are rejected.
    try std.testing.expect(serve_main.parse(&.{
        "emu", "serve", "--listen", "tcp:127.0.0.1:4567", "--token", "a", "--auth-token-file", "b",
    }) == null);
}
