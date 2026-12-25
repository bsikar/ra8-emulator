//! `ra8_emulator serve` (RA8EMU-737, RA8EMU-736): a headless session server.
//!
//! It opens the ELF through served_setup and answers session RPC
//! frames on stdin/stdout (--stdio) or on one socket client at a time
//! (--listen). Frames are the only thing written to stdout; complaints go
//! to stderr.
const builtin = @import("builtin");
const std = @import("std");

const artifact_service = @import("ra8_rpc").artifacts.service;
const bindings = @import("bindings.zig");
const card_setup = @import("../card/setup.zig");
const custodian_flags = @import("../custodian_flags.zig");
const discovery = @import("discovery.zig");
const elf = @import("ra8_board").image.elf;
const flag_parser = @import("flags.zig");
const listen = @import("listen.zig");
const Listener = @import("ra8_rpc").host_listener.Listener;
const loop = @import("loop.zig");
const machine_mod = @import("ra8_chip").core.machine;
const mcp_http = @import("mcp_http.zig");
const served_camera = @import("ra8_rpc").served_camera;
const served_setup = @import("ra8_rpc").served_setup;
const service_run = @import("service_run.zig");
const source_spec = @import("ra8_host").camera.source_spec;
const targets = @import("targets.zig");
const usbip_run = @import("ra8_usbip").exported.run;
const Workbench = @import("workbench.zig").Workbench;

pub const usage =
    "usage: ra8_emulator serve [--discover] [--profile-folded] [--cpu1 CPU1.elf] --stdio " ++
    "[firmware.elf]\n" ++
    "       ra8_emulator serve [--discover] [--profile-folded] [--cpu1 CPU1.elf] " ++
    "[--allow-state-files] --listen unix:PATH|tcp:[HOST]:PORT [firmware.elf]\n" ++
    "       --discover publishes per-user RPC/GDB discovery for ctl and IDE clients\n" ++
    "       --profile-folded samples each core's call stacks for `ctl folded`\n" ++
    "       --cpu1 brings CPU1 up from its own image, parked until it is run\n" ++
    "       --sd-dir DIR and --app FILE.fwapp[=MODULE.elf] (repeatable) fill the " ++
    "SDHI card, as for a run\n" ++
    "       --allow-state-files lets snapshot and restore run on a non-loopback " ++
    "listener\n" ++
    "       --targets FILE enables operator-owned target bindings (incompatible with artifact replacement)\n" ++
    "       --custodian-url URL configures the bench custodian for managed targets\n" ++
    "       --artifacts-root DIR enables bounded bundle export/import over RPC and WebSocket\n" ++
    "       --workspace DIR enables rooted workbench file operations for connected " ++
    "clients\n" ++
    "       --build-zig ABSOLUTE_PATH enables backend Zig builds in that workspace " ++
    "(trusted projects only)\n" ++
    "       --build-toolchain-cache ABS uses a verified managed compiler, without downloading\n" ++
    "       --history DIR puts the session's persistent history in DIR; --history " ++
    "off keeps it RAM only\n" ++
    "       --kept preserves the session on disk after exit (with --history DIR)\n" ++
    "       --checkpoint-every N writes a closed-round checkpoint every N rounds " ++
    "(default 64)\n" ++
    "       --history-budget BYTES caps the served session's history share (with " ++
    "--history DIR; minimum 128 MiB)\n" ++
    "       --frame-hz N caps the frame tap at N captures per host second (0 " ++
    "captures every change; default 60)\n" ++
    "       --ram-budget BYTES caps the RAM-only history's share (with --history " ++
    "off; minimum 128 MiB)\n" ++
    "       --camera-source KIND[:ARG] and --allow-webcam select camera; " ++
    "--token/--auth-token TOKEN sets bearer auth (required on non-loopback --listen)\n";

