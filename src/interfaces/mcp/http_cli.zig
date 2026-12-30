//! CLI entrypoint for `ra8_emulator serve --mcp-http` (Mode 3 Hosted Streamable HTTP).
//!
//! Exports `run`, `serveWithHooks`, and `serveWithRegistry` so external repos
//! (e.g. `bsikar/ra8-dap-ereader`) can host custom boards/virtual ICs over `--mcp-http`.
const http_server = @import("http_server.zig");
const http_session = @import("http_session.zig");
const ra8_board = @import("ra8_board");
const ra8_rpc = @import("ra8_rpc");
const rpc_link = @import("rpc_link.zig");
const sandbox = @import("sandbox.zig");
const std = @import("std");

pub const usage =
    "usage: ra8_emulator serve --mcp-http [--bind IP] [--port PORT] [--public-url URL]\n" ++
    "       [--jwks-url URL] [--jwks-file FILE] [--issuer ISS] [--audience AUD]\n" ++
    "       [--auth-policy FILE] [--token TOKEN] [--allow-host HOST] [--allow-origin ORIGIN]\n" ++
    "       [--sse-keepalive-ms MS] [--max-sessions N] [--session-ttl-ms MS]\n" ++
    "       [--rate-limit-per-min N] [--prompts-dir DIR] [--ram-budget BYTES]\n" ++
    "       [--part NAME] [--parts-dir DIR] [--sd-image PATH [--sd-writable]]\n" ++
    "       [--read-only] [firmware.elf]\n";

pub const ParsedArgs = struct {
    bind: []const u8 = "127.0.0.1",
    port: u16 = 8765,
    public_url: ?[]const u8 = null,
    jwks_url: ?[]const u8 = null,
    jwks_file: ?[]const u8 = null,
    issuer: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    auth_policy: ?[]const u8 = null,
    auth_token: ?[]const u8 = null,
    sse_keepalive_ms: u64 = http_server.default_keepalive_ms,
    max_sessions: usize = http_session.default_max_sessions,
    session_ttl_ms: u64 = http_session.default_session_ttl_ms,
    rate_limit_per_min: u32 = http_session.default_rate_limit_per_min,
    prompts_dir: ?[]const u8 = null,
    ram_budget: u64 = rpc_link.default_ram_budget,
    read_only: bool = false,
    part: ?[]const u8 = null,
    parts_dir: ?[]const u8 = null,
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
    initial_elf: ?[]const u8 = null,
    allowed_hosts: std.ArrayList([]const u8) = .empty,
    allowed_origins: std.ArrayList([]const u8) = .empty,
    help: bool = false,

    pub fn deinit(self: *ParsedArgs, gpa: std.mem.Allocator) void {
        self.allowed_hosts.deinit(gpa);
        self.allowed_origins.deinit(gpa);
    }
};

pub fn isMcpHttpArgv(argv: []const []const u8) bool {
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--mcp-http")) return true;
    }
    return false;
}

fn nextVal(argv: []const []const u8, i: *usize) ![]const u8 {
    i.* += 1;
    if (i.* >= argv.len) return error.BadArguments;
    return argv[i.*];
}

pub fn parse(gpa: std.mem.Allocator, argv: []const []const u8) !ParsedArgs {
    var out: ParsedArgs = .{};
    errdefer out.deinit(gpa);
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        if (try parseFlag(gpa, argv[i], argv, &i, &out)) return out;
    }
    if (out.jwks_url != null or out.jwks_file != null) {
        const has_iss = if (out.issuer) |v| v.len > 0 else false;
        const has_aud = if (out.audience) |v| v.len > 0 else false;
        if (!has_iss or !has_aud) return error.JwtIssuerAudienceRequired;
    }
    return out;
}

