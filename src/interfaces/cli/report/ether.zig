//! The Ethernet part of the end-of-run report: how far each R-Switch port
//! got through its mode machine, and what the MDIO bus was asked.
//!
//! The refused mode step is the loud case. dev reads the mode status straight
//! out of the mode command, so an image that skipped a rung comes up
//! operational in the emulator and hangs against the real state machine. A
//! frame aimed at a PHY the board does not have, and a write to a register
//! the PHY measures itself, are the other two.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const eth = @import("ra8_chip").periph.eth;
const eth_mac = @import("ra8_chip").periph.eth.mac;
const eth_phy = @import("ra8_components").eth_phy;
const net = @import("ra8_board").net;
const test_board = @import("json/test_board.zig");
const Writer = @import("../report.zig").Writer;

pub fn sections(board: *Board, out: Writer) !void {
    try domain(board, out);
    const cluster = &board.rswitch;
    if (cluster.quiet()) return;
    for (&cluster.ports, 0..) |*port, index| {
        if (port.quiet() and cluster.phys[index].quiet()) continue;
        try out.print(
            "ETHA{d}: mode {s}, {d} command(s), {d} change(s)",
            .{ index, @tagName(port.mode.mode), port.mode.commands, port.mode.changes },
        );
        try refusedSteps(&port.mode, out);
        try out.print("\n", .{});
        try unpowered(index, port, out);
        try macAddress(index, &port.mac, out);
        try mdio(index, &cluster.phys[index], out);
    }
    try gateway(cluster, out);
    try rings(cluster, out);
}

/// The descriptor side: what actually moved through the rings, and every
/// frame the engine would not move.
fn rings(cluster: *const net.Rswitch, out: Writer) !void {
    const window = &cluster.queues;
    if (window.quiet()) return;
    const dma = &window.rings;
    try out.print(
        "GWCA rings: {d} TX kick(s), {d} frame(s) out, {d} frame(s) in",
        .{ dma.kicks, dma.tx_frames, dma.rx_frames },
    );
    try refusedFrames(&dma.refused, out);
    if (window.base_late != 0) try out.print(
        ", {d} RING BASE WRITE(S) OFF A GATEWAY IN CONFIG REFUSED",
        .{window.base_late},
    );
    try out.print("\n", .{});
}

fn refusedFrames(refused: anytype, out: Writer) !void {
    if (refused.stopped != 0) try out.print(
        ", {d} KICK(S) ON A GATEWAY NOT IN OPERATION REFUSED",
        .{refused.stopped},
    );
    if (refused.off_ram != 0) try out.print(
        ", {d} DESCRIPTOR(S) POINTING SOMEWHERE THE GATEWAY CANNOT REACH REFUSED",
        .{refused.off_ram},
    );
    if (refused.too_big != 0) try out.print(
        ", {d} FRAME(S) TOO BIG FOR THE SLOT LEFT QUEUED",
        .{refused.too_big},
    );
    if (refused.blocked != 0) try out.print(
        ", {d} FRAME(S) THE FAR END HAD NO ROOM FOR",
        .{refused.blocked},
    );
    if (refused.looped != 0) try out.print(", {d} RING(S) THAT LINK BACK ON THEMSELVES", .{refused.looped});
    if (refused.runt != 0) try out.print(", {d} DESCRIPTOR(S) TOO SHORT TO BE A FRAME", .{refused.runt});
    if (refused.oversize != 0) try out.print(", {d} DESCRIPTOR(S) OVER THE FRAME LIMIT", .{refused.oversize});
    if (refused.fragment != 0) try out.print(", {d} MULTI-FRAGMENT HEAD(S) LEFT ALONE", .{refused.fragment});
    if (refused.ring_full != 0) try out.print(", {d} FULL RING(S)", .{refused.ring_full});
}

fn refusedSteps(machine: anytype, out: Writer) !void {
    if (machine.refused == 0) return;
    if (machine.last_refused) |last| {
        try out.print(
            ", {d} MODE STEP(S) REFUSED (last asked for {s})",
            .{ machine.refused, @tagName(last) },
        );
        return;
    }
    try out.print(", {d} MODE STEP(S) REFUSED", .{machine.refused});
}