const Where = flag_parser.Where;
const Asked = struct {
    targets: ?[]const u8 = null,
    custodian: custodian_flags.Args = .{},
    artifacts_root: ?[]const u8 = null,
    build_zig: ?[]const u8 = null,
    build_toolchain_cache: ?[]const u8 = null,
    where: Where,
    elf: ?[]const u8,
    discover: bool = false,
    folded: bool = false,
    cpu1: ?[]const u8 = null,
    machine: ?*const machine_mod.Machine = null,
    sdhi: card_setup.Sdhi = .{},
    allow_state_files: bool = false,
    allow_shell: bool = false,
    auth_token: ?[]const u8 = null,
    history: ?[]const u8 = null,
    history_off: bool = false,
    checkpoint_every: u32 = 64,
    history_budget: ?u64 = null,
    ram_budget: ?u64 = null,
    kept: bool = false,
    reopen: ?[]const u8 = null,
    frame_hz: ?u32 = null,
    usbip: ?u16 = null,
    camera: ?source_spec.Spec = null,
    allow_webcam: bool = false,
    workspace: ?[]const u8 = null,
};

/// Samples taken one every this many instructions under --profile-folded.
pub const fold_every: u32 = 1000;

/// The transport and image `argv` asks for, or null for a malformed line.
/// Options and transport flags may appear in any order, each at most once.
pub fn parse(argv: []const []const u8) ?Asked {
    return parseWithCatalog(argv, &machine_mod.catalog.all);
}

/// `parse`, with `--part` and `--device` naming a machine in `machines`.
pub fn parseWithCatalog(argv: []const []const u8, machines: []const *const machine_mod.Machine) ?Asked {
    if (argv.len < 2) return null;
    var flags: flag_parser.ParsedFlags = .{ .catalog = machines };
    var at: usize = 2;
    while (at < argv.len) : (at += 1) {
        switch (flag_parser.parseFlag(&flags, argv, &at)) {
            .taken => {},
            .bad => return null,
            .stop => {
                const arg = argv[at];
                if (arg.len == 0 or arg[0] == '-' or flags.elf != null) return null;
                flags.elf = arg;
            },
        }
    }
    const where = flags.where orelse return null;
    var asked: Asked = .{
        .where = where,
        .elf = flags.elf,
        .targets = flags.targets,
        .custodian = flags.custodian,
        .folded = flags.folded,
        .discover = flags.discover,
        .workspace = flags.workspace,
        .build_zig = flags.build_zig,
        .build_toolchain_cache = flags.build_toolchain_cache,
        .artifacts_root = flags.artifacts_root,
        .allow_state_files = flags.allow_state,
        .allow_shell = flags.allow_shell,
        .auth_token = flags.auth_token,
        .history = flags.history_root,
        .history_off = flags.history_off,
        .history_budget = flags.history_budget,
        .ram_budget = flags.ram_budget,
        .checkpoint_every = flags.checkpoint_every,
        .cpu1 = flags.cpu1,
        .machine = flags.machine,
        .sdhi = flags.sdhi,
        .kept = flags.kept,
        .reopen = flags.reopen,
        .frame_hz = flags.frame_hz,
        .usbip = flags.usbip,
        .allow_webcam = flags.allow_webcam,
    };
    if (flags.camera) |cam| {
        var c = cam;
        c.allow_webcam = flags.allow_webcam;
        asked.camera = c;
    }
    if (asked.elf == null and (asked.discover or asked.reopen != null)) return null;
    if (!coresAllowed(asked)) return null;
    return if (consistent(asked)) asked else null;
}

fn coresAllowed(asked: Asked) bool {
    if (asked.cpu1 == null) return true;
    const m = asked.machine orelse return true;
    return m.hasSecond();
}

/// Whether the history options make sense together.
fn consistent(asked: Asked) bool {
    if (!asked.custodian.consistent()) return false;
    if (asked.history_budget != null and asked.history == null) return false;
    if (asked.kept and asked.history == null) return false;
    if (asked.reopen != null and (asked.history == null or asked.kept)) return false;
    return asked.ram_budget == null or asked.history_off;
}

