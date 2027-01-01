//! Walk the reachable graph, including retained displaced and cleared parts.
const chip = @import("ra8_chip");
const faults_api = @import("faults/faults.zig");
const std = @import("std");

const components = @import("ra8_components");

const catalog = components.catalog;
const codec = components.catalog_snapshot;
const Endpoint = components.endpoint.Endpoint;
const Board = @import("ra8_board").board.Board;
const Faults = @import("faults/faults.zig").Faults;
const nodes = @import("attachment_nodes.zig");
const ownership = @import("attachment_ownership.zig");
const plug = @import("plug.zig");

pub const Graph = struct {
    nodes: [nodes.limit]nodes.Node = undefined,
    count: usize = 0,
    runtime: [256]?u16 = @splat(null),
    runtime_count: usize = 0,
    wrapped: [faults_api.max_wrapped]?u16 = @splat(null),
    spi_held: [2]?u16 = @splat(null),
    uart_held: [10]?u16 = @splat(null),

    pub fn add(self: *Graph, board: *Board, device: catalog.Device, at: Endpoint, depth: usize) anyerror!u16 {
        if (!nodes.validEndpoint(at) or depth > 64) return error.UnsupportedAttachment;
        for (self.nodes[0..self.count], 0..) |node, id| {
            if (codec.context(node.device) == codec.context(device) and
                codec.sameCallbacks(node.device, device)) return @intCast(id);
        }
        var node: nodes.Node = .{ .kind = try nodes.classify(board, device, at), .at = at, .device = device };
        if (nodes.innerOf(node)) |inner| node.inner = try self.add(board, inner, at, depth + 1);
        if (self.count == self.nodes.len) return error.UnsupportedAttachment;
        const id = self.count;
        self.nodes[id] = node;
        self.count += 1;
        return @intCast(id);
    }

    pub fn retain(self: *Graph, board: *Board, plugs: ?*const plug.Plugs, faults: ?*const Faults) !void {
        if (board.asks.owned_count > board.asks.owned.len) return error.BadValue;
        for (board.asks.owned[0..board.asks.owned_count]) |owned| {
            _ = try codec.ofModel(owned.instance.model);
            _ = try self.add(board, owned.instance.device, owned.at, 0);
        }
        if (plugs) |held| try self.retainPlugs(board, held);
        if (faults) |held| try self.retainFaults(board, plugs, held);
    }

    fn retainPlugs(self: *Graph, board: *Board, held: *const plug.Plugs) !void {
        if (held.instance_count > self.runtime.len) return error.BadValue;
        if (held.snapshot_owned_count > held.snapshot_owned.len) return error.BadValue;
        self.runtime_count = held.instance_count;
        for (held.instances[0..held.instance_count], 0..) |instance, index| {
            _ = try codec.ofModel(instance.model);
            self.runtime[index] = try self.add(board, instance.device, held.instance_endpoints[index], 0);
        }
        for (held.snapshot_owned[0..held.snapshot_owned_count], 0..) |instance, index| {
            _ = try codec.ofModel(instance.model);
            _ = try self.add(board, instance.device, held.snapshot_endpoints[index], 0);
        }
    }

    fn retainFaults(self: *Graph, board: *Board, plugs: ?*const plug.Plugs, held: *const Faults) !void {
        for (held.wrapped, 0..) |entry, index| {
            const wrapper = entry orelse continue;
            const device: catalog.Device = .{ .i2c = wrapper.device() };
            const at = try ownership.endpoint(board, plugs, device, i2cEndpoint(board, wrapper.device()));
            self.wrapped[index] = try self.add(board, device, at, 0);
        }
        for (held.spi_parts.held, 0..) |entry, index| {
            const wrapper = entry orelse continue;
            const device: catalog.Device = .{ .spi = wrapper.device() };
            const at = try ownership.endpoint(board, plugs, device, spiEndpoint(board, plugs, wrapper.device(), index));
            self.spi_held[index] = try self.add(board, device, at, 0);
        }
        for (held.uart_parts.held, 0..) |entry, index| {
            const wrapper = entry orelse continue;
            const device: catalog.Device = .{ .uart = wrapper.device() };
            const at = try ownership.endpoint(board, plugs, device, .{ .uart = .{ .channel = @intCast(index) } });
            self.uart_held[index] = try self.add(board, device, at, 0);
        }
    }
};

