//! The build for the RA8D2 board emulator.
//!
//! The emulator, CPU and disassembler use Zig. Only libc links to C;
//! nothing is exported back to C and there is no C ABI of our own.
//!
//!    zig build                the emulator into zig-out/bin
//!    zig build run            build and run it
//!    zig build ra8_tests-exe  install the chip test binary (run via tools/test_batch.sh)
//!    zig build ra8_host_tests-exe  install the host test binary (run via tools/test_batch.sh)
//!    zig build test           all unit tests (monolithic; AGENTS.md requires batched steps)
//!    zig build gate           zig fmt --check, then the file and function length
//!                             checks in tools/gate.zig
//!
//! The Zig source is thirteen libraries (twelve core plus optional ra8_mcp),
//! one CLI application, and the wasm32 runtime target (ADR 0004, AGENTS.md):
//!
//!    src/host/                ra8_host        host OS: sockets, files, cameras
//!    src/snapshot/            ra8_snapshot    snapshot format
//!    src/chip/                ra8_chip        cores (core/) and on-chip blocks (periph/)
//!    src/components/          ra8_components  off-chip parts and plug layer
//!    src/board/               ra8_board       board, image loader, run policy
//!    src/session/             ra8_session     embedding API and debugger
//!    src/interfaces/render/   ra8_render      drawing and image encoders
//!    src/interfaces/rpc/      ra8_rpc         session over a wire
//!    src/interfaces/gdb/      ra8_gdb         GDB remote server
//!    src/interfaces/usbip/    ra8_usbip       USB/IP bridge
//!    src/interfaces/dap/      ra8_dap         Debug Adapter Protocol server
//!    src/interfaces/web/      ra8_web         web workbench assets and server helpers
//!    src/interfaces/mcp/      ra8_mcp         optional embedded MCP server
//!    src/interfaces/cli/      cli_app         ra8_emulator CLI
//!    src/interfaces/wasm/     wasm            wasm32-freestanding browser runtime
//!
//! src/root.zig re-exports libraries. Single-module unit tests live inline at
//! the bottom of their matching src/ file and run via per-library `b.addTest`
//! roots; cross-module integration and fixture tests stay under tests/.
//!
//! Zig 0.17.0, the version pinned in ra8-firmware .devcontainer/Dockerfile.
const debug_build = @import("tools/debug_build.zig");
const modules_build = @import("tools/modules_build.zig");

const std = @import("std");

const build_tests = @import("build_tests.zig");
const gate_build = @import("tools/gate_build.zig");
const lint_build = @import("tools/lint/build.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const build_cli = b.option(
        bool,
        "build-cli",
        "Build the ra8_emulator CLI executable when consumed as a dependency",
    ) orelse false;

    const leaves: modules_build.LeafModules = .{
        .fw_rpc = b.dependency("fw_rpc", .{}).module("fw_rpc"),
        .target_model = b.dependency("ra8_target_model", .{}).module("ra8_target_model"),
    };
    const libs = modules_build.libraries(b, target, optimize, leaves);
    // Tests and embedders reach the libraries through the "ra8" umbrella.
    const emu = b.addModule("ra8", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    libs.importInto(emu);
    const mcp = setupMcp(b, target, optimize, libs, leaves);
    emu.addImport("ra8_mcp", mcp.effective);
    if (b.dep_prefix.len != 0) {
        if (build_cli) {
            const cli = modules_build.application(b, target, optimize, libs, leaves, mcp.mod);
            _ = executable(b, target, optimize, cli, libs, false);
        }
        return;
    }

    const peer_only = b.option(
        bool,
        "host-move-peer-only",
        "Build the internal native directory move peer",
    ) orelse false;
    const cli = modules_build.application(b, target, optimize, libs, leaves, mcp.mod);

    const exe = executable(b, target, optimize, cli, libs, peer_only);
    const peers = testPeers(b, target, optimize, cli);
    const move_peer = if (peer_only) exe else peers[0];
    const lifecycle_peer = peers[1];

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run the emulator").dependOn(&run.step);

    debug_build.add(b);
    usbipAttach(b, target, optimize);
    benchStep(b, target, optimize, libs);
    wasmStep(b, optimize, leaves);
    lint_build.add(b, @This());

    const test_steps = configureTests(b, target, optimize, libs, emu, cli, leaves, exe, move_peer, lifecycle_peer);
    if (mcp.mod) |m| {
        const mcp_t = modules_build.compileMcpTests(b, target, optimize, libs, m, mcp.sdk.?, exe, test_steps.filter);
        build_tests.addMcp(b, test_steps, mcp_t.unit, mcp_t.integ);
    }

    b.step(
        "gate",
        "Check formatting, file and function length, and terminology",
    ).dependOn(gate_build.add(b, target));
}

const McpSetup = struct { sdk: ?*std.Build.Module, mod: ?*std.Build.Module, effective: *std.Build.Module };

