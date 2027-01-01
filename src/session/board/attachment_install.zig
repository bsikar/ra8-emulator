//! Install the validated graph and transfer host ownership only at commit.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const c = @import("ra8_components");

const codec = c.catalog_snapshot;
const Binding = @import("attachments.zig").Binding;
const Faults = @import("faults/faults.zig").Faults;
const graph = @import("attachment_graph.zig");
const nodes = @import("attachment_nodes.zig");
const ownership = @import("attachment_ownership.zig");
const Plugs = @import("plug.zig").Plugs;
const Topology = @import("attachment_topology.zig").Topology;

pub fn commit(
    next: *graph.Graph,
    previous: *graph.Graph,
    top: *const Topology,
    arena: *std.heap.ArenaAllocator,
    board: *Board,
    binding: ?Binding,
) void {
    const donors = matchProviders(next, previous);
    for (next.nodes[0..next.count], 0..) |node, id| {
        if (node.kind != .part) continue;
        const old: ?nodes.Node = if (donors[id]) |old_id| previous.nodes[old_id] else null;
        retainWiring(node, old, board);
    }
    clearReplacedObserver(previous, board);
    if (binding) |held| {
        ownership.destroyStartup(board, held.plugs);
        held.plugs.deinit();
        held.arena.deinit();
        held.arena.* = arena.*;
        arena.* = .init(held.arena.child_allocator);
        held.plugs.* = Plugs.init(board, held.arena.allocator());
        held.plugs.fitted_count = 0;
        held.faults.* = Faults.init(board, held.arena.allocator());
        installOwners(next, top, held);
        board.asks.arena = held.arena.allocator();
    } else arena.deinit();
    installTopology(next, top, board);
}

fn clearReplacedObserver(previous: *graph.Graph, board: *Board) void {
    const observer = board.pins.observer orelse return;
    for (previous.nodes[0..previous.count]) |node| {
        if (node.kind != .part or node.kind.part != .c6) continue;
        if (codec.context(node.device) != observer.context) continue;
        if (c.esp_hosted.snapshot.observerMatches(
            codec.cast(c.esp_hosted.C6, observer.context),
            &board.pins,
        )) board.pins.observer = null;
    }
}

/// Reserve indexed runtime bindings, then all same-role donors, before any
/// cross-role fallback can consume a provider needed by another part.
fn matchProviders(next: *const graph.Graph, previous: *const graph.Graph) [nodes.limit]?u16 {
    var donors: [nodes.limit]?u16 = @splat(null);
    var moved: [nodes.limit]bool = @splat(false);
    const next_runtime = runtimeParts(next);
    const old_runtime = runtimeParts(previous);
    for (next.runtime[0..next.runtime_count], 0..) |entry, index| {
        if (index >= previous.runtime_count) continue;
        const id = entry.?;
        const old_id = previous.runtime[index].?;
        if (!moved[old_id] and compatible(next.nodes[id], previous.nodes[old_id])) {
            moved[old_id] = true;
            donors[id] = old_id;
        }
    }
    for (next.nodes[0..next.count], 0..) |wanted, id| {
        if (wanted.kind != .part or donors[id] != null) continue;
        donors[id] = matching(wanted, previous, &moved, &old_runtime, next_runtime[id]);
    }
    for (next.nodes[0..next.count], 0..) |wanted, id| {
        if (wanted.kind != .part or donors[id] != null) continue;
        donors[id] = matching(wanted, previous, &moved, &old_runtime, null);
    }
    return donors;
}

fn runtimeParts(g: *const graph.Graph) [nodes.limit]bool {
    var result: [nodes.limit]bool = @splat(false);
    for (g.runtime[0..g.runtime_count]) |entry| {
        result[entry.?] = true;
    }
    return result;
}

fn compatible(wanted: nodes.Node, old: nodes.Node) bool {
    return wanted.kind == .part and
        old.kind == .part and
        old.kind.part == wanted.kind.part and
        std.meta.eql(old.at, wanted.at);
}

fn matching(
    wanted: nodes.Node,
    previous: *const graph.Graph,
    moved: *[nodes.limit]bool,
    runtime: *const [nodes.limit]bool,
    role: ?bool,
) ?u16 {
    for (previous.nodes[0..previous.count], 0..) |old, old_id| {
        if (moved[old_id] or !compatible(wanted, old)) continue;
        if (role) |wanted_role| if (runtime[old_id] != wanted_role) continue;
        moved[old_id] = true;
        return @intCast(old_id);
    }
    return null;
}

fn retainWiring(node: nodes.Node, old: ?nodes.Node, board: *Board) void {
    const state = codec.context(node.device);
    if (node.kind.part == .panel) {
        const panel = codec.cast(c.eink.Panel, state);
        const target = if (old) |held| codec.cast(c.eink.Panel, codec.context(held.device)) else &board.panel;
        panel.refresh_hook = target.refresh_hook;
        panel.refresh_log_hook = target.refresh_log_hook;
        panel.event_hook = target.event_hook;
    }
    if (node.kind.part == .c6) {
        const part = codec.cast(c.esp_hosted.C6, state);
        if (old) |held| {
            const target = codec.cast(c.esp_hosted.C6, codec.context(held.device));
            target.wire.bridge.closeFlows();
            part.wire.bridge = target.wire.bridge;
            target.wire.bridge = .{};
        }
        part.pins = &board.pins;
    }
}

