//! The backend listener outlives its optional firmware session.
const std = @import("std");

const artifact_service = @import("ra8_rpc").artifacts.service;
const auth_resolve = @import("auth_resolve.zig");
const listen = @import("listen.zig");
const loop = @import("loop.zig");
const machine = @import("ra8_chip").core.machine;
const resources = @import("session_resources.zig");
const rpc = @import("ra8_rpc");
const targets = @import("targets.zig");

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
    var inventory: targets.Inventory = .{};
    defer inventory.close();
    const chosen_machine = asked.machine orelse &machine.catalog.ra8d2;
    var slot: rpc.session_slot.Slot = undefined;
    slot.init(allocator, io, .{
        .startup = .{ .machine = chosen_machine, .card = asked.sdhi },
        .history = history,
        .second = if (asked.cpu1) |path| .{ .path = path } else null,
        .context = &binding,
        .prepareFn = Binding.prepare,
    }) catch |err| {
        std.debug.print("serve: cannot initialize session slot: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer slot.deinit();
    const artifacts = openArtifacts(
        allocator,
        io,
        asked.artifacts_root,
        allowsState(asked),
        chosen_machine,
        &binding,
        Binding.prepare,
    ) catch |err| {
        std.debug.print("serve: cannot open artifacts root: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer if (artifacts) |svc| {
        svc.close() catch |err| std.log.err("serve: artifact cleanup failed: {s}", .{@errorName(err)});
    };
    if (artifacts) |svc| slot.context.artifacts = svc;
    if (!bindInventory(&inventory, allocator, io, env, asked, &slot)) return 1;
    var custodian_bridge = openCustodianBridge(&inventory, asked.targets != null, io, env);
    if (custodian_bridge) |*bridge| slot.context.custodian = bridge;
    return runServing(allocator, io, asked, &slot);
}

fn runServing(allocator: std.mem.Allocator, io: std.Io, asked: anytype, slot: *rpc.session_slot.Slot) u8 {
    if (asked.elf) |path| {
        loadInitialElf(allocator, io, slot, path) catch |err| {
            std.debug.print("serve: cannot open {s}: {s}\n", .{ path, @errorName(err) });
            return 1;
        };
    }
    slot.context.read_only = asked.read_only;
    var file_audit = auth_resolve.FileAudit.openOrLog(
        io,
        asked.security.audit_log,
        asked.security.audit_strict,
    ) orelse return 1;
    defer file_audit.close();
    file_audit.attach(&slot.context);
    serveEndpoint(allocator, io, asked, slot) catch |err| {
        std.debug.print("serve: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (slot.active) |source| source.flushHistory() catch |err| {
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
    asked: anytype,
    slot: *rpc.session_slot.Slot,
) bool {
    inventory.attachCustodian(allocator, io, asked.custodian, env) catch |err| {
        std.debug.print("serve: custodian: {s}\n", .{@errorName(err)});
        return false;
    };
    inventory.bind(allocator, io, asked.targets, &slot.context) catch |err| {
        std.debug.print("serve: target bindings: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn serveEndpoint(allocator: std.mem.Allocator, io: std.Io, asked: anytype, slot: *rpc.session_slot.Slot) !void {
    const buffers: loop.Buffers = .{ .rx = slot.rx, .tx = slot.tx };
    const opts: listen.ServeOptions = .{
        .auth_token = asked.auth_token,
        .auth_policy = asked.auth_policy,
        .allow_hosts = asked.allowHosts(),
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
