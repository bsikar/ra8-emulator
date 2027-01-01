//! ra8_emulator: the RA8D2 board emulator's command line.
//! The CLI and headless daemon expose the emulator independently of remote RPC clients.
//!
//! This file opens the ELF and hands the run to the Zig core
//! (src/interfaces/cli/zig/main.zig). A debugger command line goes to the
//! debug front instead. Everything it calls is the cli_app module (root.zig),
//! which reaches the machine through the library modules.
const std = @import("std");

const app = @import("cli_app");
const host = @import("ra8_host");

// A macOS build carries the Info.plist the camera permission needs.
comptime {
    _ = host.camera.av_info_plist;
}

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(allocator);
    if (try dispatch(init, argv)) |code| return code;
    var diag: app.cli_diag.Diag = .{};
    const options = app.cli.parseDiag(argv, &diag) catch |err| {
        return app.debug_front.refusedWithError(allocator, io, argv, err, diag);
    };
    if (options.history.active() or options.history.camera_set or options.camera.kind != .gradient) {
        return app.session_run.run(allocator, io, options);
    }
    const image = app.image_file.open(io, allocator, options.path) catch return 1;
    return app.zig.run.main_path.run(allocator, io, image, options);
}

fn dispatch(init: std.process.Init, argv: []const []const u8) !?u8 {
    const allocator = init.arena.allocator();
    const io = init.io;
    if (argv.len < 2) return null;
    const verb = argv[1];
    if (app.cli_diag.isHelpFlag(verb)) {
        app.cli_diag.writeStdout(io, app.cli.usage);
        return 0;
    }
    if (app.cli_diag.isVersionFlag(verb)) {
        app.cli_diag.writeStdout(io, app.cli_diag.version_line);
        return 0;
    }
    if (app.cli_diag.suggestSubcommand(verb)) |hint| {
        std.debug.print("{s}", .{hint});
        return 2;
    }
    if (std.mem.eql(u8, verb, "export-session") or std.mem.eql(u8, verb, "import-session")) {
        return try app.artifacts.run(allocator, io, argv);
    }
    if (std.mem.eql(u8, verb, "cluster")) return try app.cluster.run(allocator, io, argv);
    if (std.mem.eql(u8, verb, "token")) return try app.token_cli.run(allocator, io, argv);
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--internal-host-move")) return try app.host.relocation.peer(init);
    if (try control(init, argv)) |code| return code;
    return try dispatchTool(init, argv, verb);
}

fn dispatchTool(init: std.process.Init, argv: []const []const u8, verb: []const u8) !?u8 {
    const allocator = init.arena.allocator();
    const io = init.io;
    if (std.mem.eql(u8, verb, "--map")) return try app.map_main.run(allocator, io, argv);
    if (std.mem.eql(u8, verb, "probe-agent")) {
        return try app.probe_agent.runWithEnv(allocator, io, init.environ_map, argv);
    }
    if (std.mem.eql(u8, verb, "serve")) return try app.serve.main.run(allocator, io, init.environ_map, argv);
    if (app.web.hasWebFlag(argv)) return try app.web.run(allocator, io, init.environ_map, argv);
    if (std.mem.eql(u8, verb, "dap")) return try app.dap.run(allocator, io, argv);
    if (std.mem.eql(u8, verb, "mcp")) return try app.mcp_entry.run(allocator, io, init.environ_map, argv);
    if (std.mem.eql(u8, verb, "fuzz")) return try app.fuzz.run(allocator, io, argv);
    if (std.mem.eql(u8, verb, "sweep")) return try app.sweep.cli.run(io, init.environ_map, argv);
    if (std.mem.eql(u8, verb, "history")) return try app.history_cli.run(allocator, io, argv);
    if (std.mem.eql(u8, verb, "hil")) return try app.hil_memprobe.run(allocator, io, init.environ_map, argv);
    return null;
}

fn control(init: std.process.Init, argv: []const []const u8) !?u8 {
    const allocator = init.arena.allocator();
    const io = init.io;
    if (argv.len >= 3 and
        std.mem.eql(u8, argv[1], "ctl") and
        std.mem.eql(u8, argv[2], "probe")) return try app.probe_ctl.run(allocator, io, argv);
    if (argv.len >= 3 and
        std.mem.eql(u8, argv[1], "ctl") and
        (std.mem.eql(u8, argv[2], "--connect") or
            std.mem.eql(u8, argv[2], "--host"))) return try app.session_ctl.run(allocator, io, init.environ_map, argv);
    if (argv.len >= 3 and
        std.mem.eql(u8, argv[1], "ctl") and
        (std.mem.eql(u8, argv[2], "sessions") or
            std.mem.eql(
                u8,
                argv[2],
                "gdb-address",
            ))) return try app.ctl.discovery.run(
        allocator,
        io,
        init.environ_map,
        argv,
    );
    return null;
}