fn installOwners(next: *graph.Graph, top: *const Topology, held: Binding) void {
    var runtime: [512]bool = @splat(false);
    for (next.runtime[0..next.runtime_count]) |entry| {
        const id = entry.?;
        runtime[id] = true;
        held.plugs.instances[held.plugs.instance_count] = instanceOf(next.nodes[id]);
        held.plugs.instance_endpoints[held.plugs.instance_count] = next.nodes[id].at;
        held.plugs.instance_count += 1;
    }
    for (next.nodes[0..next.count], 0..) |node, id| {
        if (node.kind != .part) continue;
        if (node.kind.part == .panel) codec.cast(
            c.eink.Panel,
            codec.context(
                node.device,
            ),
        ).planes.allocator = held.arena.allocator();
        if (runtime[id]) continue;
        held.plugs.snapshot_owned[held.plugs.snapshot_owned_count] = instanceOf(node);
        held.plugs.snapshot_endpoints[held.plugs.snapshot_owned_count] = node.at;
        held.plugs.snapshot_owned_count += 1;
    }
    for (top.fitted[0..top.fitted_count]) |fit| {
        held.plugs.fitted[held.plugs.fitted_count] = .{ .name = codec.name(fit.tag), .at = fit.at };
        held.plugs.fitted_count += 1;
    }
    bindOptionalCast(c.eink.Panel, next, &top.panels, &held.plugs.panels);
    bindOptionalCast(c.fault.I2c, next, &next.wrapped, &held.faults.wrapped);
    bindOptionalCast(c.fault.lines.Spi, next, &next.spi_held, &held.faults.spi_parts.held);
    bindOptionalCast(c.fault.lines.Uart, next, &next.uart_held, &held.faults.uart_parts.held);
}

fn bindOptionalCast(comptime T: type, next: *graph.Graph, src: anytype, dst: anytype) void {
    for (src, 0..) |entry, index| {
        dst[index] = if (entry) |id| codec.cast(T, codec.context(next.nodes[id].device)) else null;
    }
}

fn instanceOf(node: nodes.Node) c.catalog.Instance {
    return .{
        .model = c.parts.all.find(codec.name(node.kind.part)).?,
        .state = codec.context(node.device),
        .device = node.device,
    };
}

fn installTopology(next: *graph.Graph, top: *const Topology, board: *Board) void {
    installBusChannels(next, top, board);
    installGpioAndAsks(next, top, board);
    rebindC6Nodes(next, top, board);
}

fn installBusChannels(next: *graph.Graph, top: *const Topology, board: *Board) void {
    const preserve = board.custom_part != null;
    const registries = [_]*@TypeOf(board.wire.controller.devices){
        &board.wire.controller.devices,
        &board.wire.touchline.devices,
        &board.wire.controller.channel_devices[0],
        &board.wire.controller.channel_devices[1],
        &board.wire.controller.channel_devices[2],
    };
    for (registries, 0..) |registry, line| {
        for (&registry.devices, top.i2c[line]) |*slot, entry| {
            assignBusSlot(slot, if (entry) |ref| next.nodes[ref.id].device.i2c else null, preserve);
        }
    }
    installSpiChannels(next, top, board, preserve);
    for (&board.serial.channels, top.uart) |*unit, entry| {
        assignBusSlot(&unit.device, if (entry) |ref| next.nodes[ref.id].device.uart else null, preserve);
    }
}

fn installSpiChannels(next: *graph.Graph, top: *const Topology, board: *Board, preserve: bool) void {
    for (&board.spi.channels, top.spi) |*unit, entry| {
        const restored = if (entry) |ref| next.nodes[ref.id].device.spi else null;
        if (!preserve) unit.devices = @splat(null);
        assignBusSlot(&unit.device, restored, preserve);
        if (entry) |ref| {
            if (next.nodes[ref.id].kind != .floating) {
                unit.devices[ref.at.spi.select] = restored;
            }
        }
    }
}

fn assignBusSlot(slot: anytype, restored: @TypeOf(slot.*), preserve_when_absent: bool) void {
    if (restored != null or !preserve_when_absent) slot.* = restored;
}

fn installGpioAndAsks(next: *graph.Graph, top: *const Topology, board: *Board) void {
    board.pins.wired.count = 0;
    for (top.gpio) |entry| {
        const ref = entry orelse continue;
        const index = board.pins.wired.count;
        board.pins.wired.slots[index] = .{
            .port = ref.at.gpio.port,
            .pin = ref.at.gpio.pin,
            .device = next.nodes[ref.id].device.gpio,
        };
        board.pins.wired.count += 1;
    }
    board.asks.count = top.ask_count;
    for (top.asks[0..top.ask_count], 0..) |ask, index| {
        board.asks.asked[index] = .{
            .name = if (ask.tag) |tag| codec.name(tag) else "",
            .at = ask.at,
            .fault = ask.fault,
            .geometry = ask.geometry,
        };
    }
    board.asks.attached_eink = if (top.attached_panel) |id| codec.cast(
        c.eink.Panel,
        codec.context(next.nodes[id].device),
    ) else null;
}

fn rebindC6Nodes(next: *graph.Graph, top: *const Topology, board: *Board) void {
    for (next.nodes[0..next.count], 0..) |node, id| {
        const is_c6 = switch (node.kind) {
            .part => |p| p == .c6,
            .builtin => |b| b == .c6,
            else => false,
        };
        if (!is_c6) continue;
        c.esp_hosted.snapshot.rebindPins(
            codec.cast(c.esp_hosted.C6, codec.context(node.device)),
            &board.pins,
            top.observer == @as(u16, @intCast(id)),
        );
    }
}
