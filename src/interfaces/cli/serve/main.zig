//! `ra8_emulator serve` (RA8EMU-737, RA8EMU-736): a headless session server.
//!
//! It opens the ELF through served_setup and answers session RPC
//! frames on stdin/stdout (--stdio) or on one socket client at a time
//! (--listen). Frames are the only thing written to stdout; complaints go
//! to stderr.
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
    "       --sd-dir DIR and --app FILE.ra8app[=MODULE.elf] (repeatable) fill the " ++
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
    "       --camera-source KIND[:ARG] and --allow-webcam select the served " ++
    "session's camera source\n";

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
    if (asked.elf == null and (asked.discover or asked.artifacts_root != null or asked.reopen != null)) return null;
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
    if (asked.targets != null and asked.artifacts_root != null) return false;
    if ((asked.build_zig != null or asked.build_toolchain_cache != null) and asked.workspace == null) return false;
    // A cap means nothing without a persistent history to cap.
    if (asked.history_budget != null and asked.history == null) return false;
    // Kept means nothing without a persistent history.
    if (asked.kept and asked.history == null) return false;
    // A reopened session is one already on disk.
    if (asked.reopen != null and (asked.history == null or asked.kept)) return false;
    // A RAM share cap means nothing without a RAM-only history to cap.
    return asked.ram_budget == null or asked.history_off;
}

/// Each paired app's display name and module ELF, as the session places them.
/// Serve `argv` (`ra8_emulator serve ...`) and return the exit code.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const asked = parse(argv) orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    if (usesService(asked)) {
        return service_run.run(allocator, io, env, asked, historyOptions(asked), attachRuntime);
    }
    // Declared before the session so the bridge outlives the session's release of it.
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
    defer workbench.unbind(if (service) |owner| &owner.active.context else &setup.context);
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
    const active = if (service) |owner| owner.active else &setup;
    active.flushHistory() catch |err| {
        std.debug.print("serve: cannot flush history: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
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
    workbench: *Workbench,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    asked: Asked,
) bool {
    const allow_registry = switch (asked.where) {
        .stdio => true,
        .listen => |spec| listen.allowsState(spec, asked.allow_state_files),
    };
    workbench.openManaged(
        allocator,
        io,
        env,
        asked.workspace,
        asked.build_zig,
        asked.build_toolchain_cache,
        allow_registry,
    ) catch |err| {
        std.debug.print("serve: cannot open workbench: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn usesService(asked: Asked) bool {
    return !asked.discover and asked.artifacts_root == null and asked.reopen == null;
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
    try answer(io, asked.where, setup, service, if (hosted) |*listener| listener else null);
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

fn answer(
    io: std.Io,
    where: Where,
    setup: *served_setup.Served,
    service: ?*artifact_service.Service,
    listener: ?*Listener,
) !void {
    const buffers: loop.Buffers = .{ .rx = setup.rx, .tx = setup.tx, .listener = listener };
    const context = &setup.context;
    return if (service) |owner| switch (where) {
        .stdio => loop.answerStdioManaged(io, owner),
        .listen => |spec| listen.serveManaged(io, spec, owner),
    } else switch (where) {
        .stdio => loop.answerStdio(io, context, buffers),
        .listen => |spec| listen.serve(io, spec, context, buffers),
    };
}
