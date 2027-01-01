//! `ra8_emulator hil memprobe`: flashes an ELF image to a physical board via
//! `ra8_probe` (default, or legacy `--jlink`), observes an application tick
//! symbol over a bounded window, and emits a single-line JSON receipt.
const builtin = @import("builtin");
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const host = @import("ra8_host");
const symbols = @import("ra8_session").symbols;

const board_profile = host.board_profile;
const commander = host.jlink.commander;
const elf_image = host.jlink.elf_image;
const emu_list = host.jlink.emu_list;
const memprobe = host.jlink.memprobe;

pub const usage =
    "usage: ra8_emulator hil memprobe --board <id> --serial <sn> --elf <path> " ++
    "--symbol <name> [--min-advance N] [--seconds S] " ++
    "[--failure-symbol <name>] [--max-failure-advance N] [--probe <prog>] [--jlink <prog>] " ++
    "[--lease-hook <cmd>] [--lease-token <tok>]\n";

pub const BoardSpec = struct {
    id: []const u8,
    device: []const u8,
    cpuid: u32,
    part: commander.PartSpec,
    flash_base: u32,
    flash_size: u32,
    option_regions: []const memprobe.AddrRange,
};

pub const Options = struct {
    board: []const u8,
    serial: u64,
    elf: []const u8,
    symbol: []const u8,
    min_advance: u32 = 5,
    seconds: u32 = 3,
    failure_symbol: ?[]const u8 = null,
    max_failure_advance: u32 = 0,
    probe: ?[]const u8 = null,
    jlink: ?[]const u8 = null,
    lease_hook: ?[]const u8 = null,
    lease_token: ?[]const u8 = null,
};

pub const LeaseConfig = struct { hook: ?[]const u8, token: ?[]const u8 };

const ra8d2_options = [_]memprobe.AddrRange{
    .{ .base = 0x02C9_F000, .size = 0x1000 },
    .{ .base = 0x02E0_0000, .size = 0x20000 },
};
const ra8e1_options = [_]memprobe.AddrRange{.{ .base = 0x0300_A100, .size = 0x1000 }};
const ra4t1_options = [_]memprobe.AddrRange{.{ .base = 0x0100_A100, .size = 0x1000 }};

fn resolveBoard(id: []const u8) !BoardSpec {
    if (std.mem.eql(u8, id, "ek-ra8d2")) {
        return .{
            .id = "ek-ra8d2",
            .device = "R7KA8D2KF_CPU0",
            .cpuid = 0x411F_D231,
            .part = .{},
            .flash_base = 0x0200_0000,
            .flash_size = 0x0010_0000,
            .option_regions = &ra8d2_options,
        };
    }
    const profile = try board_profile.find(id);
    const swd = profile.swd orelse return error.UnsupportedBoard;
    const fw = profile.flash_window orelse return error.UnsupportedBoard;
    const opt: []const memprobe.AddrRange = if (std.mem.eql(u8, id, "fpb-ra8e1"))
        &ra8e1_options
    else if (std.mem.eql(u8, id, "fpb-ra4t1"))
        &ra4t1_options
    else
        &.{};
    const part: commander.PartSpec = if (swd.part_readback) |pr|
        .{ .addr = pr.address, .expected = pr.expected_ascii }
    else
        .{};
    return .{
        .id = profile.id,
        .device = swd.jlink_device,
        .cpuid = swd.cpuid,
        .part = part,
        .flash_base = fw.base,
        .flash_size = fw.size,
        .option_regions = opt,
    };
}

const RawFlags = struct {
    board: ?[]const u8 = null,
    serial: ?u64 = null,
    elf: ?[]const u8 = null,
    symbol: ?[]const u8 = null,
    min_advance: u32 = 5,
    seconds: u32 = 3,
    failure_symbol: ?[]const u8 = null,
    max_failure_advance: u32 = 0,
    probe: ?[]const u8 = null,
    jlink: ?[]const u8 = null,
    lease_hook: ?[]const u8 = null,
    lease_token: ?[]const u8 = null,
};

