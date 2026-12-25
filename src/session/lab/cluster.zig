//! Synchronized multi-board virtual lab coordinator (RA8EMU-1456, ADR 0004 D20).
//!
//! Advances 2..16 virtual boards on a single deterministic virtual timeline
//! (`now_ns`, `quantum_ns`) in lock-step, pumping attached Ethernet switches,
//! UART crossovers, CAN-FD buses, and BLE air media after every quantum.
const std = @import("std");

const ble_air = @import("ble_air.zig");
const canfd_bus = @import("canfd_bus.zig");
const eth_switch = @import("eth_switch.zig");
const logic = @import("logic.zig");
const uart_cross = @import("uart_cross.zig");

pub const max_nodes: usize = 16;
const max_uart_links: usize = 16;
const default_quantum_ns: u64 = 10_000;

/// Structural driver interface for one virtual board/node in the cluster.
pub const NodeDriver = struct {
    context: *anyopaque,
    /// Advance this node by `quantum_ns` up to `target_ns`.
    stepFn: *const fn (*anyopaque, u16, u64, u64) anyerror!void,
    /// Optional hook to drain outbound bus/network frames after stepping.
    flushTxFn: ?*const fn (*anyopaque, u16, u64) anyerror!void = null,
};

const NodeEntry = struct {
    id: u16,
    name_buf: [32]u8 = @splat(0),
    name_len: u8 = 0,
    driver: NodeDriver,
    active: bool = true,
    steps_run: u64 = 0,

    pub fn name(self: *const NodeEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const RunStats = struct {
    quanta_executed: u64 = 0,
    final_ns: u64 = 0,
    eth_delivered: u64 = 0,
    uart_delivered: u64 = 0,
    can_delivered: u64 = 0,
    ble_delivered: u64 = 0,
};

pub const Cluster = struct {
    nodes: [max_nodes]NodeEntry = undefined,
    node_count: usize = 0,
    now_ns: u64 = 0,
    quantum_ns: u64 = default_quantum_ns,
    eth: ?*eth_switch.EthSwitch = null,
    canfd: ?*canfd_bus.CanFdBus = null,
    ble: ?*ble_air.BleAirMedium = null,
    uart_links: [max_uart_links]*uart_cross.UartCrossover = undefined,
    uart_link_count: usize = 0,
    logic_recorder: ?*logic.LogicRecorder = null,
    stats: RunStats = .{},

    pub fn init(quantum_ns: u64) Cluster {
        return .{ .quantum_ns = if (quantum_ns == 0) default_quantum_ns else quantum_ns };
    }

    pub fn addNode(self: *Cluster, name: []const u8, driver: NodeDriver) error{TooManyNodes}!u16 {
        if (self.node_count >= max_nodes) return error.TooManyNodes;
        const id: u16 = @intCast(self.node_count);
        var entry: NodeEntry = .{ .id = id, .driver = driver };
        const n = @min(name.len, entry.name_buf.len);
        @memcpy(entry.name_buf[0..n], name[0..n]);
        entry.name_len = @intCast(n);
        self.nodes[self.node_count] = entry;
        self.node_count += 1;
        return id;
    }

    pub fn addUartLink(self: *Cluster, link: *uart_cross.UartCrossover) error{TooManyUartLinks}!void {
        if (self.uart_link_count >= max_uart_links) return error.TooManyUartLinks;
        self.uart_links[self.uart_link_count] = link;
        self.uart_link_count += 1;
    }

    /// Execute one synchronized lock-step quantum across all active nodes and fabrics.
    fn stepQuantum(self: *Cluster, allocator: std.mem.Allocator) !void {
        const next_ns = self.now_ns +| self.quantum_ns;
        for (self.nodes[0..self.node_count]) |*node| {
            if (!node.active) continue;
            try node.driver.stepFn(node.driver.context, node.id, self.now_ns, self.quantum_ns);
            node.steps_run += 1;
        }
        for (self.nodes[0..self.node_count]) |*node| {
            if (!node.active) continue;
            if (node.driver.flushTxFn) |flush_fn| {
                try flush_fn(node.driver.context, node.id, next_ns);
            }
        }
        try self.pumpFabrics(allocator, next_ns);
        self.now_ns = next_ns;
        self.stats.quanta_executed += 1;
        self.stats.final_ns = next_ns;
    }

    /// Advance the synchronized cluster until `now_ns >= target_ns`.
    pub fn runUntil(self: *Cluster, allocator: std.mem.Allocator, target_ns: u64) !RunStats {
        while (self.now_ns < target_ns) {
            const before = self.now_ns;
            try self.stepQuantum(allocator);
            if (self.now_ns == before) break;
        }
        return self.stats;
    }

    fn pumpFabrics(self: *Cluster, allocator: std.mem.Allocator, now_ns: u64) !void {
        if (self.eth) |sw| {
            self.stats.eth_delivered += try sw.pump(now_ns);
        }
        if (self.canfd) |bus| {
            self.stats.can_delivered += try bus.pump(allocator, now_ns);
        }
        if (self.ble) |air| {
            self.stats.ble_delivered += try air.pump(now_ns);
        }
        for (self.uart_links[0..self.uart_link_count]) |link| {
            self.stats.uart_delivered += try link.pump(now_ns);
        }
    }
};

test "cluster advances multiple boards in deterministic lock-step quanta" {
    const alloc = std.testing.allocator;
    var cluster = Cluster.init(5_000);
    var b0: DummyBoard = .{};
    var b1: DummyBoard = .{};
    var b2: DummyBoard = .{};

    _ = try cluster.addNode("board-a", b0.driver());
    _ = try cluster.addNode("board-b", b1.driver());
    _ = try cluster.addNode("board-c", b2.driver());

    const stats = try cluster.runUntil(alloc, 25_000);
    try std.testing.expectEqual(@as(u64, 5), stats.quanta_executed);
    try std.testing.expectEqual(@as(u64, 25_000), stats.final_ns);
    try std.testing.expectEqual(@as(u64, 5), b0.ticks);
    try std.testing.expectEqual(@as(u64, 5), b1.ticks);
    try std.testing.expectEqual(@as(u64, 5), b2.ticks);
    try std.testing.expectEqual(@as(u64, 25_000), b0.last_end_ns);
    try std.testing.expectEqual(@as(u64, 25_000), b2.last_end_ns);
}

const DummyBoard = struct {
    ticks: u64 = 0,
    last_end_ns: u64 = 0,

    fn driver(self: *DummyBoard) NodeDriver {
        return .{ .context = self, .stepFn = step };
    }

    fn step(ctx: *anyopaque, _: u16, now_ns: u64, quantum_ns: u64) !void {
        const self: *DummyBoard = @ptrCast(@alignCast(ctx));
        self.ticks += 1;
        self.last_end_ns = now_ns + quantum_ns;
    }
};

test "cluster runUntil saturates cleanly near maxInt(u64)" {
    var c = Cluster.init(1_000);
    c.now_ns = std.math.maxInt(u64) - 500;
    const stats = try c.runUntil(std.testing.allocator, std.math.maxInt(u64));
    try std.testing.expectEqual(std.math.maxInt(u64), stats.final_ns);
    try std.testing.expectEqual(@as(u64, 1), stats.quanta_executed);
}
