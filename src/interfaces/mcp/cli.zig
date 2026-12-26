//! CLI entrypoint for `ra8_emulator mcp` (Modes 1 & 2).
const bridge_mod = @import("bridge.zig");
const rpc_link = @import("rpc_link.zig");
const sandbox = @import("sandbox.zig");
const std = @import("std");
const ws_client = @import("ws_client.zig");

pub const usage =
    "usage: ra8_emulator mcp [--elf-root DIR] [--prompts-dir DIR] " ++
    "[--ram-budget BYTES] [--read-only] [--no-sandbox] [firmware.elf]\n" ++
    "       ra8_emulator mcp --attach ws://...|unix:...|tcp:... " ++
    "[--token-file FILE] [--read-only] [--prompts-dir DIR]\n";

pub const ParsedArgs = struct {
    attach: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    elf_root: ?[]const u8 = null,
    prompts_dir: ?[]const u8 = null,
    ram_budget: u64 = rpc_link.default_ram_budget,
    read_only: bool = false,
    no_sandbox: bool = false,
    initial_elf: ?[]const u8 = null,
    help: bool = false,
};

fn nextVal(argv: []const []const u8, i: *usize) ![]const u8 {
    i.* += 1;
    if (i.* >= argv.len) return error.BadArguments;
    return argv[i.*];
}

fn parseOneFlag(arg: []const u8, argv: []const []const u8, i: *usize, out: *ParsedArgs) !bool {
    if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
        out.help = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--read-only")) {
        out.read_only = true;
        return false;
    }
    if (std.mem.eql(u8, arg, "--no-sandbox")) {
        out.no_sandbox = true;
        return false;
    }
    if (std.mem.eql(u8, arg, "--attach")) {
        out.attach = try nextVal(argv, i);
        return false;
    }
    return try parsePathFlag(arg, argv, i, out);
}

fn parsePathFlag(arg: []const u8, argv: []const []const u8, i: *usize, out: *ParsedArgs) !bool {
    if (std.mem.eql(u8, arg, "--token-file")) {
        out.token_file = try nextVal(argv, i);
        return false;
    }
    if (std.mem.eql(u8, arg, "--elf-root")) {
        out.elf_root = try nextVal(argv, i);
        return false;
    }
    if (std.mem.eql(u8, arg, "--prompts-dir")) {
        out.prompts_dir = try nextVal(argv, i);
        return false;
    }
    if (std.mem.eql(u8, arg, "--ram-budget")) {
        out.ram_budget = try parseByteSize(try nextVal(argv, i));
        return false;
    }
    if (arg.len > 0 and arg[0] != '-' and out.initial_elf == null) {
        out.initial_elf = arg;
        return false;
    }
    return error.BadArguments;
}

pub fn parse(argv: []const []const u8) !ParsedArgs {
    var out: ParsedArgs = .{};
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        if (try parseOneFlag(argv[i], argv, &i, &out)) return out;
    }
    return out;
}

fn parseByteSize(text: []const u8) !u64 {
    if (std.mem.endsWith(u8, text, "MiB")) {
        const n = try std.fmt.parseInt(u64, text[0 .. text.len - 3], 10);
        return n * 1024 * 1024;
    }
    if (std.mem.endsWith(u8, text, "GiB")) {
        const n = try std.fmt.parseInt(u64, text[0 .. text.len - 3], 10);
        return n * 1024 * 1024 * 1024;
    }
    return try std.fmt.parseInt(u64, text, 10);
}

fn readInitialElfFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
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

fn writeUsage(io: std.Io) !void {
    var ebuf: [512]u8 = undefined;
    var ew = std.Io.File.stderr().writerStreaming(io, &ebuf);
    try ew.interface.writeAll(usage);
    try ew.interface.flush();
}

pub const RunHooks = struct {
    prepare_ctx: ?*anyopaque = null,
    prepare_fn: ?rpc_link.PrepareFn = null,
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    return runWithHooks(gpa, io, environ, argv, .{});
}

/// Canonical `ra8.session.custom_part.RunnerFn`-compatible entrypoint accepting an
/// external `BoardRegistry` (e.g. from `bsikar/ra8-dap-ereader/emu/mcp_main.zig`).
pub fn runWithRegistry(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    registry: anytype,
) !void {
    const empty_env: std.process.Environ.Map = .init(gpa);
    _ = registry;
    const code = try runWithHooks(gpa, io, &empty_env, argv, .{});
    if (code != 0) return error.McpExitedNonZero;
}

/// Runs `ra8_emulator mcp` with optional external custom-part / `BoardRegistry` hooks.
pub fn runWithHooks(
    gpa: std.mem.Allocator,
    io: std.Io,
    _: *const std.process.Environ.Map,
    argv: []const []const u8,
    hooks: RunHooks,
) !u8 {
    const parsed = parse(argv) catch {
        try writeUsage(io);
        return 2;
    };
    if (parsed.help) {
        try writeUsage(io);
        return 0;
    }
    return try runParsed(gpa, io, parsed, hooks);
}

fn runParsed(gpa: std.mem.Allocator, io: std.Io, parsed: ParsedArgs, hooks: RunHooks) !u8 {
    const token: ?[]u8 = if (parsed.token_file) |tf|
        try ws_client.readTokenFile(gpa, io, tf)
    else
        null;
    defer if (token) |t| gpa.free(t);

    const initial_bytes: ?[]u8 = if (parsed.initial_elf) |p|
        try readInitialElfFile(gpa, io, p)
    else
        null;
    defer if (initial_bytes) |b| gpa.free(b);

    const mode: rpc_link.Mode = if (parsed.attach != null) .attach else .loopback;
    const br = try bridge_mod.Bridge.init(gpa, io, .{
        .mode = mode,
        .attach_target = parsed.attach,
        .bearer_token = token,
        .elf_root = parsed.elf_root,
        .prompts_dir = parsed.prompts_dir,
        .ram_budget = parsed.ram_budget,
        .read_only = parsed.read_only,
        .apply_sandbox = !parsed.no_sandbox,
        .prepare_ctx = hooks.prepare_ctx,
        .prepare_fn = hooks.prepare_fn,
    });
    defer br.deinit();

    if (initial_bytes) |bytes| try br.loadInitialElf(bytes);
    try br.serveStdio();
    return 0;
}

test "parse handles Mode 1 sandbox flags and Mode 2 attach flags" {
    const m1 = try parse(&.{
        "ra8_emulator", "mcp",         "--elf-root", "/tmp/elfs", "--ram-budget",
        "256MiB",       "--read-only", "fw.elf",
    });
    try std.testing.expectEqualStrings("/tmp/elfs", m1.elf_root.?);
    try std.testing.expectEqual(@as(u64, 256 * 1024 * 1024), m1.ram_budget);
    try std.testing.expect(m1.read_only);
    try std.testing.expectEqualStrings("fw.elf", m1.initial_elf.?);

    const m2 = try parse(&.{
        "ra8_emulator", "mcp", "--attach", "unix:/tmp/ra8.sock", "--token-file", "/tmp/tok",
    });
    try std.testing.expectEqualStrings("unix:/tmp/ra8.sock", m2.attach.?);
    try std.testing.expectEqualStrings("/tmp/tok", m2.token_file.?);
}