pub fn parseArgs(argv: []const []const u8) !?Options {
    if (argv.len < 3 or !std.mem.eql(u8, argv[1], "hil") or !std.mem.eql(u8, argv[2], "memprobe")) {
        return error.BadArguments;
    }
    var raw: RawFlags = .{};
    var i: usize = 3;
    while (i < argv.len) {
        const flag = argv[i];
        if (std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h")) return null;
        if (i + 1 >= argv.len) return error.BadArguments;
        try applyFlag(&raw, flag, argv[i + 1]);
        i += 2;
    }
    if (raw.seconds == 0 or raw.seconds > 300) return error.BadArguments;
    return .{
        .board = raw.board orelse return error.BadArguments,
        .serial = raw.serial orelse return error.BadArguments,
        .elf = raw.elf orelse return error.BadArguments,
        .symbol = raw.symbol orelse return error.BadArguments,
        .min_advance = raw.min_advance,
        .seconds = raw.seconds,
        .failure_symbol = raw.failure_symbol,
        .max_failure_advance = raw.max_failure_advance,
        .probe = raw.probe,
        .jlink = raw.jlink,
        .lease_hook = raw.lease_hook,
        .lease_token = raw.lease_token,
    };
}

fn applyFlag(raw: *RawFlags, flag: []const u8, val: []const u8) !void {
    const string_flags = [_]struct { name: []const u8, slot: *?[]const u8 }{
        .{ .name = "--board", .slot = &raw.board },
        .{ .name = "--elf", .slot = &raw.elf },
        .{ .name = "--symbol", .slot = &raw.symbol },
        .{ .name = "--failure-symbol", .slot = &raw.failure_symbol },
        .{ .name = "--probe", .slot = &raw.probe },
        .{ .name = "--jlink", .slot = &raw.jlink },
    };
    for (string_flags) |entry| {
        if (std.mem.eql(u8, flag, entry.name)) {
            entry.slot.* = val;
            return;
        }
    }
    return applyExtraFlag(raw, flag, val);
}

fn applyExtraFlag(raw: *RawFlags, flag: []const u8, val: []const u8) !void {
    if (std.mem.eql(u8, flag, "--serial")) {
        raw.serial = try emu_list.serialOf(val);
    } else if (std.mem.eql(u8, flag, "--min-advance")) {
        raw.min_advance = std.fmt.parseInt(u32, val, 10) catch return error.BadArguments;
    } else if (std.mem.eql(u8, flag, "--seconds")) {
        raw.seconds = std.fmt.parseInt(u32, val, 10) catch return error.BadArguments;
    } else if (std.mem.eql(u8, flag, "--max-failure-advance")) {
        raw.max_failure_advance = std.fmt.parseInt(u32, val, 10) catch return error.BadArguments;
    } else {
        return applyLeaseFlag(raw, flag, val);
    }
}

fn applyLeaseFlag(raw: *RawFlags, flag: []const u8, val: []const u8) !void {
    if (val.len == 0) return error.BadArguments;
    if (std.mem.eql(u8, flag, "--lease-hook")) {
        raw.lease_hook = val;
    } else if (std.mem.eql(u8, flag, "--lease-token")) {
        raw.lease_token = val;
    } else {
        return error.BadArguments;
    }
}

fn resolveProbeProgram(opts: Options, env: *const std.process.Environ.Map) []const u8 {
    return opts.probe orelse opts.jlink orelse nonEmptyEnv(env, "RA8_PROBE") orelse commander.defaultProgram();
}

fn resolveLease(opts: Options, env: *const std.process.Environ.Map) LeaseConfig {
    return .{
        .hook = opts.lease_hook orelse nonEmptyEnv(env, "RA8_LEASE_HOOK"),
        .token = opts.lease_token orelse nonEmptyEnv(env, "RA8_LEASE_TOKEN"),
    };
}

fn nonEmptyEnv(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const val = env.get(name) orelse return null;
    return if (val.len != 0) val else null;
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const maybe = parseArgs(argv) catch {
        try std.Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    };
    const opts = maybe orelse {
        try std.Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    };
    return execute(allocator, io, env, opts) catch |err| {
        std.debug.print("hil memprobe: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: Options,
) !u8 {
    const spec = try resolveBoard(opts.board);
    const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(io, opts.elf, allocator, .limited(elf_image.max_elf_bytes));
    defer allocator.free(elf_bytes);

    const image = try elf.Image.init(elf_bytes);
    const primary_sym = symbols.symbolOf(image, opts.symbol) orelse return error.SymbolNotFound;
    var fail_probe: ?memprobe.FailureProbe = null;
    if (opts.failure_symbol) |fail_name| {
        const fail_sym = symbols.symbolOf(image, fail_name) orelse return error.FailureSymbolNotFound;
        fail_probe = .{ .name = fail_name, .addr = fail_sym.value, .max_advance = opts.max_failure_advance };
    }

    const scratch = try makeScratchDir(allocator, io, env);
    defer removeScratchDir(allocator, io, scratch);

    const prog = resolveProbeProgram(opts, env);
    const tool: commander.Tool = .{ .program = prog, .scratch = scratch, .timeout_ms = 45_000 };
    const text = try allocator.alloc(u8, 65536);
    defer allocator.free(text);

    const lease = resolveLease(opts, env);
    var serial_buf: [20]u8 = undefined;
    const serial_str = emu_list.format(opts.serial, &serial_buf);
    var lease_held = false;
    defer releaseLeaseIfHeld(allocator, io, env, lease, spec.id, serial_str, &lease_held);
    if (lease.hook) |hook| {
        try runLeaseHook(allocator, io, env, hook, "acquire", spec.id, serial_str, lease.token);
        lease_held = true;
    }

    const outcome = try memprobe.run(io, tool, .{
        .serial = opts.serial,
        .device = spec.device,
        .cpuid = spec.cpuid,
        .part = spec.part,
        .flash_base = spec.flash_base,
        .flash_size = spec.flash_size,
        .option_regions = spec.option_regions,
        .elf = elf_bytes,
        .symbol_name = opts.symbol,
        .symbol_addr = primary_sym.value,
        .min_advance = opts.min_advance,
        .seconds = opts.seconds,
        .failure = fail_probe,
    }, text);

    try writeReceiptJson(io, spec, opts, primary_sym.value, outcome);
    return 0;
}

const Receipt = struct {
    status: []const u8,
    board: []const u8,
    serial: u64,
    cpuid: u32,
    elf_sha256: []const u8,
    symbol: []const u8,
    addr: u32,
    before: u32,
    after: u32,
    delta: u32,
    min_advance: u32,
    flashed_segments: usize,
    skipped_option_segments: usize,
};

fn writeReceiptJson(
    io: std.Io,
    spec: BoardSpec,
    opts: Options,
    addr: u32,
    outcome: memprobe.Outcome,
) !void {
    const receipt: Receipt = .{
        .status = "PASS",
        .board = spec.id,
        .serial = outcome.identity.serial,
        .cpuid = outcome.identity.cpuid,
        .elf_sha256 = &outcome.elf_sha256,
        .symbol = opts.symbol,
        .addr = addr,
        .before = outcome.before,
        .after = outcome.after,
        .delta = outcome.delta,
        .min_advance = opts.min_advance,
        .flashed_segments = outcome.flashed_segments,
        .skipped_option_segments = outcome.skipped_option_segments,
    };
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buf);
    try std.json.Stringify.value(receipt, .{}, &out.interface);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

fn makeScratchDir(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]u8 {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const id = std.mem.readInt(u64, &nonce, .little);
    const name = try std.fmt.allocPrint(allocator, "ra8-hil-{x}", .{id});
    defer allocator.free(name);
    const base = if (builtin.os.tag == .windows)
        env.get("TMP") orelse env.get("TEMP") orelse "."
    else
        env.get("TMPDIR") orelse "/tmp";
    const path = try std.fs.path.join(allocator, &.{ base, name });
    errdefer allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(io, path);
    return path;
}

fn removeScratchDir(allocator: std.mem.Allocator, io: std.Io, path: []u8) void {
    std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
        std.debug.print("hil memprobe: scratch cleanup failed ({s}): {s}\n", .{ path, @errorName(err) });
    };
    allocator.free(path);
}

fn releaseLeaseIfHeld(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    lease: LeaseConfig,
    board: []const u8,
    serial: []const u8,
    held: *bool,
) void {
    if (!held.*) return;
    held.* = false;
    const hook = lease.hook orelse return;
    runLeaseHook(allocator, io, env, hook, "release", board, serial, lease.token) catch |err| {
        std.debug.print("hil memprobe: lease release failed: {s}\n", .{@errorName(err)});
    };
}

pub fn runLeaseHook(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    hook: []const u8,
    verb: []const u8,
    board: []const u8,
    serial: []const u8,
    lease_token: ?[]const u8,
) !void {
    var child_env: ?std.process.Environ.Map = null;
    defer if (child_env) |*map| map.deinit();
    if (lease_token) |tok| {
        var cloned = try env.clone(allocator);
        errdefer cloned.deinit();
        try cloned.put("RA8_LEASE_TOKEN", tok);
        child_env = cloned;
    }
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ hook, verb, board, serial },
        .environ_map = if (child_env) |*map| map else env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (detail.len != 0) {
        std.debug.print("hil memprobe: lease hook {s} failed: {s}\n", .{ verb, detail });
    }
    return error.LeaseHookFailed;
}

test "hil memprobe parseArgs parses flags and handles help" {
    const argv = [_][]const u8{
        "ra8_emulator",
        "hil",
        "memprobe",
        "--board",
        "ek-ra8d2",
        "--serial",
        "001086567198",
        "--elf",
        "blink.elf",
        "--symbol",
        "g_blink_tick",
        "--min-advance",
        "5",
        "--seconds",
        "3",
        "--failure-symbol",
        "g_fail",
        "--max-failure-advance",
        "1",
    };
    const opts = (try parseArgs(&argv)).?;
    try std.testing.expectEqualStrings("ek-ra8d2", opts.board);
    try std.testing.expectEqual(@as(u64, 1086567198), opts.serial);
    try std.testing.expectEqualStrings("blink.elf", opts.elf);
    try std.testing.expectEqualStrings("g_blink_tick", opts.symbol);
    try std.testing.expectEqual(@as(u32, 5), opts.min_advance);
    try std.testing.expectEqual(@as(u32, 3), opts.seconds);
    try std.testing.expectEqualStrings("g_fail", opts.failure_symbol.?);
    try std.testing.expectEqual(@as(u32, 1), opts.max_failure_advance);

    const help_argv = [_][]const u8{ "ra8_emulator", "hil", "memprobe", "--help" };
    try std.testing.expect((try parseArgs(&help_argv)) == null);

    const missing_argv = [_][]const u8{ "ra8_emulator", "hil", "memprobe", "--board", "ek-ra8d2" };
    try std.testing.expectError(error.BadArguments, parseArgs(&missing_argv));
}

test "hil memprobe resolveBoard returns valid specs without changing board_profile" {
    const d2 = try resolveBoard("ek-ra8d2");
    try std.testing.expectEqualStrings("R7KA8D2KF_CPU0", d2.device);
    try std.testing.expectEqual(@as(u32, 0x411F_D231), d2.cpuid);
    try std.testing.expectEqual(@as(usize, 2), d2.option_regions.len);

    const e1 = try resolveBoard("fpb-ra8e1");
    try std.testing.expectEqualStrings("R7FA8E1AF", e1.device);
    try std.testing.expectEqual(@as(u32, 0x410F_D232), e1.cpuid);

    const t1 = try resolveBoard("fpb-ra4t1");
    try std.testing.expectEqualStrings("R7FA4T1BB", t1.device);
    try std.testing.expectEqual(@as(u32, 0x410F_D214), t1.cpuid);
}

test "hil memprobe parseArgs parses lease-hook and lease-token and resolveLease falls back to env" {
    const argv = [_][]const u8{
        "ra8_emulator",
        "hil",
        "memprobe",
        "--board",
        "ek-ra8d2",
        "--serial",
        "001086567198",
        "--elf",
        "blink.elf",
        "--symbol",
        "g_blink_tick",
        "--lease-hook",
        "/usr/local/bin/lease-hook",
        "--lease-token",
        "ek-ra8d2:001086567198:3:9999999999:" ++ "abababababababababababababababababababababababababababababababab",
    };
    const opts = (try parseArgs(&argv)).?;
    try std.testing.expectEqualStrings("/usr/local/bin/lease-hook", opts.lease_hook.?);
    try std.testing.expectEqualStrings(
        "ek-ra8d2:001086567198:3:9999999999:" ++ "abababababababababababababababababababababababababababababababab",
        opts.lease_token.?,
    );

    const empty_hook_argv = [_][]const u8{
        "ra8_emulator",
        "hil",
        "memprobe",
        "--board",
        "ek-ra8d2",
        "--serial",
        "001086567198",
        "--elf",
        "blink.elf",
        "--symbol",
        "g_blink_tick",
        "--lease-hook",
        "",
    };
    try std.testing.expectError(error.BadArguments, parseArgs(&empty_hook_argv));

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("RA8_LEASE_HOOK", "/env/hook");
    try env.put("RA8_LEASE_TOKEN", "env-tok");

    const from_cli = resolveLease(opts, &env);
    try std.testing.expectEqualStrings("/usr/local/bin/lease-hook", from_cli.hook.?);
    try std.testing.expectEqualStrings(
        "ek-ra8d2:001086567198:3:9999999999:" ++ "abababababababababababababababababababababababababababababababab",
        from_cli.token.?,
    );

    var no_flags_opts = opts;
    no_flags_opts.lease_hook = null;
    no_flags_opts.lease_token = null;
    const from_env = resolveLease(no_flags_opts, &env);
    try std.testing.expectEqualStrings("/env/hook", from_env.hook.?);
    try std.testing.expectEqualStrings("env-tok", from_env.token.?);
}

test "hil memprobe defaults to ra8_probe and honors --probe, --jlink, and RA8_PROBE" {
    const argv = [_][]const u8{
        "ra8_emulator", "hil",        "memprobe",                 "--board", "ek-ra8d2",
        "--serial",     "1086567198", "--elf",                    "b.elf",   "--symbol",
        "g_tick",       "--probe",    "/usr/local/bin/ra8_probe",
    };
    const opts = (try parseArgs(&argv)).?;
    try std.testing.expectEqualStrings("/usr/local/bin/ra8_probe", opts.probe.?);

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqualStrings("/usr/local/bin/ra8_probe", resolveProbeProgram(opts, &env));

    var base = opts;
    base.probe = null;
    try std.testing.expectEqualStrings(commander.defaultProgram(), resolveProbeProgram(base, &env));

    try env.put("RA8_PROBE", "/opt/ra8_probe");
    try std.testing.expectEqualStrings("/opt/ra8_probe", resolveProbeProgram(base, &env));

    base.jlink = "JLinkExe";
    try std.testing.expectEqualStrings("JLinkExe", resolveProbeProgram(base, &env));
}
