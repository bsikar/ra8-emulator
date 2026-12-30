//! Named library modules and application dependency edges (ADR 0004).
const history_build = @import("history_build.zig");
const std = @import("std");

/// The libraries that are build modules of their own (ADR 0004 section 1,
/// RA8EMU-1031). Each is rooted in its own directory, so Zig refuses an
/// import that leaves it, and is given exactly the modules it may import:
/// only ones below it, and the host only where the ADR allows it.
pub const LeafModules = struct {
    fw_rpc: *std.Build.Module,
    target_model: *std.Build.Module,
};

pub const Libraries = struct {
    host: *std.Build.Module,
    snapshot: *std.Build.Module,
    chip: *std.Build.Module,
    components: *std.Build.Module,
    board: *std.Build.Module,
    session: *std.Build.Module,
    render: *std.Build.Module,
    rpc: *std.Build.Module,
    gdb: *std.Build.Module,
    dap: *std.Build.Module,
    usbip: *std.Build.Module,
    web: *std.Build.Module,

    /// Every library, under its own name, into `module`.
    pub fn importInto(self: Libraries, module: *std.Build.Module) void {
        inline for (@typeInfo(Libraries).@"struct".field_names) |name| {
            module.addImport(
                "ra8_" ++ name,
                @field(self, name),
            );
        }
    }
};

pub fn libraries(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    leaves: LeafModules,
) Libraries {
    const host = library(b, target, optimize, "ra8_host", "src/host/root.zig", &.{});
    const snapshot = library(b, target, optimize, "ra8_snapshot", "src/snapshot/root.zig", &.{});
    const chip = library(
        b,
        target,
        optimize,
        "ra8_chip",
        "src/chip/root.zig",
        &.{.{ .name = "ra8_snapshot", .module = snapshot }},
    );
    const components = library(b, target, optimize, "ra8_components", "src/components/root.zig", &.{
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_snapshot", .module = snapshot },
    });
    const board = library(b, target, optimize, "ra8_board", "src/board/root.zig", &.{
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_snapshot", .module = snapshot },
    });
    const session = library(b, target, optimize, "ra8_session", "src/session/root.zig", &.{
        .{ .name = "ra8_board", .module = board },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_target_model", .module = leaves.target_model },
    });
    const render = library(b, target, optimize, "ra8_render", "src/interfaces/render/root.zig", &.{
        .{ .name = "ra8_session", .module = session },
    });
    const rpc = library(b, target, optimize, "ra8_rpc", "src/interfaces/rpc/root.zig", &.{
        .{ .name = "ra8_snapshot", .module = snapshot },
        .{ .name = "ra8_session", .module = session },
        .{ .name = "ra8_render", .module = render },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_host", .module = host },
        .{ .name = "ra8_board", .module = board },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_rpc_wire", .module = leaves.fw_rpc },
        .{ .name = "ra8_target_model", .module = leaves.target_model },
    });
    const gdb = library(b, target, optimize, "ra8_gdb", "src/interfaces/gdb/root.zig", &.{
        .{ .name = "ra8_session", .module = session },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_host", .module = host },
    });
    const dap = library(
        b,
        target,
        optimize,
        "ra8_dap",
        "src/interfaces/dap/root.zig",
        &.{.{ .name = "ra8_session", .module = session }},
    );
    // The host listener (RA8EMU-1156) serves GDB through the library adapter.
    rpc.addImport("ra8_gdb", gdb);
    rpc.addOptions("history_build", history_build.options(b));
    const usbip = usbipModule(b, target, optimize, board, chip, host);
    const web = webModule(b, target, optimize, board, chip, components, host, session);
    return .{
        .host = host,
        .snapshot = snapshot,
        .chip = chip,
        .components = components,
        .board = board,
        .session = session,
        .render = render,
        .rpc = rpc,
        .gdb = gdb,
        .dap = dap,
        .usbip = usbip,
        .web = web,
    };
}

fn usbipModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    board: *std.Build.Module,
    chip: *std.Build.Module,
    host: *std.Build.Module,
) *std.Build.Module {
    return library(b, target, optimize, "ra8_usbip", "src/interfaces/usbip/root.zig", &.{
        .{ .name = "ra8_board", .module = board },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_host", .module = host },
    });
}

