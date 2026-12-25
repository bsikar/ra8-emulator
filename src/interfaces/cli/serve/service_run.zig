//! The backend listener outlives its optional firmware session.
const std = @import("std");

const artifact_service = @import("ra8_rpc").artifacts.service;
const auth_resolve = @import("auth_resolve.zig");
const host = @import("ra8_host");
const listen = @import("listen.zig");
const loop = @import("loop.zig");
const machine = @import("ra8_chip").core.machine;
const resources = @import("session_resources.zig");
const rpc = @import("ra8_rpc");
const targets = @import("targets.zig");
const Workbench = @import("workbench.zig").Workbench;

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    asked: anytype,
    history: ?rpc.served_setup.HistoryOpts,
    comptime attachRuntime: anytype,
) !u8 {
    const Binding = struct {
        asked: @TypeOf(asked),
        io: std.Io,

        fn prepare(ctx: ?*anyopaque, source: *rpc.served_setup.Served) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const owner = try resources.Resources.open(source);
            if (!attachRuntime(source, self.asked, owner.arena.allocator(), self.io)) return error.RuntimeUnavailable;
        }
    };
    var binding: Binding = .{ .asked = asked, .io = io };
    const allow_state = allowsState(asked);
    var workbench: Workbench = .{};
    try workbench.openManaged(
        allocator,
        io,
        env,
        asked.workspace,
        asked.build_zig,
        asked.build_toolchain_cache,
        allow_state,
    );
    defer workbench.close();
    var inventory: targets.Inventory = .{};
    defer inventory.close();
    const fallback_m = if (asked.elf == null) &machine.catalog.ra8d2 else &machine.catalog.ra8p1;
    const chosen_machine = asked.machine orelse fallback_m;
    var slot: rpc.session_slot.Slot = undefined;
    try slot.init(allocator, io, .{
        .startup = .{ .machine = chosen_machine, .card = asked.sdhi },
        .history = history,
        .second = if (asked.cpu1) |path| .{ .path = path } else null,
        .context = &binding,
        .prepareFn = Binding.prepare,
    });
    defer slot.deinit();
    const artifacts = try openArtifacts(
        allocator,
        io,
        asked.artifacts_root,
        allow_state,
        chosen_machine,
        &binding,
        Binding.prepare,
    );
    defer if (artifacts) |svc| {
        svc.close() catch |err| std.log.err("serve: artifact cleanup failed: {s}", .{@errorName(err)});
    };
    if (artifacts) |svc| slot.context.artifacts = svc;
    var shell_mgr: ?host.shell.Manager = if (asked.allow_shell)
        try host.shell.Manager.init(allocator, asked.workspace, env)
    else
        null;
    defer if (shell_mgr) |*mgr| mgr.deinit();
    if (shell_mgr) |*mgr| slot.context.shell_manager = mgr;
    workbench.bind(&slot.context);
    defer workbench.unbind(&slot.context);
    try inventory.attachCustodian(allocator, io, asked.custodian, env);
    try inventory.bind(allocator, io, asked.targets, &slot.context);
    var custodian_bridge = openCustodianBridge(&inventory, asked.targets != null, io, env);
    if (custodian_bridge) |*bridge| slot.context.custodian = bridge;
    if (asked.elf) |path| try loadInitialElf(allocator, io, &slot, path);
    slot.context.read_only = asked.read_only;
    var file_audit = try auth_resolve.FileAudit.open(io, asked.security.audit_log, asked.security.audit_strict);
    defer file_audit.close();
    file_audit.attach(&slot.context);
    try serveEndpoint(allocator, io, asked, &slot);
    if (slot.active) |source| try source.flushHistory();
    return 0;
}

fn serveEndpoint(allocator: std.mem.Allocator, io: std.Io, asked: anytype, slot: *rpc.session_slot.Slot) !void {
    const buffers: loop.Buffers = .{ .rx = slot.rx, .tx = slot.tx };
    const opts: listen.ServeOptions = .{
        .auth_token = asked.auth_token,
        .auth_policy = asked.auth_policy,
        .allow_hosts = asked.allowHosts(),
        .allow_legacy_query_token = asked.allow_legacy_query_token,
        .read_only = asked.read_only,
    };
    switch (asked.where) {
        .stdio => try loop.answerStdio(io, &slot.context, buffers),
        .listen => |spec| try listen.serveMultiplexed(allocator, io, spec, &slot.context, buffers, opts),
    }
}

fn allowsState(asked: anytype) bool {
    return switch (asked.where) {
        .stdio => true,
        .listen => |spec| listen.allowsState(spec, asked.allow_state_files),
    };
}

fn openArtifacts(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_opt: ?[]const u8,
    allow_state: bool,
    chosen_machine: *const machine.Machine,
    binding_ctx: *anyopaque,
    prepare_fn: *const fn (?*anyopaque, *rpc.served_setup.Served) anyerror!void,
) !?*artifact_service.Service {
    const path = root_opt orelse return null;
    if (!allow_state) return null;
    return try artifact_service.Service.openIdle(allocator, io, path, .{
        .enabled = true,
        .machine = chosen_machine,
        .context = binding_ctx,
        .prepareFn = prepare_fn,
    });
}

fn loadInitialElf(
    allocator: std.mem.Allocator,
    io: std.Io,
    slot: *rpc.session_slot.Slot,
    path: []const u8,
) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(bytes);
    const hooks = slot.context.lifecycle.?;
    try hooks.loadFn(hooks.context, bytes);
    hooks.commitFn(hooks.context);
}

fn openCustodianBridge(
    inventory: *targets.Inventory,
    has_targets: bool,
    io: std.Io,
    env: *const std.process.Environ.Map,
) ?rpc.custodian.Bridge {
    const client = &(inventory.custodian_client orelse return null);
    return .{
        .client = client,
        .registry = if (has_targets) &inventory.registry else null,
        .io = io,
        .default_boards = env.get("RA8_CUSTODIAN_BOARDS") orelse "",
    };
}