fn setupMcp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: modules_build.Libraries,
    leaves: modules_build.LeafModules,
) McpSetup {
    const enable = b.option(bool, "mcp", "Enable embedded MCP server subcommand") orelse true;
    const sdk: ?*std.Build.Module = if (enable)
        if (b.lazyDependency("zig_mcp", .{})) |dep| dep.module("mcp") else null
    else
        null;
    const mod: ?*std.Build.Module = if (sdk) |m|
        modules_build.mcpModule(b, target, optimize, libs, leaves, m)
    else
        null;
    return .{ .sdk = sdk, .mod = mod, .effective = mod orelse modules_build.disabledMcpModule(b, target, optimize) };
}

/// The two internal peers the tests spawn as real second processes.
fn testPeers(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cli: *std.Build.Module,
) [2]*std.Build.Step.Compile {
    var peers: [2]*std.Build.Step.Compile = undefined;
    const mains = [_][]const u8{
        "src/interfaces/cli/host_move_main.zig",
        "src/interfaces/cli/host_lifecycle_main.zig",
    };
    for (mains, 0..) |main_file, i| {
        peers[i] = b.addExecutable(.{
            .name = if (i == 0) "ra8_host_move_peer" else "ra8_host_lifecycle_peer",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path(main_file),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .imports = &.{.{ .name = "cli_app", .module = cli }},
                },
            ),
        });
    }
    return peers;
}

/// A tools/ program's module, shared by its executable and its tests.
fn toolModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    path: []const u8,
) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
}

/// tools/usbip_attach.zig attaches `--usbip PORT` the way usbip does and
/// checks the descriptor and the vendor loopback (RA8EMU-75 slice 5c).
fn usbipAttach(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const usbip_mod = b.createModule(.{
        .root_source_file = b.path("tools/usbip_attach.zig"),
        .target = target,
        .optimize = optimize,
    });
    usbip_mod.addImport(
        "usbip_client",
        b.createModule(.{ .root_source_file = b.path("src/interfaces/usbip/client.zig") }),
    );
    const usbip = b.addRunArtifact(b.addExecutable(.{ .name = "usbip_attach", .root_module = usbip_mod }));
    usbip.addPassthruArgs();
    b.step("usbip-attach", "Attach --usbip PORT and check it end to end: -- PORT").dependOn(&usbip.step);
}

/// tools/bench/main.zig measures CPU MIPS, real-time ratio, and BlockCache counters (RA8EMU-1417).
fn benchStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: modules_build.Libraries,
) void {
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ra8_chip", .module = libs.chip },
            .{ .name = "ra8_board", .module = libs.board },
        },
    });
    const bench_exe = b.addExecutable(.{ .name = "ra8_bench", .root_module = bench_mod });
    const run = b.addRunArtifact(bench_exe);
    run.addPassthruArgs();
    b.step("bench", "Run reproducible CPU, memory, and BlockCache benchmarks").dependOn(&run.step);
}

fn configureTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: modules_build.Libraries,
    emu: *std.Build.Module,
    cli: *std.Build.Module,
    leaves: modules_build.LeafModules,
    exe: *std.Build.Step.Compile,
    move_peer: *std.Build.Step.Compile,
    lifecycle_peer: *std.Build.Step.Compile,
) build_tests.Steps {
    const target_model = leaves.target_model;
    // The gate executable and its tests share the scanner modules.
    const gate_mod = toolModule(b, target, optimize, "tools/gate.zig");
    // tools/terms.zig is the terminology half, tested the same way.
    const terms_mod = toolModule(b, target, optimize, "tools/terms.zig");

    // tools/example/table.zig prints the RA8EMU-66 pass table; the tests read
    // its parser through the same module the executable is built from.
    const table_mod = toolModule(b, target, optimize, "tools/example/table.zig");
    // The hil config sits outside tools/example/, so it comes in as a module.
    table_mod.addImport("hil_conf", toolModule(b, target, optimize, "tools/hil/conf.zig"));
    const table = b.addRunArtifact(b.addExecutable(.{ .name = "example_table", .root_module = table_mod }));
    table.addPassthruArgs();
    b.step("examples", "Print the example pass table: -- EMULATOR DIR [INSTRUCTIONS]").dependOn(&table.step);

    const imports: build_tests.Imports = .{
        .filter = b.option([]const u8, "test-filter", "Compile only tests whose name contains this text"),
        .emu = emu,
        .cli = cli,
        .target_model = target_model,
        .gate = gate_mod,
        .terms = terms_mod,
        .table = table_mod,
    };
    const specs = [_]struct { name: []const u8, root: []const u8 }{
        .{ .name = "ra8_tests", .root = "tests/all.zig" },
        .{ .name = "ra8_host_tests", .root = "tests/all_host.zig" },
    };
    var suites: [specs.len]*std.Build.Step.Compile = undefined;
    for (specs, &suites) |spec, *suite| {
        suite.* = build_tests.compile(
            b,
            spec.name,
            spec.root,
            target,
            optimize,
            imports,
            exe,
            move_peer,
            lifecycle_peer,
        );
    }
    const unit_specs = [_]struct { name: []const u8, mod: *std.Build.Module }{
        .{ .name = "ra8_host_unit_tests", .mod = libs.host },
        .{ .name = "ra8_snapshot_unit_tests", .mod = libs.snapshot },
        .{ .name = "ra8_chip_unit_tests", .mod = libs.chip },
        .{ .name = "ra8_components_unit_tests", .mod = libs.components },
        .{ .name = "ra8_board_unit_tests", .mod = libs.board },
        .{ .name = "ra8_session_unit_tests", .mod = libs.session },
        .{ .name = "ra8_render_unit_tests", .mod = libs.render },
        .{ .name = "ra8_rpc_unit_tests", .mod = libs.rpc },
        .{ .name = "ra8_gdb_unit_tests", .mod = libs.gdb },
        .{ .name = "ra8_dap_unit_tests", .mod = libs.dap },
        .{ .name = "ra8_usbip_unit_tests", .mod = libs.usbip },
        .{ .name = "ra8_web_unit_tests", .mod = libs.web },
        .{ .name = "ra8_cli_unit_tests", .mod = cli },
        .{ .name = "ra8_wasm_unit_tests", .mod = wasmHostModule(b, target, optimize, libs, leaves) },
    };
    var unit_suites: [unit_specs.len]*std.Build.Step.Compile = undefined;
    for (unit_specs, &unit_suites) |spec, *suite| {
        suite.* = build_tests.compileUnit(b, spec.name, spec.mod, imports.filter);
    }
    return build_tests.add(b, &suites, &unit_suites, target, optimize, emu, &exe.step, imports.filter);
}

