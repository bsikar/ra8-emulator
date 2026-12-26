//! CLI entrypoint for `ra8_emulator mcp` (Modes 1 & 2).
const bridge_mod = @import("bridge.zig");
const ra8_board = @import("ra8_board");
const ra8_rpc = @import("ra8_rpc");
const rpc_link = @import("rpc_link.zig");
const sandbox = @import("sandbox.zig");
const std = @import("std");
const ws_client = @import("ws_client.zig");

pub const usage =
    "usage: ra8_emulator mcp [--elf-root DIR] [--prompts-dir DIR] [--part NAME]\n" ++
    "       [--parts-dir DIR] [--sd-image PATH [--sd-writable]]\n" ++
    "       [--ram-budget BYTES] [--read-only] [--no-sandbox] [firmware.elf]\n" ++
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
    part: ?[]const u8 = null,
    parts_dir: ?[]const u8 = null,
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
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
    if (std.mem.eql(u8, arg, "--sd-writable")) {
        out.sd_writable = true;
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
    if (std.mem.eql(u8, arg, "--part") or std.mem.eql(u8, arg, "--board")) {
        out.part = try nextVal(argv, i);
        return false;
    }
    if (std.mem.eql(u8, arg, "--parts-dir")) {
        out.parts_dir = try nextVal(argv, i);
        return false;
    }
    if (std.mem.eql(u8, arg, "--sd-image")) {
        out.sd_image = try nextVal(argv, i);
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
    var i: usize = if (argv.len > 1 and std.mem.eql(u8, argv[1], "mcp")) 2 else 1;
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
    board_registry: ?*const ra8_board.registry.BoardRegistry = null,
};

/// Convert a `*const BoardRegistry` (or custom prepare-adapter pointer) into `RunHooks`.
pub fn registryHooks(registry: anytype) RunHooks {
    const RegPtr = @TypeOf(registry);
    if (@typeInfo(RegPtr) == .pointer and @typeInfo(RegPtr).pointer.child == ra8_board.registry.BoardRegistry) {
        return .{ .board_registry = registry };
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
    return .{
        .prepare_ctx = @ptrCast(@constCast(registry)),
        .prepare_fn = Adapter.prepare,
    };
}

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
    const code = try runWithHooks(gpa, io, &empty_env, argv, registryHooks(registry));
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

    var loaded_parts: ?ra8_rpc.parts_dir.Loaded = if (parsed.parts_dir) |dir|
        try ra8_rpc.parts_dir.load(gpa, io, dir)
    else
        null;
    defer if (loaded_parts) |*l| l.deinit(gpa);

    const resolved = ra8_rpc.parts_dir.resolveStartup(
        parsed.part,
        parsed.sd_image,
        parsed.sd_writable,
        if (loaded_parts) |*l| l else null,
        hooks.board_registry,
    );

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
        .board_registry = hooks.board_registry,
        .initial_part = resolved.part,
        .sdhi = resolved.sdhi,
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

    const m3 = try parse(&.{
        "ra8_emulator", "mcp", "--parts-dir", "parts", "--sd-image", "sd.img", "--sd-writable",
    });
    try std.testing.expectEqualStrings("parts", m3.parts_dir.?);
    try std.testing.expectEqualStrings("sd.img", m3.sd_image.?);
    try std.testing.expect(m3.sd_writable);
}

test "registryHooks wires custom BoardRegistry into MCP Bridge and resolves custom parts" {
    const CustomPart = ra8_board.custom_part.CustomPart;
    const MountHooks = struct {
        var mounted_count: u32 = 0;
        fn mount(_: ?*anyopaque, _: std.mem.Allocator, _: *ra8_board.custom_part.MountHost) anyerror!*anyopaque {
            mounted_count += 1;
            return @ptrFromInt(0x1000);
        }
    };
    const vtable: ra8_board.custom_part.VTable = .{ .mountFn = MountHooks.mount };
    const part: CustomPart = .{
        .name = "custom_mcp_board",
        .label = "Custom MCP Test Board",
        .base_mcu = "ra8p1",
        .vtable = &vtable,
    };
    var reg = ra8_board.registry.BoardRegistry.init();
    try reg.register(&part);

    const hooks = registryHooks(&reg);
    try std.testing.expectEqual(@as(?*const ra8_board.registry.BoardRegistry, &reg), hooks.board_registry);

    const parsed = try parse(&.{ "custom-mcp", "--part", "custom_mcp_board", "--no-sandbox" });
    try std.testing.expectEqualStrings("custom_mcp_board", parsed.part.?);

    const br = try bridge_mod.Bridge.init(std.testing.allocator, std.testing.io, .{
        .mode = .loopback,
        .apply_sandbox = false,
        .board_registry = hooks.board_registry,
        .initial_part = parsed.part,
    });
    defer br.deinit();

    const lifecycle = @import("ra8_rpc").session.lifecycle;
    const st = try br.link.call(lifecycle.Status, struct {}, .session_status, .{});
    try std.testing.expectEqualStrings("custom_mcp_board", st.machine);

    _ = try br.link.call(@import("ra8_rpc").session.rpc.Ack, lifecycle.Configure, .session_configure, .{
        .machine = "ra8d2",
        .profile = "",
    });
    const st_builtin = try br.link.call(lifecycle.Status, struct {}, .session_status, .{});
    try std.testing.expectEqualStrings("ra8d2", st_builtin.machine);

    _ = try br.link.call(@import("ra8_rpc").session.rpc.Ack, lifecycle.Configure, .session_configure, .{
        .machine = "custom_mcp_board",
        .profile = "",
    });
    const st_custom = try br.link.call(lifecycle.Status, struct {}, .session_status, .{});
    try std.testing.expectEqualStrings("custom_mcp_board", st_custom.machine);
}

test "parts_dir.resolveStartup binds manifest board name and sd_image into MCP Bridge" {
    const gpa = std.testing.allocator;
    const CustomPart = ra8_board.custom_part.CustomPart;
    const Hooks = struct {
        fn mount(_: ?*anyopaque, _: std.mem.Allocator, _: *ra8_board.custom_part.MountHost) anyerror!*anyopaque {
            return @ptrFromInt(0x1000);
        }
    };
    const vt: ra8_board.custom_part.VTable = .{ .mountFn = Hooks.mount };
    const spec: CustomPart = .{
        .name = "manifest-mcp-board",
        .label = "Manifest MCP Board",
        .base_mcu = "ra8p1",
        .vtable = &vt,
    };
    var reg = ra8_board.registry.BoardRegistry.init();
    try reg.register(&spec);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "parts.toml",
        .data =
        \\[board]
        \\name = "manifest-mcp-board"
        \\base_mcu = "ra8p1"
        \\sd_image = "disk.img"
        \\sd_writable = true
        ,
    });
    const dir_abs = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(dir_abs);

    var loaded = try ra8_rpc.parts_dir.load(gpa, std.testing.io, dir_abs);
    defer loaded.deinit(gpa);
    const resolved = ra8_rpc.parts_dir.resolveStartup(null, null, false, &loaded, &reg);
    try std.testing.expectEqualStrings("manifest-mcp-board", resolved.part.?);
    try std.testing.expect(resolved.sdhi.writable);
    try std.testing.expect(std.mem.endsWith(u8, resolved.sdhi.image.?, "disk.img"));

    const br = try bridge_mod.Bridge.init(gpa, std.testing.io, .{
        .mode = .loopback,
        .apply_sandbox = false,
        .board_registry = &reg,
        .initial_part = resolved.part,
    });
    defer br.deinit();
    const lifecycle = @import("ra8_rpc").session.lifecycle;
    const st = try br.link.call(lifecycle.Status, struct {}, .session_status, .{});
    try std.testing.expectEqualStrings("manifest-mcp-board", st.machine);
}