/// The perfect-match address the port ended up carrying. A store made while
/// the port was not in CONFIG never reached the register on silicon, so the
/// count is the one that says why a wire-side ARP would go unanswered.
fn macAddress(index: usize, part: *const eth_mac.Address, out: Writer) !void {
    if (part.quiet()) return;
    const octets = part.octets();
    try out.print(
        "RMAC{d} address: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, {d} store(s)",
        .{ index, octets[0], octets[1], octets[2], octets[3], octets[4], octets[5], part.stores },
    );
    if (part.ignored != 0) try out.print(
        ", {d} ADDRESS STORE(S) OFF A PORT NOT IN CONFIG REFUSED",
        .{part.ignored},
    );
    try out.print("\n", .{});
}

fn mdio(index: usize, part: *const eth_phy.Phy, out: Writer) !void {
    if (part.quiet()) return;
    try out.print(
        "RMAC{d} MDIO: {d} read(s), {d} write(s), {d} PHY reset(s)",
        .{ index, part.reads, part.writes, part.resets },
    );
    if (part.no_phy != 0) try out.print(
        ", {d} FRAME(S) ADDRESSED TO A PHY THIS BOARD DOES NOT HAVE",
        .{part.no_phy},
    );
    if (part.read_only != 0) try out.print(
        ", {d} WRITE(S) TO A REGISTER THE PHY MEASURES REFUSED",
        .{part.read_only},
    );
    if (part.unsupported != 0) try out.print(
        ", {d} CLAUSE-45 FRAME(S) REFUSED",
        .{part.unsupported},
    );
    if (part.bad_op != 0) try out.print(
        ", {d} FRAME(S) WITH NO CLAUSE-22 OPERATION REFUSED",
        .{part.bad_op},
    );
    try out.print("\n", .{});
}

fn gateway(cluster: *const net.Rswitch, out: Writer) !void {
    const agent = &cluster.gateway;
    if (agent.quiet() and cluster.pool.quiet()) return;
    try out.print(
        "GWCA: mode {s}, {d} command(s), {d} AXI init(s), {d} buffer-pool init(s)",
        .{ @tagName(agent.mode.mode), agent.mode.commands, agent.inits, cluster.pool.inits },
    );
    try refusedSteps(&agent.mode, out);
    try out.print("\n", .{});
}

/// PDCTRESWM, the Ethernet switch power domain. Gated at reset, so a driver
/// that never clears PDDE reads every per-port window back as zero and sees
/// its own stores vanish with no fault raised anywhere.
fn domain(board: *Board, out: Writer) !void {
    const unit = &board.domains.eswm;
    if (unit.quiet()) return;
    try out.print(
        "PWR-ESWM: domain {s}, {d} power-on(s), {d} power-off(s)\n",
        .{ if (unit.powered()) "powered" else "GATED", unit.power_ons, unit.power_offs },
    );
    if (unit.dropped_locked == 0) return;
    try out.print(
        "PWR-ESWM: DROPPED {d} write(s) with PRCR.PRC1 locked (unlock with 0xA502)\n",
        .{unit.dropped_locked},
    );
}

/// What the gate swallowed on one port. Separate from the mode line because
/// the mode line reports what the port reached, and this reports the accesses
/// that never reached it at all.
fn unpowered(index: usize, port: *const eth.Port, out: Writer) !void {
    if (port.dropped_unpowered == 0 and port.dark_reads == 0) return;
    try out.print(
        "ETHA{d}: DROPPED {d} write(s) and read {d} window(s) back as zero, ESWM domain " ++
            "gated off (clear PDCTRESWM.PDDE first)\n",
        .{ index, port.dropped_unpowered, port.dark_reads },
    );
}

test "a quiet board emits no ethernet report lines" {
    var fix: test_board.Fixture = undefined;
    try fix.open();
    defer fix.close();
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try sections(&fix.board, &text.writer);
    try std.testing.expectEqual(@as(usize, 0), text.written().len);
}