fn executable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cli: *std.Build.Module,
    libs: modules_build.Libraries,
    peer_only: bool,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = if (peer_only) "ra8_host_move_peer" else "ra8_emulator",
        .root_module = b.createModule(.{
            .root_source_file = b.path(
                if (peer_only)
                    "src/interfaces/cli/host_move_main.zig"
                else
                    "src/interfaces/cli/main.zig",
            ),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{ .{ .name = "cli_app", .module = cli }, .{ .name = "ra8_host", .module = libs.host } },
        }),
    });
    b.installArtifact(exe);
    return exe;
}

fn wasmModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    path: []const u8,
    imports: []const std.Build.Module.Import,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .imports = imports,
    });
}

/// The wasm entry's inline tests on the host target, so they run in
/// `zig build test` instead of only being compiled for wasm32-freestanding.
fn wasmHostModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: modules_build.Libraries,
    leaves: modules_build.LeafModules,
) *std.Build.Module {
    return wasmModule(b, target, optimize, "src/interfaces/wasm/entry.zig", &.{
        .{ .name = "ra8_snapshot", .module = libs.snapshot },
        .{ .name = "ra8_chip", .module = libs.chip },
        .{ .name = "ra8_components", .module = libs.components },
        .{ .name = "ra8_board", .module = libs.board },
        .{ .name = "ra8_session", .module = libs.session },
        .{ .name = "ra8_rpc_wire", .module = leaves.fw_rpc },
        .{ .name = "ra8_target_model", .module = leaves.target_model },
    });
}

fn wasmStep(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    leaves: modules_build.LeafModules,
) void {
    const t = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const snapshot = wasmModule(b, t, optimize, "src/snapshot/root.zig", &.{});
    const chip = wasmModule(b, t, optimize, "src/chip/root.zig", &.{.{ .name = "ra8_snapshot", .module = snapshot }});
    const components = wasmModule(b, t, optimize, "src/components/root.zig", &.{
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_snapshot", .module = snapshot },
    });
    const board = wasmModule(b, t, optimize, "src/board/root.zig", &.{
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_snapshot", .module = snapshot },
    });
    const session = wasmModule(b, t, optimize, "src/session/root.zig", &.{
        .{ .name = "ra8_board", .module = board },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_target_model", .module = leaves.target_model },
    });
    const root = wasmModule(b, t, optimize, "src/interfaces/wasm/entry.zig", &.{
        .{ .name = "ra8_snapshot", .module = snapshot },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_board", .module = board },
        .{ .name = "ra8_session", .module = session },
        .{ .name = "ra8_rpc_wire", .module = leaves.fw_rpc },
        .{ .name = "ra8_target_model", .module = leaves.target_model },
    });
    const wasm_exe = b.addExecutable(.{ .name = "ra8_emulator", .root_module = root });
    wasm_exe.entry = .disabled;
    wasm_exe.rdynamic = true;
    wasm_exe.export_memory = true;
    wasm_exe.stack_size = 1024 * 1024;
    const install = b.addInstallArtifact(wasm_exe, .{});
    b.step("wasm", "Build the wasm32-freestanding emulator module (ra8_emulator.wasm)").dependOn(&install.step);
}