/// A registered wrapper carries its real line; an orphan has no live slot.
fn i2cEndpoint(board: *Board, device: chip.periph.riic.bus.Device) Endpoint {
    const registries = .{
        &board.wire.controller.devices,
        &board.wire.touchline.devices,
        &board.wire.controller.channel_devices[0],
        &board.wire.controller.channel_devices[1],
        &board.wire.controller.channel_devices[2],
    };
    inline for (registries, 0..) |registry, line| {
        if (registryHasDevice(registry, device.context)) {
            return .{ .i2c = .{ .line = @fromBackingInt(line), .address = device.address } };
        }
    }
    return endpointOf(.{ .i2c = device });
}

fn registryHasDevice(registry: anytype, context: *anyopaque) bool {
    for (registry.devices) |entry| {
        const part = entry orelse continue;
        if (part.context == context) return true;
    }
    return false;
}

/// Only an active wrapper uses fitted metadata as its owned select.
fn spiEndpoint(board: *Board, plugs: ?*const plug.Plugs, device: chip.periph.spi.Device, index: usize) Endpoint {
    const fallback: Endpoint = .{ .spi = .{ .channel = @intCast(index), .select = 0 } };
    const active = board.spi.channels[index].device orelse return fallback;
    if (active.context != device.context) return fallback;
    if (plugs) |held| for (held.fitted[0..held.fitted_count]) |fit| {
        if (fit.at == .spi and fit.at.spi.channel == index) return fit.at;
    };
    return fallback;
}

fn endpointOf(device: catalog.Device) Endpoint {
    return switch (device) {
        .i2c => |part| .{ .i2c = .{ .line = .riic, .address = part.address } },
        .spi => .{ .spi = .{ .channel = 0, .select = 0 } },
        .uart => .{ .uart = .{ .channel = 0 } },
        .gpio => .{ .gpio = .{ .port = 0, .pin = 0 } },
    };
}

test "attachment_graph add rejects depth over 64 and invalid endpoints" {
    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();

    const graph = try std.testing.allocator.create(Graph);
    defer std.testing.allocator.destroy(graph);
    graph.* = .{};

    const dev: catalog.Device = .{ .i2c = board.wire.expander.device() };
    const valid_at: Endpoint = .{ .i2c = .{ .line = .riic, .address = 0x20 } };
    const bad_at: Endpoint = .{ .i2c = .{ .line = .riic, .address = 0x00 } };

    try std.testing.expectError(error.UnsupportedAttachment, graph.add(board, dev, valid_at, 65));
    try std.testing.expectError(error.UnsupportedAttachment, graph.add(board, dev, bad_at, 0));

    // Adding the same builtin device twice deduplicates to the same node ID.
    const id1 = try graph.add(board, dev, valid_at, 0);
    const id2 = try graph.add(board, dev, valid_at, 0);
    try std.testing.expectEqual(id1, id2);
    try std.testing.expectEqual(@as(usize, 1), graph.count);
}

test "attachment_graph retain enforces owned, instance, and snapshot_owned count bounds" {
    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();

    const graph = try std.testing.allocator.create(Graph);
    defer std.testing.allocator.destroy(graph);
    graph.* = .{};

    // Empty board & empty plugs/faults retain cleanly with 0 nodes.
    try graph.retain(board, null, null);
    try std.testing.expectEqual(@as(usize, 0), graph.count);

    // board.asks.owned_count > owned.len -> error.BadValue.
    board.asks.owned_count = board.asks.owned.len + 1;
    try std.testing.expectError(error.BadValue, graph.retain(board, null, null));
    board.asks.owned_count = 0;

    // held.instance_count > runtime.len -> error.BadValue.
    const plugs = try std.testing.allocator.create(plug.Plugs);
    defer std.testing.allocator.destroy(plugs);
    plugs.* = plug.Plugs.init(board, std.testing.allocator);
    plugs.instance_count = graph.runtime.len + 1;
    try std.testing.expectError(error.BadValue, graph.retain(board, plugs, null));
    plugs.instance_count = 0;

    // held.snapshot_owned_count > snapshot_owned.len -> error.BadValue (regression guard).
    plugs.snapshot_owned_count = plugs.snapshot_owned.len + 1;
    try std.testing.expectError(error.BadValue, graph.retain(board, plugs, null));
}