fn webModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    board: *std.Build.Module,
    chip: *std.Build.Module,
    components: *std.Build.Module,
    host: *std.Build.Module,
    session: *std.Build.Module,
) *std.Build.Module {
    return library(b, target, optimize, "ra8_web", "src/interfaces/web/root.zig", &.{
        .{ .name = "ra8_board", .module = board },
        .{ .name = "ra8_chip", .module = chip },
        .{ .name = "ra8_components", .module = components },
        .{ .name = "ra8_host", .module = host },
        .{ .name = "ra8_session", .module = session },
    });
}

/// One library module, importable by its name from this build and from a
/// build that depends on this package.
fn library(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    root: []const u8,
    imports: []const std.Build.Module.Import,
) *std.Build.Module {
    return b.addModule(
        name,
        .{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = imports,
        },
    );
}

/// The CLI application's own files, exposed as a module so the executable
/// and its tests import the same code (ADR 0004 section 1, RA8EMU-1031).
pub fn mcpModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: Libraries,
    leaves: LeafModules,
    zig_mcp_sdk: *std.Build.Module,
) *std.Build.Module {
    const prompts_assets = b.createModule(.{
        .root_source_file = b.path("docs/mcp_prompts/embed.zig"),
    });
    return b.addModule("ra8_mcp", .{
        .root_source_file = b.path("src/interfaces/mcp/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "mcp", .module = zig_mcp_sdk },
            .{ .name = "mcp_prompts_assets", .module = prompts_assets },
            .{ .name = "ra8_rpc", .module = libs.rpc },
            .{ .name = "ra8_rpc_wire", .module = leaves.fw_rpc },
            .{ .name = "ra8_render", .module = libs.render },
            .{ .name = "ra8_host", .module = libs.host },
            .{ .name = "ra8_session", .module = libs.session },
            .{ .name = "ra8_board", .module = libs.board },
            .{ .name = "ra8_chip", .module = libs.chip },
        },
    });
}

pub fn disabledMcpModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.addModule("ra8_mcp", .{
        .root_source_file = b.path("src/interfaces/cli/mcp_disabled.zig"),
        .target = target,
        .optimize = optimize,
    });
}

pub fn application(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: Libraries,
    leaves: LeafModules,
    mcp_mod: ?*std.Build.Module,
) *std.Build.Module {
    const cli = b.createModule(
        .{
            .root_source_file = b.path("src/interfaces/cli/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        },
    );
    libs.importInto(cli);
    cli.addImport("ra8_rpc_wire", leaves.fw_rpc);
    cli.addImport("ra8_target_model", leaves.target_model);
    const effective_mcp = mcp_mod orelse b.createModule(.{
        .root_source_file = b.path("src/interfaces/cli/mcp_disabled.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli.addImport("ra8_mcp", effective_mcp);
    return cli;
}

pub const McpTests = struct {
    unit: *std.Build.Step.Compile,
    integ: *std.Build.Step.Compile,
};

pub fn compileMcpTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libs: Libraries,
    mcp_mod: *std.Build.Module,
    zig_mcp_sdk: *std.Build.Module,
    exe: *std.Build.Step.Compile,
    filter: ?[]const u8,
) McpTests {
    const filters: []const []const u8 = if (filter) |text| &.{text} else &.{};
    const unit = b.addTest(.{
        .name = "ra8_mcp_unit_tests",
        .filters = filters,
        .root_module = mcp_mod,
    });

    const integ_mod = b.createModule(.{
        .root_source_file = b.path("tests/interfaces/mcp/all.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "mcp", .module = zig_mcp_sdk },
            .{ .name = "ra8_mcp", .module = mcp_mod },
            .{ .name = "ra8_board", .module = libs.board },
            .{ .name = "ra8_chip", .module = libs.chip },
        },
    });
    const paths = b.addOptions();
    paths.addOptionPath("emulator", exe.getEmittedBin());
    integ_mod.addOptions("test_paths", paths);

    const integ = b.addTest(.{
        .name = "ra8_mcp_tests",
        .filters = filters,
        .root_module = integ_mod,
    });
    return .{ .unit = unit, .integ = integ };
}