test "ether report covers ESWM domain, ETHA refused steps with or without last_refused, MAC, and MDIO" {
    var fix: test_board.Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    board.domains.eswm.power_ons = 1;
    board.domains.eswm.dropped_locked = 2;

    const port0 = &board.rswitch.ports[0];
    port0.mode.commands = 3;
    port0.mode.changes = 1;
    port0.mode.refused = 2;
    port0.mode.last_refused = null;
    port0.dropped_unpowered = 4;
    port0.dark_reads = 5;
    port0.mac.mrmac0 = 0x0000_0211;
    port0.mac.mrmac1 = 0x2233_4455;
    port0.mac.stores = 1;
    port0.mac.ignored = 3;

    const phy0 = &board.rswitch.phys[0];
    phy0.reads = 2;
    phy0.writes = 1;
    phy0.resets = 1;
    phy0.no_phy = 1;
    phy0.read_only = 2;
    phy0.unsupported = 3;
    phy0.bad_op = 4;

    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try sections(board, &text.writer);
    const out = text.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "PWR-ESWM: domain GATED, 1 power-on(s), 0 power-off(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "PWR-ESWM: DROPPED 2 write(s) with PRCR.PRC1 locked") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        out,
        "ETHA0: mode disable, 3 command(s), 1 change(s), 2 MODE STEP(S) REFUSED\n",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ETHA0: DROPPED 4 write(s) and read 5 window(s) back as zero") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "RMAC0 address: 02:11:22:33:44:55, 1 store(s), 3 ADDRESS STORE(S)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "RMAC0 MDIO: 2 read(s), 1 write(s), 1 PHY reset(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1 FRAME(S) ADDRESSED TO A PHY") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2 WRITE(S) TO A REGISTER THE PHY MEASURES REFUSED") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "3 CLAUSE-45 FRAME(S) REFUSED") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "4 FRAME(S) WITH NO CLAUSE-22 OPERATION REFUSED") != null);
}

test "ether report covers GWCA gateway, pool, and all ring refusal counters" {
    var fix: test_board.Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    board.rswitch.gateway.mode.commands = 2;
    board.rswitch.gateway.mode.refused = 1;
    board.rswitch.gateway.mode.last_refused = .operation;
    board.rswitch.gateway.inits = 1;
    board.rswitch.pool.inits = 2;

    const q = &board.rswitch.queues;
    q.base_late = 1;
    q.rings.kicks = 4;
    q.rings.tx_frames = 2;
    q.rings.rx_frames = 3;
    q.rings.refused = .{
        .stopped = 1,
        .off_ram = 2,
        .too_big = 3,
        .blocked = 4,
        .looped = 5,
        .runt = 6,
        .oversize = 7,
        .fragment = 8,
        .ring_full = 9,
    };

    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try sections(board, &text.writer);
    const out = text.written();
    try std.testing.expect(std.mem.indexOf(
        u8,
        out,
        "GWCA: mode disable, 2 command(s), 1 AXI init(s), 2 buffer-pool init(s), " ++
            "1 MODE STEP(S) REFUSED (last asked for operation)",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "GWCA rings: 4 TX kick(s), 2 frame(s) out, 3 frame(s) in") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1 KICK(S) ON A GATEWAY NOT IN OPERATION REFUSED") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2 DESCRIPTOR(S) POINTING SOMEWHERE") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "3 FRAME(S) TOO BIG") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "4 FRAME(S) THE FAR END HAD NO ROOM FOR") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "5 RING(S) THAT LINK BACK ON THEMSELVES") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "6 DESCRIPTOR(S) TOO SHORT TO BE A FRAME") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "7 DESCRIPTOR(S) OVER THE FRAME LIMIT") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "8 MULTI-FRAGMENT HEAD(S) LEFT ALONE") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "9 FULL RING(S)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1 RING BASE WRITE(S) OFF A GATEWAY IN CONFIG REFUSED") != null);
}