fn parseFlag(
    gpa: std.mem.Allocator,
    arg: []const u8,
    argv: []const []const u8,
    i: *usize,
    out: *ParsedArgs,
) !bool {
    if (std.mem.eql(u8, arg, "--mcp-http")) return false;
    if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
        out.help = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--read-only")) {
        out.read_only = true;
        return false;
    }
    if (std.mem.eql(u8, arg, "--sd-writable")) {
        out.sd_writable = true;
        return false;
    }
    if (try parseNetFlags(gpa, arg, argv, i, out)) return false;
    if (try parseAuthFlags(arg, argv, i, out)) return false;
    if (try parseLimitFlags(arg, argv, i, out)) return false;
    if (arg.len > 0 and arg[0] != '-' and out.initial_elf == null) {
        out.initial_elf = arg;
        return false;
    }
    return error.BadArguments;
}

fn parseNetFlags(
    gpa: std.mem.Allocator,
    arg: []const u8,
    argv: []const []const u8,
    i: *usize,
    out: *ParsedArgs,
) !bool {
    if (std.mem.eql(u8, arg, "--bind")) {
        out.bind = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--port")) {
        out.port = try std.fmt.parseInt(u16, try nextVal(argv, i), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--public-url")) {
        out.public_url = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--allow-host")) {
        try out.allowed_hosts.append(gpa, try nextVal(argv, i));
        return true;
    }
    if (std.mem.eql(u8, arg, "--allow-origin")) {
        try out.allowed_origins.append(gpa, try nextVal(argv, i));
        return true;
    }
    return false;
}

fn parseAuthFlags(arg: []const u8, argv: []const []const u8, i: *usize, out: *ParsedArgs) !bool {
    if (std.mem.eql(u8, arg, "--jwks-url")) {
        out.jwks_url = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--jwks-file")) {
        out.jwks_file = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--issuer")) {
        out.issuer = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--audience")) {
        out.audience = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--auth-policy")) {
        out.auth_policy = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--token") or std.mem.eql(u8, arg, "--auth-token")) {
        out.auth_token = try nextVal(argv, i);
        return true;
    }
    return false;
}

fn parseLimitFlags(arg: []const u8, argv: []const []const u8, i: *usize, out: *ParsedArgs) !bool {
    if (std.mem.eql(u8, arg, "--sse-keepalive-ms")) {
        out.sse_keepalive_ms = try std.fmt.parseInt(u64, try nextVal(argv, i), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--max-sessions")) {
        out.max_sessions = try std.fmt.parseInt(usize, try nextVal(argv, i), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--session-ttl-ms")) {
        out.session_ttl_ms = try std.fmt.parseInt(u64, try nextVal(argv, i), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--rate-limit-per-min")) {
        out.rate_limit_per_min = try std.fmt.parseInt(u32, try nextVal(argv, i), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--prompts-dir")) {
        out.prompts_dir = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--ram-budget")) {
        out.ram_budget = try parseByteSize(try nextVal(argv, i));
        return true;
    }
    if (std.mem.eql(u8, arg, "--part") or std.mem.eql(u8, arg, "--board")) {
        out.part = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--parts-dir")) {
        out.parts_dir = try nextVal(argv, i);
        return true;
    }
    if (std.mem.eql(u8, arg, "--sd-image")) {
        out.sd_image = try nextVal(argv, i);
        return true;
    }
    return false;
}

fn parseByteSize(text: []const u8) !u64 {
    if (std.mem.endsWith(u8, text, "MiB")) {
        return (try std.fmt.parseInt(u64, text[0 .. text.len - 3], 10)) * 1024 * 1024;
    }
    if (std.mem.endsWith(u8, text, "GiB")) {
        return (try std.fmt.parseInt(u64, text[0 .. text.len - 3], 10)) * 1024 * 1024 * 1024;
    }
    return try std.fmt.parseInt(u64, text, 10);
}

fn readInitialElf(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file or st.size > sandbox.max_elf_bytes) return error.InvalidInitialElf;
    const buf = try gpa.alloc(u8, @intCast(st.size));
    errdefer gpa.free(buf);
    var rbuf: [4096]u8 = undefined;
    var r = file.reader(io, &rbuf);
    try r.interface.readSliceAll(buf);
    return buf;
}

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    return try serveWithHooks(gpa, io, env, argv, null, null);
}

pub fn serveWithRegistry(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    registry: anytype,
) !u8 {
    const RegPtr = @TypeOf(registry);
    if (@typeInfo(RegPtr) == .pointer and @typeInfo(RegPtr).pointer.child == ra8_board.registry.BoardRegistry) {
        return try serveWithOptions(gpa, io, env, argv, null, null, registry);
    }
    const Adapter = struct {
        fn prepare(ctx: ?*anyopaque, served: anytype) anyerror!void {
            const reg: RegPtr = @ptrCast(@alignCast(ctx.?));
            if (@hasDecl(@typeInfo(RegPtr).pointer.child, "attachToServed")) {
                try reg.attachToServed(served);
            } else if (@hasDecl(@typeInfo(RegPtr).pointer.child, "apply")) {
                try reg.apply(served);
            }
        }
    };
    return try serveWithHooks(gpa, io, env, argv, @ptrCast(@constCast(registry)), Adapter.prepare);
}

fn buildServerConfig(
    parsed: *const ParsedArgs,
    listen_addr: std.Io.net.IpAddress,
    elf_bytes: ?[]const u8,
    prepare_ctx: ?*anyopaque,
    prepare_fn: ?rpc_link.PrepareFn,
    board_registry: ?*const ra8_board.registry.BoardRegistry,
    initial_part: ?[]const u8,
    sdhi: ra8_rpc.served_card.Options,
) http_server.ServerConfig {
    return .{
        .listen_address = listen_addr,
        .public_url = parsed.public_url,
        .allowed_hosts = parsed.allowed_hosts.items,
        .allowed_origins = parsed.allowed_origins.items,
        .sse_keepalive_ms = parsed.sse_keepalive_ms,
        .auth = .{
            .static_token = parsed.auth_token,
            .auth_policy_path = parsed.auth_policy,
            .jwks_file = parsed.jwks_file,
            .jwks_url = parsed.jwks_url,
            .issuer = parsed.issuer,
            .audience = parsed.audience,
            .public_url = parsed.public_url,
            .read_only = parsed.read_only,
        },
        .pool = .{
            .max_sessions = parsed.max_sessions,
            .session_ttl_ms = parsed.session_ttl_ms,
            .rate_limit_per_min = parsed.rate_limit_per_min,
            .prompts_dir = parsed.prompts_dir,
            .ram_budget = parsed.ram_budget,
            .read_only = parsed.read_only,
            .initial_elf_bytes = elf_bytes,
            .prepare_ctx = prepare_ctx,
            .prepare_fn = prepare_fn,
            .board_registry = board_registry,
            .initial_part = initial_part,
            .sdhi = sdhi,
        },
    };
}

pub fn serveWithHooks(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    prepare_ctx: ?*anyopaque,
    prepare_fn: ?rpc_link.PrepareFn,
) !u8 {
    return try serveWithOptions(gpa, io, env, argv, prepare_ctx, prepare_fn, null);
}

fn serveWithOptions(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    prepare_ctx: ?*anyopaque,
    prepare_fn: ?rpc_link.PrepareFn,
    board_registry: ?*const ra8_board.registry.BoardRegistry,
) !u8 {
    _ = env;
    var parsed = parse(gpa, argv) catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    defer parsed.deinit(gpa);
    if (parsed.help) {
        std.debug.print("{s}", .{usage});
        return 0;
    }
    const bind_host = if (std.mem.eql(u8, parsed.bind, "localhost")) "127.0.0.1" else parsed.bind;
    const listen_addr = std.Io.net.IpAddress.parse(bind_host, parsed.port) catch {
        std.debug.print("serve --mcp-http: invalid --bind address '{s}'\n", .{parsed.bind});
        return 2;
    };
    const elf_bytes = loadOptionalElf(gpa, io, parsed.initial_elf) catch return 1;
    defer if (elf_bytes) |b| gpa.free(b);
    var loaded_parts = loadOptionalParts(gpa, io, parsed.parts_dir) catch return 2;
    defer if (loaded_parts) |*l| l.deinit(gpa);
    const resolved = ra8_rpc.parts_dir.resolveStartup(
        parsed.part,
        parsed.sd_image,
        parsed.sd_writable,
        if (loaded_parts) |*l| l else null,
        board_registry,
    );
    const cfg = buildServerConfig(
        &parsed,
        listen_addr,
        elf_bytes,
        prepare_ctx,
        prepare_fn,
        board_registry,
        resolved.part,
        resolved.sdhi,
    );
    const server = http_server.HttpServer.init(gpa, io, cfg) catch |err| return reportInitError(err);
    defer server.deinit();
    std.debug.print("serve --mcp-http: listening on http://{f}/mcp\n", .{server.net_server.socket.address});
    server.serve() catch |err| {
        std.debug.print("serve --mcp-http: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn loadOptionalElf(gpa: std.mem.Allocator, io: std.Io, path: ?[]const u8) !?[]u8 {
    const p = path orelse return null;
    return readInitialElf(gpa, io, p) catch |err| {
        std.debug.print("serve --mcp-http: cannot load {s}: {s}\n", .{ p, @errorName(err) });
        return err;
    };
}

fn loadOptionalParts(gpa: std.mem.Allocator, io: std.Io, dir: ?[]const u8) !?ra8_rpc.parts_dir.Loaded {
    const d = dir orelse return null;
    return ra8_rpc.parts_dir.load(gpa, io, d) catch |err| {
        std.debug.print("serve --mcp-http: --parts-dir {s}: {s}\n", .{ d, @errorName(err) });
        return err;
    };
}

fn reportInitError(err: anyerror) u8 {
    if (err == error.AuthRequiredForNonLoopback or err == error.JwtIssuerAudienceRequired) {
        std.debug.print("serve --mcp-http: invalid auth config: {s}\n", .{@errorName(err)});
        return 2;
    }
    std.debug.print("serve --mcp-http: startup failed: {s}\n", .{@errorName(err)});
    return 1;
}

test "http_cli parses Mode 3 Streamable HTTP flags and enforces non-loopback auth" {
    const gpa = std.testing.allocator;
    try std.testing.expect(isMcpHttpArgv(&.{ "ra8_emulator", "serve", "--mcp-http" }));
    try std.testing.expect(!isMcpHttpArgv(&.{ "ra8_emulator", "serve", "--stdio" }));

    var parsed = try parse(gpa, &.{
        "ra8_emulator",              "serve",                          "--mcp-http",
        "--bind",                    "127.0.0.1",                      "--port",
        "8765",                      "--public-url",                   "https://mcp.example.com/mcp",
        "--jwks-url",                "https://auth.example.com/jwks/", "--issuer",
        "https://auth.example.com/", "--audience",                     "https://mcp.example.com/mcp",
        "--sse-keepalive-ms",        "20000",                          "--max-sessions",
        "16",                        "--read-only",
    });
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 8765), parsed.port);
    try std.testing.expectEqual(@as(u64, 20_000), parsed.sse_keepalive_ms);
    try std.testing.expectEqual(@as(usize, 16), parsed.max_sessions);
    try std.testing.expect(parsed.read_only);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const rc = try run(gpa, std.testing.io, &env, &.{ "ra8_emulator", "serve", "--mcp-http", "--bind", "0.0.0.0" });
    try std.testing.expectEqual(@as(u8, 2), rc);

    const no_iss = try run(gpa, std.testing.io, &env, &.{
        "ra8_emulator", "serve", "--mcp-http", "--jwks-url", "https://idp.example/jwks", "--audience", "ra8",
    });
    try std.testing.expectEqual(@as(u8, 2), no_iss);

    const no_aud = try run(gpa, std.testing.io, &env, &.{
        "ra8_emulator", "serve", "--mcp-http", "--jwks-file", "jwks.json", "--issuer", "https://idp.example/",
    });
    try std.testing.expectEqual(@as(u8, 2), no_aud);
}