/// Verify bearer auth is configured whenever `--listen` binds non-loopback (RA8EMU-1496).
pub fn requireAuthToken(where: Where, auth_token: ?[]const u8) error{AuthTokenRequired}!void {
    if (where == .listen) try listen.requireAuth(where.listen, auth_token);
}

fn parseAndCheckAuth(argv: []const []const u8) ?Asked {
    const asked = parse(argv) orelse {
        std.debug.print("{s}", .{usage});
        return null;
    };
    requireAuthToken(asked.where, asked.auth_token) catch {
        std.debug.print("serve: non-loopback --listen requires bearer authentication; pass --token TOKEN\n", .{});
        return null;
    };
    return asked;
}

/// Serve `argv` (`ra8_emulator serve ...`) and return the exit code.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    if (mcp_http.isMcpHttpArgv(argv)) return mcp_http.run(allocator, io, env, argv);
    const asked = parseAndCheckAuth(argv) orelse return 2;
    if (usesService(asked)) {
        return service_run.run(allocator, io, env, asked, historyOptions(asked), attachRuntime);
    }
    var bridges = std.heap.ArenaAllocator.init(allocator);
    defer bridges.deinit();
    var setup: served_setup.Served = undefined;
    const history_opts = historyOptions(asked);
    setup.openInputs(
        allocator,
        io,
        asked.elf.?,
        null,
        history_opts,
        if (asked.cpu1) |path| .{ .path = path } else null,
        .{ .card = asked.sdhi, .machine = asked.machine },
    ) catch |err| {
        std.debug.print("serve: cannot open {s}: {s}\n", .{ asked.elf.?, @errorName(err) });
        return 1;
    };
    var service: ?*artifact_service.Service = null;
    defer if (service) |owner| {
        owner.close() catch |err| std.log.err("serve: artifact cleanup failed: {s}", .{@errorName(err)});
    } else setup.deinit();
    var inventory: targets.Inventory = .{};
    defer inventory.close();
    if (!bindInventory(&inventory, allocator, io, env, asked, &setup)) return 1;
    var workbench: Workbench = .{};
    if (!openWorkbench(&workbench, allocator, io, env, asked)) return 1;
    defer workbench.close();
    workbench.bind(&setup.context);
    defer workbench.unbind(&activeSetup(service, &setup).context);
    if (!attachRuntime(&setup, asked, bridges.allocator(), io)) return 1;
    var imported: bindings.Bindings = .{
        .workbench = &workbench,
        .folded = asked.folded,
        .allow_state = setup.context.state != null,
    };
    if (asked.artifacts_root) |path| {
        service = try artifact_service.Service.open(allocator, io, &setup, path, .{
            .enabled = imported.allow_state,
            .context = &imported,
            .prepareFn = bindings.Bindings.prepare,
        });
    }
    serveWithDiscovery(allocator, io, env, asked, &setup, service) catch |err| {
        std.debug.print("serve: {s}\n", .{@errorName(err)});
        return 1;
    };
    const active = activeSetup(service, &setup);
    active.flushHistory() catch |err| {
        std.debug.print("serve: cannot flush history: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn activeSetup(svc: ?*artifact_service.Service, fallback: *served_setup.Served) *served_setup.Served {
    return if (svc) |owner| owner.active.? else fallback;
}
fn bindInventory(
    inventory: *targets.Inventory,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    asked: Asked,
    setup: *served_setup.Served,
) bool {
    if (asked.targets != null) {
        inventory.attachCustodian(allocator, io, asked.custodian, env) catch |err| {
            std.debug.print("serve: custodian: {s}\n", .{@errorName(err)});
            return false;
        };
    }
    inventory.bind(allocator, io, asked.targets, &setup.context) catch |err| {
        std.debug.print("serve: target bindings: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn openWorkbench(
    wb: *Workbench,
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    a: Asked,
) bool {
    const allow = if (a.where == .listen) listen.allowsState(a.where.listen, a.allow_state_files) else true;
    wb.openManaged(gpa, io, env, a.workspace, a.build_zig, a.build_toolchain_cache, allow) catch |err| {
        std.debug.print("serve: cannot open workbench: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn usesService(asked: Asked) bool {
    return !asked.discover and asked.reopen == null;
}

fn attachRuntime(
    setup: *served_setup.Served,
    asked: Asked,
    arena: std.mem.Allocator,
    io: std.Io,
) bool {
    if (!attachDevices(setup, asked, arena, io)) return false;
    bindings.debugger(setup);
    setup.startWorker() catch |err| {
        std.debug.print("serve: cannot start execution worker: {s}\n", .{@errorName(err)});
        return false;
    };
    if (asked.folded) setup.sampleStacks(fold_every) catch |err| {
        std.debug.print("serve: cannot sample stacks: {s}\n", .{@errorName(err)});
        return false;
    };
    restrictStateFiles(setup, asked);
    return true;
}

fn serveWithDiscovery(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    asked: Asked,
    setup: *served_setup.Served,
    service: ?*artifact_service.Service,
) !void {
    if (asked.discover) listen.catchStops();
    var hosted = if (asked.discover)
        try discovery.open(allocator, io, env, asked.elf.?, setup.context.session.?)
    else
        null;
    defer if (hosted) |*listener| listener.deinit();
    try answer(io, asked, setup, service, if (hosted) |*listener| listener else null);
}

fn attachDevices(setup: *served_setup.Served, asked: Asked, allocator: std.mem.Allocator, io: std.Io) bool {
    if (asked.camera) |cam| {
        served_camera.set(setup, cam) catch |err| {
            std.debug.print("serve: cannot open camera source: {s}\n", .{@errorName(err)});
            return false;
        };
    }
    if (asked.usbip) |port| {
        usbip_run.install(&setup.owner.board().usb, allocator, io, port) catch |err| {
            std.debug.print("serve: cannot export the FS device: {s}\n", .{@errorName(err)});
            return false;
        };
        setup.attachUsbip() catch |err| {
            std.debug.print("serve: cannot record the USB/IP bridge: {s}\n", .{@errorName(err)});
            return false;
        };
    }
    return true;
}

fn restrictStateFiles(setup: *served_setup.Served, asked: Asked) void {
    // Snapshot and restore stay off a non-loopback TCP listener unless the
    // operator asked for them there (RA8EMU-1175): a network peer could
    // otherwise overwrite or read files as the serving user.
    switch (asked.where) {
        .listen => |spec| if (!listen.allowsState(spec, asked.allow_state_files)) {
            setup.context.state = null;
            std.debug.print(
                "serve: snapshot and restore are off on a non-loopback listener; pass " ++
                    "--allow-state-files to keep them\n",
                .{},
            );
        },
        .stdio => {},
    }
}

fn historyOptions(asked: Asked) ?served_setup.HistoryOpts {
    return if (asked.history) |root|
        .{
            .root = root,
            .checkpoint_every = asked.checkpoint_every,
            .budget = asked.history_budget,
            .kept = asked.kept,
            .reopen = asked.reopen,
            .frame_hz = asked.frame_hz,
        }
    else if (asked.history_off)
        .{ .checkpoint_every = asked.checkpoint_every, .ram_budget = asked.ram_budget, .frame_hz = asked.frame_hz }
    else
        null;
}

fn answer(io: std.Io, asked: Asked, setup: *served_setup.Served, svc: ?*artifact_service.Service, l: ?*Listener) !void {
    const buffers: loop.Buffers = .{ .rx = setup.rx, .tx = setup.tx, .listener = l };
    return if (svc) |owner| switch (asked.where) {
        .stdio => loop.answerStdioManaged(io, owner),
        .listen => |spec| listen.serveManaged(io, spec, owner, asked.auth_token),
    } else switch (asked.where) {
        .stdio => loop.answerStdio(io, &setup.context, buffers),
        .listen => |spec| listen.serve(io, spec, &setup.context, buffers, asked.auth_token),
    };
}

test "backend builds require an explicit absolute compiler and compose without initial workspace" {
    const compiler = if (builtin.os.tag == .windows) "C:/tools/zig.exe" else "/tools/zig";
    const without_ws = parse(&.{ "ra8", "serve", "--build-zig", compiler, "--stdio", "fw.elf" }).?;
    try std.testing.expectEqualStrings(compiler, without_ws.build_zig.?);
    try std.testing.expectEqual(@as(?[]const u8, null), without_ws.workspace);
    try std.testing.expect(parse(&.{
        "ra8",
        "serve",
        "--workspace",
        ".",
        "--build-zig",
        "zig",
        "--stdio",
        "fw.elf",
    }) == null);
    const enabled = parse(&.{ "ra8", "serve", "--build-zig", compiler, "--workspace", ".", "--stdio", "fw.elf" }).?;
    try std.testing.expectEqualStrings(compiler, enabled.build_zig.?);
    if (builtin.os.tag == .windows) {
        try std.testing.expect(parse(&.{
            "ra8",
            "serve",
            "--workspace",
            ".",
            "--build-zig",
            "\\tools\\zig.exe",
            "--stdio",
            "fw.elf",
        }) == null);
    }
}

test "serve workspace access requires one explicit nonempty root" {
    const plain = parse(&.{ "ra8", "serve", "--stdio", "firmware.elf" }).?;
    try std.testing.expectEqual(@as(?[]const u8, null), plain.workspace);
    const enabled = parse(&.{ "ra8", "serve", "--workspace", "project with spaces", "--stdio", "firmware.elf" }).?;
    try std.testing.expectEqualStrings("project with spaces", enabled.workspace.?);
    try std.testing.expectEqualStrings("firmware.elf", enabled.elf.?);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--workspace", "", "--stdio", "fw.elf" }) == null);
    try std.testing.expect(parse(&.{
        "ra8",
        "serve",
        "--workspace",
        "one",
        "--workspace",
        "two",
        "--stdio",
        "fw.elf",
    }) == null);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--workspace" }) == null);
}

test "artifact serving requires one explicit nonempty spool root" {
    const plain = parse(&.{ "ra8", "serve", "--stdio", "fw.elf" }).?;
    try std.testing.expect(plain.artifacts_root == null);
    const enabled = parse(&.{ "ra8", "serve", "--artifacts-root", "bundle cache", "--stdio", "fw.elf" }).?;
    try std.testing.expectEqualStrings("bundle cache", enabled.artifacts_root.?);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--artifacts-root", "", "--stdio", "fw.elf" }) == null);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--artifacts-root" }) == null);
    const duplicate = &.{ "ra8", "serve", "--artifacts-root", "one", "--artifacts-root", "two", "--stdio", "fw.elf" };
    try std.testing.expect(parse(duplicate) == null);
}

test "serve takes a machine from the catalog and refuses --cpu1 on a single-core one" {
    const single: machine_mod.Machine = .{
        .name = "single-m33",
        .label = "SINGLE-M33",
        .cores = .{ .primary = machine_mod.core.cortexM33(.{ .security = false, .fpu = .single, .systicks = 1 }) },
        .part = .ra8d2,
    };
    const list = [_]*const machine_mod.Machine{ &machine_mod.catalog.ra8d2, &single };
    const picked = parseWithCatalog(&.{ "ra8", "serve", "--part", "single-m33", "--stdio", "fw.elf" }, &list).?;
    try std.testing.expectEqual(&single, picked.machine.?);
    const absent = &.{ "ra8", "serve", "--part", "single-m33", "--cpu1", "c.elf", "--stdio", "fw.elf" };
    try std.testing.expect(parseWithCatalog(absent, &list) == null);
    const dual_line = &.{ "ra8", "serve", "--device", "ra8d2", "--cpu1", "c.elf", "--stdio", "fw.elf" };
    const dual = parseWithCatalog(dual_line, &list).?;
    try std.testing.expectEqualStrings("c.elf", dual.cpu1.?);
    const shipped_only = &.{ "ra8", "serve", "--part", "ra8p1", "--stdio", "fw.elf" };
    try std.testing.expect(parseWithCatalog(shipped_only, &list) == null);
    const shipped = parse(&.{ "ra8", "serve", "--part", "ra8p1", "--stdio", "fw.elf" }).?;
    try std.testing.expectEqual(&machine_mod.catalog.ra8p1, shipped.machine.?);
}

test "serve accepts an idle listener without startup firmware" {
    try std.testing.expect(parse(&.{ "ra8", "serve", "--listen", "tcp:127.0.0.1:4567" }) != null);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--stdio" }) != null);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--discover", "--stdio" }) == null);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--artifacts-root", ".", "--stdio" }) != null);
}

