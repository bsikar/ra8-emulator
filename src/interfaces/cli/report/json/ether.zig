//! The `ethernet` object of `--report json` (RA8EMU-364): the ESWM power
//! domain, each R-Switch port with its MAC address and MDIO bus, the GWCA
//! gateway and its descriptor rings, the same facts report/ether.zig
//! prints. Every key is always present; `ports` holds only the ports the
//! firmware touched.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_run = @import("run.zig");
const net = @import("ra8_board").net;
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// The whole `ethernet` object, keyed inside the document.
pub fn section(j: anytype, board: *Board) !void {
    const cluster = &board.rswitch;
    const domain = &board.domains.eswm;
    try j.open("ethernet", '{');
    try j.open("eswm", '{');
    try j.field("powered", domain.powered());
    try j.field("power_ons", domain.power_ons);
    try j.field("power_offs", domain.power_offs);
    try j.field("dropped_locked", domain.dropped_locked);
    try j.close('}');
    try ports(j, cluster);
    try j.open("gateway", '{');
    try j.field("mode", @tagName(cluster.gateway.mode.mode));
    try j.field("commands", cluster.gateway.mode.commands);
    try j.field("axi_inits", cluster.gateway.inits);
    try j.field("pool_inits", cluster.pool.inits);
    try steps(j, &cluster.gateway.mode);
    try j.close('}');
    try rings(j, cluster);
    try j.close('}');
}

fn steps(j: anytype, machine: anytype) !void {
    try j.field("refused_steps", machine.refused);
    try j.field(
        "last_refused",
        if (machine.refused != 0) if (machine.last_refused) |m| @tagName(m) else null else null,
    );
}

fn ports(j: anytype, cluster: *const net.Rswitch) !void {
    try j.open("ports", '[');
    for (&cluster.ports, 0..) |*port, index| {
        if (port.quiet() and cluster.phys[index].quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("mode", @tagName(port.mode.mode));
        try j.field("commands", port.mode.commands);
        try j.field("changes", port.mode.changes);
        try steps(j, &port.mode);
        try j.field("dropped_unpowered", port.dropped_unpowered);
        try j.field("dark_reads", port.dark_reads);
        const octets = port.mac.octets();
        var text: [17]u8 = undefined;
        _ = try std.fmt.bufPrint(
            &text,
            "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}",
            .{ octets[0], octets[1], octets[2], octets[3], octets[4], octets[5] },
        );
        try j.open("mac", '{');
        try j.field("address", if (port.mac.quiet()) null else @as([]const u8, &text));
        try j.field("stores", port.mac.stores);
        try j.field("refused_not_config", port.mac.ignored);
        try j.close('}');
        const phy = &cluster.phys[index];
        try j.open("mdio", '{');
        try j.field("reads", phy.reads);
        try j.field("writes", phy.writes);
        try j.field("phy_resets", phy.resets);
        try j.field("no_phy", phy.no_phy);
        try j.field("refused_read_only", phy.read_only);
        try j.field("refused_clause45", phy.unsupported);
        try j.field("refused_bad_op", phy.bad_op);
        try j.close('}');
        try j.close('}');
    }
    try j.close(']');
}

fn rings(j: anytype, cluster: *const net.Rswitch) !void {
    const window = &cluster.queues;
    const dma = &window.rings;
    const refused = &dma.refused;
    try j.open("rings", '{');
    try j.field("tx_kicks", dma.kicks);
    try j.field("tx_frames", dma.tx_frames);
    try j.field("rx_frames", dma.rx_frames);
    try j.field("refused_base_late", window.base_late);
    try j.open("refused", '{');
    try j.field("gateway_stopped", refused.stopped);
    try j.field("off_ram", refused.off_ram);
    try j.field("too_big", refused.too_big);
    try j.field("far_end_full", refused.blocked);
    try j.field("looped", refused.looped);
    try j.field("runt", refused.runt);
    try j.field("oversize", refused.oversize);
    try j.field("fragment", refused.fragment);
    try j.field("ring_full", refused.ring_full);
    try j.close('}');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn render(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1 });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

fn has(object: Value, keys: []const []const u8) !void {
    for (keys) |key| {
        if (object.object.get(key) == null) {
            std.debug.print("missing key {s}\n", .{key});
            return error.MissingKey;
        }
    }
}

test "a quiet board has every ethernet key and no ports" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const eth = doc.value.object.get("ethernet").?;
    try has(eth, &.{ "eswm", "ports", "gateway", "rings" });
    try std.testing.expectEqual(@as(usize, 0), eth.object.get("ports").?.array.items.len);
    try has(eth.object.get("eswm").?, &.{ "powered", "power_ons", "power_offs", "dropped_locked" });
    try has(eth.object.get("gateway").?, &.{
        "mode",
        "commands",
        "axi_inits",
        "pool_inits",
        "refused_steps",
        "last_refused",
    });
    const rings_obj = eth.object.get("rings").?;
    try has(rings_obj, &.{ "tx_kicks", "tx_frames", "rx_frames", "refused_base_late", "refused" });
    try has(rings_obj.object.get("refused").?, &.{
        "gateway_stopped",
        "off_ram",
        "too_big",
        "far_end_full",
        "looped",
        "runt",
        "oversize",
        "fragment",
        "ring_full",
    });
}

test "a quiet board has every usb key, no cable and no descriptors" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const usb = doc.value.object.get("usb").?;
    try has(usb, &.{ "hs_host", "fs_host" });
    const hs = usb.object.get("hs_host").?;
    try has(hs, &.{
        "powered",
        "host_role",
        "port_resets",
        "speed",
        "blind_line_reads",
        "pll_locks",
        "pll_unlocked_reads",
        "setups",
        "device_state",
        "device_address",
        "stalls",
        "refused_out",
        "refused_out_bytes",
        "cable",
        "refused",
    });
    try std.testing.expect(hs.object.get("cable").? == .null);
    try has(hs.object.get("refused").?, &.{
        "odd_offset",
        "module_off",
        "status_writes",
        "device_role",
        "bad_pipe",
        "packet_size",
        "data_bad_pipe",
        "data_contended",
        "data_bad_width",
        "data_wrong_way",
        "no_device",
        "stray_ccpl",
        "fifo_not_ready",
        "overdrain",
        "out_of_order",
    });
    const fs = usb.object.get("fs_host").?;
    try has(fs, &.{
        "step",
        "waited",
        "device_descriptor",
        "config_descriptor",
        "product",
        "configuration_value",
        "status",
        "set_interface",
        "halt_set",
        "halt_clear",
    });
    try std.testing.expectEqualStrings("waiting", fs.object.get("step").?.string);
    try std.testing.expect(fs.object.get("device_descriptor").? == .null);
}

test "a port that took mode commands is listed with its MAC and MDIO" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.rswitch.ports[1].mode.commands = 2;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const list = doc.value.object.get("ethernet").?.object.get("ports").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 1), list[0].object.get("index").?.integer);
    try std.testing.expectEqual(@as(i64, 2), list[0].object.get("commands").?.integer);
    try has(list[0], &.{
        "mode",
        "changes",
        "refused_steps",
        "last_refused",
        "dropped_unpowered",
        "dark_reads",
        "mac",
        "mdio",
    });
    try has(list[0].object.get("mac").?, &.{ "address", "stores", "refused_not_config" });
    try has(list[0].object.get("mdio").?, &.{
        "reads",
        "writes",
        "phy_resets",
        "no_phy",
        "refused_read_only",
        "refused_clause45",
        "refused_bad_op",
    });
}