test "serve composes unified IDE daemon flags together and without a startup ELF" {
    const compiler = if (builtin.os.tag == .windows) "C:/tools/zig.exe" else "/tools/zig";
    const parsed = parse(&.{
        "ra8",              "serve",  "--listen",  "tcp:127.0.0.1:4567",
        "--build-zig",      compiler, "--targets", "bindings.json",
        "--artifacts-root", "spool",  "--history", "hist",
        "--profile-folded",
    }).?;
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.elf);
    try std.testing.expectEqualStrings(compiler, parsed.build_zig.?);
    try std.testing.expectEqualStrings("bindings.json", parsed.targets.?);
    try std.testing.expectEqualStrings("spool", parsed.artifacts_root.?);
    try std.testing.expectEqualStrings("hist", parsed.history.?);
    try std.testing.expect(parsed.folded);

    const with_shell = parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--allow-shell", "--auth-token", "tok123",
    }).?;
    try std.testing.expect(with_shell.allow_shell);
    try std.testing.expectEqualStrings("tok123", with_shell.auth_token.?);
}

test "serve accepts --workspace and --listen and other options in any order" {
    const listen_first = parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--workspace", "/tmp/ws",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", listen_first.workspace.?);
    try std.testing.expect(listen_first.where == .listen);
    try std.testing.expect(listen_first.elf == null);

    const workspace_first = parse(&.{
        "ra8", "serve", "--workspace", "/tmp/ws", "--listen", "tcp:127.0.0.1:4567",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", workspace_first.workspace.?);
    try std.testing.expect(workspace_first.where == .listen);

    const interleaved = parse(&.{
        "ra8",     "serve",     "--listen", "unix:/tmp/sock", "fw.elf", "--workspace",
        "/tmp/ws", "--history", "off",      "--part",         "ra8d2",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", interleaved.workspace.?);
    try std.testing.expectEqualStrings("fw.elf", interleaved.elf.?);
    try std.testing.expect(interleaved.history_off);
    try std.testing.expect(interleaved.where == .listen);

    const stdio_first = parse(&.{
        "ra8", "serve", "--stdio", "--workspace", "/tmp/ws", "fw.elf",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", stdio_first.workspace.?);
    try std.testing.expectEqualStrings("fw.elf", stdio_first.elf.?);
    try std.testing.expect(stdio_first.where == .stdio);

    try std.testing.expect(parse(&.{ "ra8", "serve", "--stdio", "--listen", "tcp:127.0.0.1:4567" }) == null);
    try std.testing.expect(parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--listen", "unix:/tmp/s",
    }) == null);
    try std.testing.expect(parse(&.{ "ra8", "serve", "--listen" }) == null);
    try std.testing.expect(parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--unknown-flag",
    }) == null);
}

test "a bare transport asks for no options" {
    const asked = parse(&.{ "ra8_emulator", "serve", "--stdio", "a.elf" }).?;
    try std.testing.expectEqualStrings("a.elf", asked.elf.?);
    try std.testing.expect(!asked.folded);
    try std.testing.expect(asked.cpu1 == null);
}

test "--cpu1 and --profile-folded come in either order" {
    const one = parse(&.{ "ra8_emulator", "serve", "--cpu1", "b.elf", "--profile-folded", "--stdio", "a.elf" }).?;
    const two = parse(&.{ "ra8_emulator", "serve", "--profile-folded", "--cpu1", "b.elf", "--stdio", "a.elf" }).?;
    for ([_]@TypeOf(one){ one, two }) |asked| {
        try std.testing.expect(asked.folded);
        try std.testing.expectEqualStrings("b.elf", asked.cpu1.?);
        try std.testing.expectEqualStrings("a.elf", asked.elf.?);
    }
}

test "--cpu1 works with --listen too" {
    const asked = parse(&.{ "ra8_emulator", "serve", "--cpu1", "b.elf", "--listen", "unix:/tmp/s", "a.elf" }).?;
    try std.testing.expectEqualStrings("b.elf", asked.cpu1.?);
    try std.testing.expect(asked.where == .listen);
}

test "a repeated option, a --cpu1 with no image or stray words are refused" {
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--cpu1",
        "b.elf",
        "--cpu1",
        "c.elf",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--profile-folded",
        "--profile-folded",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--cpu1" }) == null);
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--stdio", "a.elf", "extra" }) == null);
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve" }) == null);
}

test "--sd-dir and repeated --app fill the card the server opens with (RA8EMU-1139)" {
    const asked = parse(&.{
        "ra8_emulator",
        "serve",
        "--app",
        "h.fwapp",
        "--sd-dir",
        "card",
        "--app",
        "f.fwapp",
        "--stdio",
        "a.elf",
    }).?;
    try std.testing.expectEqualStrings("card", asked.sdhi.dir.?);
    try std.testing.expectEqual(@as(usize, 2), asked.sdhi.appPaths().len);
    try std.testing.expectEqualStrings("f.fwapp", asked.sdhi.appPaths()[1]);
    try std.testing.expectEqualStrings("a.elf", asked.elf.?);
}

test "--sd-dir is taken at most once" {
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--sd-dir",
        "a",
        "--sd-dir",
        "b",
        "--stdio",
        "a.elf",
    }) == null);
}

test "--allow-state-files parses once (RA8EMU-1175)" {
    const asked = parse(&.{
        "ra8_emulator",
        "serve",
        "--allow-state-files",
        "--listen",
        "tcp:0.0.0.0:7000",
        "a.elf",
    }).?;
    try std.testing.expect(asked.allow_state_files);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--allow-state-files",
        "--allow-state-files",
        "--stdio",
        "a.elf",
    }) == null);
}

test "--history-budget caps the served history's share next to --history (RA8EMU-1196)" {
    const asked = parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "h",
        "--history-budget",
        "268435456",
        "--stdio",
        "a.elf",
    }).?;
    try std.testing.expectEqual(@as(?u64, 268435456), asked.history_budget);
    try std.testing.expectEqualStrings("h", asked.history.?);
}

test "--history-budget without --history, twice, or non-numeric is refused" {
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--history-budget", "100", "--stdio", "a.elf" }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "h",
        "--history-budget",
        "1",
        "--history-budget",
        "2",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "h",
        "--history-budget",
        "abc",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "off",
        "--history-budget",
        "100",
        "--stdio",
        "a.elf",
    }) == null);
}

test "--ram-budget caps the RAM-only history next to --history off (RA8EMU-1196)" {
    const asked = parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "off",
        "--ram-budget",
        "268435456",
        "--stdio",
        "a.elf",
    }).?;
    try std.testing.expectEqual(@as(?u64, 268435456), asked.ram_budget);
    try std.testing.expect(asked.history_off);
    try std.testing.expect(asked.history == null);
}

test "--ram-budget without --history off, twice, or non-numeric is refused" {
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--ram-budget", "100", "--stdio", "a.elf" }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "h",
        "--ram-budget",
        "100",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "off",
        "--ram-budget",
        "1",
        "--ram-budget",
        "2",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "off",
        "--ram-budget",
        "abc",
        "--stdio",
        "a.elf",
    }) == null);
}

test "a second --history after off is refused (RA8EMU-1196)" {
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "off",
        "--history",
        "h",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "h",
        "--history",
        "off",
        "--stdio",
        "a.elf",
    }) == null);
}

test "isLoopback separates loopback from the world (RA8EMU-1175)" {
    try std.testing.expect(listen.isLoopback(try std.Io.net.IpAddress.parse("127.0.0.1", 0)));
    try std.testing.expect(listen.isLoopback(try std.Io.net.IpAddress.parse("127.9.9.9", 0)));
    try std.testing.expect(listen.isLoopback(try std.Io.net.IpAddress.parse("::1", 0)));
    try std.testing.expect(!listen.isLoopback(try std.Io.net.IpAddress.parse("0.0.0.0", 0)));
    try std.testing.expect(!listen.isLoopback(try std.Io.net.IpAddress.parse("192.168.1.4", 0)));
}

test "non-loopback --listen fails closed without --token or --auth-token (RA8EMU-1496)" {
    const no_tok = parse(&.{ "ra8", "serve", "--listen", "tcp:0.0.0.0:7000" }).?;
    try std.testing.expectError(error.AuthTokenRequired, requireAuthToken(no_tok.where, no_tok.auth_token));
    try std.testing.expectError(error.AuthTokenRequired, requireAuthToken(no_tok.where, ""));

    const lan = parse(&.{ "ra8", "serve", "--listen", "tcp:192.168.1.4:7000" }).?;
    try std.testing.expectError(error.AuthTokenRequired, requireAuthToken(lan.where, lan.auth_token));

    const with_token = parse(&.{ "ra8", "serve", "--listen", "tcp:0.0.0.0:7000", "--token", "s3cr3t" }).?;
    try std.testing.expectEqualStrings("s3cr3t", with_token.auth_token.?);
    try requireAuthToken(with_token.where, with_token.auth_token);

    const loopback = parse(&.{ "ra8", "serve", "--listen", "tcp:127.0.0.1:7000" }).?;
    try requireAuthToken(loopback.where, loopback.auth_token);

    const unix_spec = parse(&.{ "ra8", "serve", "--listen", "unix:/tmp/ra8.sock" }).?;
    try requireAuthToken(unix_spec.where, unix_spec.auth_token);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const rc = try run(
        std.testing.allocator,
        std.testing.io,
        &env,
        &.{ "ra8", "serve", "--listen", "tcp:0.0.0.0:7000" },
    );
    try std.testing.expectEqual(@as(u8, 2), rc);
}

test "--reopen names a kept session in the --history root and nothing else" {
    const id = "0123456789abcdef0123456789abcdef";
    const asked = parse(&.{ "ra8_emulator", "serve", "--history", "h", "--reopen", id, "--stdio", "a.elf" }).?;
    try std.testing.expectEqualStrings(id, asked.reopen.?);
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--reopen", id, "--stdio", "a.elf" }) == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--history",
        "h",
        "--kept",
        "--reopen",
        id,
        "--stdio",
        "a.elf",
    }) == null);
}

test "--usbip takes a port, once" {
    const asked = parse(&.{ "ra8_emulator", "serve", "--usbip", "3240", "--stdio", "a.elf" }).?;
    try std.testing.expectEqual(@as(?u16, 3240), asked.usbip);
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--stdio", "a.elf" }).?.usbip == null);
    try std.testing.expect(parse(&.{
        "ra8_emulator",
        "serve",
        "--usbip",
        "1",
        "--usbip",
        "2",
        "--stdio",
        "a.elf",
    }) == null);
    try std.testing.expect(parse(&.{ "ra8_emulator", "serve", "--usbip", "x", "--stdio", "a.elf" }) == null);
}
